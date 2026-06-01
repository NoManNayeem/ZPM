//! `zpm add <pkg>...` — resolve the requested packages (and their transitive
//! pure-python dependencies) against PyPI using the PubGrub solver, download and
//! verify each wheel, create a `.venv`, and install everything into it.
//!
//! This is the MVP vertical slice: pure-python wheels, single target
//! environment (the discovered interpreter on this platform). Lockfile writing,
//! universal multi-fork resolution, and platform/native wheels build on top.

const std = @import("std");
const Context = @import("../context.zig").Context;
const Client = @import("../registry/client.zig").Client;
const requirement = @import("../resolver/requirement.zig");
const pubgrub = @import("../resolver/pubgrub.zig");
const ids = @import("../resolver/registry_ids.zig");
const Provider = @import("../resolver/provider.zig").Provider;
const marker = @import("../resolver/marker.zig");
const version = @import("../resolver/version.zig");
const vset = @import("../resolver/version_set.zig");
const wheel_filename = @import("../wheel/filename.zig");
const wheel_install = @import("../wheel/install.zig");
const venv_create = @import("../venv/create.zig");
const discover = @import("../python/discover.zig");
const cache_mod = @import("../cache/manager.zig");
const paths = @import("../util/paths.zig");
const models = @import("../registry/models.zig");

pub fn run(ctx: *Context, args: []const []const u8) !u8 {
    if (args.len == 0) {
        ctx.ui.fatal("zpm add: expected at least one package name", .{});
        return 2;
    }

    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Discover the base interpreter to target + base the venv on.
    const interp = discover.discover(ctx.io, ctx.gpa, arena) catch {
        ctx.ui.fatal("zpm add: no Python interpreter found on PATH", .{});
        return 1;
    };
    ctx.ui.info("Using Python {s} ({s})", .{ interp.version_full, interp.path });

    // 2. Build the target marker environment for this platform/interpreter.
    const env = targetEnv(interp.version_short, interp.version_full);

    // 3. Parse the requested requirements into root dependencies.
    var registry = ids.Registry.init(arena);
    var root_deps: std.ArrayList(pubgrub.Dependency) = .empty;
    for (args) |spec| {
        const req = requirement.parse(arena, spec) catch |err| {
            ctx.ui.fatal("zpm add: invalid requirement '{s}': {s}", .{ spec, @errorName(err) });
            return 2;
        };
        const id = try registry.intern(.{ .name = req.name });
        try root_deps.append(arena, .{ .package = id, .set = req.version_set });
    }

    // 4. Resolve.
    var client = Client.init(ctx.gpa, ctx.io);
    defer client.deinit();
    var provider = Provider.init(arena, &client, &registry, ctx.registry_url, env);

    ctx.ui.info("Resolving dependencies...", .{});
    var solver = pubgrub.Solver.init(arena, provider.dependencyProvider());
    const solution = solver.solve(root_deps.items) catch |err| {
        if (err == error.NoSolution) {
            ctx.ui.fatal("zpm add: no solution — the requested versions conflict", .{});
        } else {
            ctx.ui.fatal("zpm add: resolution failed: {s}", .{@errorName(err)});
        }
        return 1;
    };

    if (ctx.ui.json) {
        try printJson(ctx, arena, &registry, solution);
    } else {
        ctx.ui.info("Resolved {d} package(s):", .{solution.decisions.len});
        for (solution.decisions) |d| {
            const name = registry.keyOf(d.package).name;
            ctx.ui.info("  {s} {s}", .{ name, try renderVersion(arena, d.version) });
        }
    }

    // 5. Create the venv.
    const layout = paths.resolve(arena, ctx.environ) catch {
        ctx.ui.fatal("zpm add: cannot locate home directory for cache", .{});
        return 1;
    };
    var cache = cache_mod.Cache.init(ctx.io, ctx.gpa, layout);

    const venv = venv_create.create(ctx.io, arena, .{
        .root = ".venv",
        .base_python = interp.path,
        .base_version_full = interp.version_full,
        .base_version_short = interp.version_short,
        .prompt = "venv",
    }) catch |err| {
        ctx.ui.fatal("zpm add: failed to create .venv: {s}", .{@errorName(err)});
        return 1;
    };

    // 6. Download + install each resolved package.
    var installed: usize = 0;
    for (solution.decisions) |d| {
        const name = registry.keyOf(d.package).name;
        const ver_str = try renderVersion(arena, d.version);
        const file = (try selectWheel(arena, &provider, d.package, ver_str)) orelse {
            ctx.ui.fatal("zpm add: no installable wheel for {s} {s}", .{ name, ver_str });
            return 1;
        };
        const sha = file.hashes.sha256 orelse {
            ctx.ui.fatal("zpm add: missing hash for {s}", .{file.filename});
            return 1;
        };

        ctx.ui.info("Downloading {s}", .{file.filename});
        const wheel_path = cache.ensure(arena, &client, file.url, file.filename, sha) catch |err| {
            ctx.ui.fatal("zpm add: download/verify failed for {s}: {s}", .{ file.filename, @errorName(err) });
            return 1;
        };

        _ = wheel_install.install(ctx.io, arena, wheel_path, file.filename, .{
            .site_packages = venv.site_packages,
            .bin = venv.bin,
            .python = venv.python,
        }) catch |err| {
            ctx.ui.fatal("zpm add: install failed for {s}: {s}", .{ file.filename, @errorName(err) });
            return 1;
        };
        installed += 1;
    }

    ctx.ui.info("Installed {d} package(s) into .venv", .{installed});
    return 0;
}

/// Find the pure-python wheel file entry for a resolved (package, version).
fn selectWheel(arena: std.mem.Allocator, provider: *Provider, package: ids.PackageId, ver_str: []const u8) !?models.FileEntry {
    const pf = try provider.page(package);
    for (pf.files) |f| {
        if (f.kind() != .wheel or f.yanked) continue;
        const wn = wheel_filename.parse(f.filename) catch continue;
        if (!std.mem.eql(u8, wn.version, ver_str)) continue;
        if (!std.mem.eql(u8, wn.abi_tag, "none") or !std.mem.eql(u8, wn.platform_tag, "any")) continue;
        return f;
    }
    _ = arena;
    return null;
}

/// Build the PEP 508 marker environment for the target interpreter on this
/// host platform. Platform values come from the build target.
fn targetEnv(py_short: []const u8, py_full: []const u8) marker.Env {
    const builtin = @import("builtin");
    const sys_platform = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "darwin",
        .windows => "win32",
        else => "linux",
    };
    const os_name = if (builtin.os.tag == .windows) "nt" else "posix";
    const platform_system = switch (builtin.os.tag) {
        .linux => "Linux",
        .macos => "Darwin",
        .windows => "Windows",
        else => "Linux",
    };
    const machine = switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "arm64",
        else => "x86_64",
    };
    return .{
        .python_version = py_short,
        .python_full_version = py_full,
        .os_name = os_name,
        .sys_platform = sys_platform,
        .platform_system = platform_system,
        .platform_machine = machine,
        .implementation_name = "cpython",
        .platform_python_implementation = "CPython",
    };
}

fn renderVersion(arena: std.mem.Allocator, v: version.Version) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (v.release, 0..) |n, i| {
        if (i != 0) try buf.append(arena, '.');
        try buf.print(arena, "{d}", .{n});
    }
    return buf.toOwnedSlice(arena);
}

fn printJson(ctx: *Context, arena: std.mem.Allocator, registry: *ids.Registry, solution: pubgrub.Solution) !void {
    try ctx.ui.print("{{\"resolved\":[", .{});
    for (solution.decisions, 0..) |d, i| {
        if (i != 0) try ctx.ui.print(",", .{});
        const name = registry.keyOf(d.package).name;
        const ver = try renderVersion(arena, d.version);
        try ctx.ui.print("{{\"name\":\"{s}\",\"version\":\"{s}\"}}", .{ name, ver });
    }
    try ctx.ui.print("]}}\n", .{});
}
