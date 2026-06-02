//! Shared command machinery: locate/read the project, resolve dependencies via
//! PubGrub against PyPI, build a lockfile, and install a lockfile into a venv.
//! The init/add/remove/sync/lock commands compose these.

const std = @import("std");
const Context = @import("../context.zig").Context;
const Client = @import("../registry/client.zig").Client;
const requirement = @import("../resolver/requirement.zig");
const pubgrub = @import("../resolver/pubgrub.zig");
const ids = @import("../resolver/registry_ids.zig");
const Provider = @import("../resolver/provider.zig").Provider;
const marker = @import("../resolver/marker.zig");
const version = @import("../resolver/version.zig");
const wheel_filename = @import("../wheel/filename.zig");
const wheel_tags = @import("../wheel/tags.zig");
const wheel_install = @import("../wheel/install.zig");
const sdist_build = @import("../sdist/build.zig");
const venv_create = @import("../venv/create.zig");
const discover = @import("../python/discover.zig");
const cache_mod = @import("../cache/manager.zig");
const paths = @import("../util/paths.zig");
const models = @import("../registry/models.zig");
const lockfile = @import("../lockfile/lockfile.zig");
const Project = @import("../project/project.zig").Project;

pub const pyproject_name = "pyproject.toml";
pub const lock_name = "zpm.lock";

pub const Error = error{
    NoInterpreter,
    NoSolution,
    ResolveFailed,
    NoHome,
    OutOfMemory,
} || anyerror;

/// A fully resolved package ready to lock/install.
pub const Resolved = struct {
    name: []const u8,
    version: version.Version,
    version_str: []const u8,
    file: models.FileEntry,
};

/// Read the project from pyproject.toml in the cwd; returns a default if none.
pub fn readProject(ctx: *Context, arena: std.mem.Allocator) !Project {
    const src = std.Io.Dir.cwd().readFileAlloc(ctx.io, pyproject_name, arena, .unlimited) catch {
        return Project{};
    };
    return Project.parse(arena, src);
}

pub fn writeProject(ctx: *Context, arena: std.mem.Allocator, project: Project) !void {
    const text = try project.writeAlloc(arena);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = pyproject_name, .data = text });
}

/// Discover the interpreter and build the marker env for this host.
pub fn discoverEnv(ctx: *Context, arena: std.mem.Allocator) !discover.Interpreter {
    return discover.discover(ctx.io, ctx.gpa, arena);
}

pub fn targetEnv(interp: discover.Interpreter) marker.Env {
    const builtin = @import("builtin");
    const sys_platform = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "darwin",
        .windows => "win32",
        else => "linux",
    };
    return .{
        .python_version = interp.version_short,
        .python_full_version = interp.version_full,
        .os_name = if (builtin.os.tag == .windows) "nt" else "posix",
        .sys_platform = sys_platform,
        .platform_system = switch (builtin.os.tag) {
            .linux => "Linux",
            .macos => "Darwin",
            .windows => "Windows",
            else => "Linux",
        },
        .platform_machine = switch (builtin.cpu.arch) {
            .x86_64 => "x86_64",
            .aarch64 => "arm64",
            else => "x86_64",
        },
        .implementation_name = "cpython",
        .platform_python_implementation = "CPython",
    };
}

/// Resolve `specs` (PEP 508 strings) against PyPI for `env`, returning the
/// chosen packages with their pure-python wheel files.
pub fn resolve(
    ctx: *Context,
    arena: std.mem.Allocator,
    client: *Client,
    env: marker.Env,
    specs: []const []const u8,
    allow_sdist: bool,
) Error![]const Resolved {
    var registry = ids.Registry.init(arena);
    var root_deps: std.ArrayList(pubgrub.Dependency) = .empty;
    for (specs) |spec| {
        const req = try requirement.parse(arena, spec);
        const id = try registry.intern(.{ .name = req.name });
        try root_deps.append(arena, .{ .package = id, .set = req.version_set });
    }

    const tags = try supportedTagsFor(arena, env);
    var provider = Provider.init(arena, client, &registry, ctx.registry_url, env, tags, allow_sdist);
    var solver = pubgrub.Solver.init(arena, provider.dependencyProvider());
    const solution = solver.solve(root_deps.items) catch |err| {
        return if (err == error.NoSolution) error.NoSolution else error.ResolveFailed;
    };

    var out: std.ArrayList(Resolved) = .empty;
    for (solution.decisions) |d| {
        const name = registry.keyOf(d.package).name;
        const ver_str = try renderVersion(arena, d.version);
        const file = (try selectFile(arena, &provider, tags, d.package, ver_str, allow_sdist)) orelse continue;
        try out.append(arena, .{
            .name = name,
            .version = d.version,
            .version_str = ver_str,
            .file = file,
        });
    }
    return out.toOwnedSlice(arena);
}

/// Build a universal-ish lock (single fork for the MVP host) from resolved pkgs.
pub fn buildLock(arena: std.mem.Allocator, env: marker.Env, resolved: []const Resolved) !lockfile.Lock {
    var packages: std.ArrayList(lockfile.Package) = .empty;
    for (resolved) |r| {
        const hash = if (r.file.hashes.sha256) |h|
            try std.fmt.allocPrint(arena, "sha256:{s}", .{h})
        else
            "";
        const wheels = try arena.alloc(lockfile.Wheel, 1);
        wheels[0] = .{ .url = r.file.url, .hash = hash, .size = r.file.size };
        try packages.append(arena, .{
            .name = r.name,
            .version = r.version_str,
            .wheels = wheels,
        });
    }
    _ = env;
    return .{
        .revision = 1,
        .requires_python = null,
        .resolution_markers = &.{},
        .packages = try packages.toOwnedSlice(arena),
    };
}

pub fn writeLock(ctx: *Context, arena: std.mem.Allocator, lock: lockfile.Lock) !void {
    const text = try lock.writeAlloc(arena);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = lock_name, .data = text });
}

pub fn readLock(ctx: *Context, arena: std.mem.Allocator) !?lockfile.Lock {
    const src = std.Io.Dir.cwd().readFileAlloc(ctx.io, lock_name, arena, .unlimited) catch return null;
    return try lockfile.Lock.parse(arena, src);
}

/// Create the venv and install every package in `lock` into it.
pub fn syncLock(
    ctx: *Context,
    arena: std.mem.Allocator,
    client: *Client,
    interp: discover.Interpreter,
    lock: lockfile.Lock,
) Error!usize {
    const layout = paths.resolve(arena, ctx.environ) catch return error.NoHome;
    var cache = cache_mod.Cache.init(ctx.io, ctx.gpa, layout);

    // sync materializes the lock exactly: start from a clean .venv so repeated
    // add/remove/sync are idempotent. Downloads remain cached in ~/.zpm, so the
    // rebuild only re-extracts (no re-download).
    std.Io.Dir.cwd().deleteTree(ctx.io, ".venv") catch {};

    const venv = try venv_create.create(ctx.io, arena, .{
        .root = ".venv",
        .base_python = interp.path,
        .base_version_full = interp.version_full,
        .base_version_short = interp.version_short,
        .prompt = "venv",
    });

    var installed: usize = 0;
    for (lock.packages) |pkg| {
        if (pkg.wheels.len == 0) continue;
        const wh = pkg.wheels[0];
        const sha_hex = stripSha256(wh.hash);
        const fname = filenameFromUrl(wh.url);

        ctx.ui.info("Downloading {s}", .{fname});
        const cached_path = try cache.ensure(arena, client, wh.url, fname, sha_hex);

        // If the locked artifact is an sdist, build a wheel from it first.
        var wheel_path = cached_path;
        var wheel_fname = fname;
        if (isSdist(fname)) {
            ctx.ui.info("Building {s} from source", .{fname});
            const out_dir = try std.fmt.allocPrint(arena, ".venv/.zpm-build/{s}", .{pkg.name});
            // Build with the BASE interpreter (it has pip); the venv's python is
            // a bare symlink without pip installed.
            wheel_path = sdist_build.buildWheel(ctx.io, ctx.gpa, arena, interp.path, cached_path, out_dir) catch |err| {
                ctx.ui.fatal("  build failed for {s}: {s}", .{ fname, @errorName(err) });
                return err;
            };
            wheel_fname = filenameFromUrl(wheel_path);
        }

        _ = try wheel_install.install(ctx.io, arena, wheel_path, wheel_fname, .{
            .site_packages = venv.site_packages,
            .bin = venv.bin,
            .python = venv.python,
        });
        installed += 1;
    }
    return installed;
}

//------------------------- helpers -------------------------

/// Build the host's supported compatibility-tag list from the marker env
/// (python_version like "3.12", platform_machine like "x86_64"/"arm64").
pub fn supportedTagsFor(arena: std.mem.Allocator, env: marker.Env) ![]const []const u8 {
    const pyv = env.python_version orelse "3.12";
    const dot = std.mem.indexOfScalar(u8, pyv, '.') orelse pyv.len;
    const major = std.fmt.parseInt(u8, pyv[0..dot], 10) catch 3;
    const minor = if (dot < pyv.len) std.fmt.parseInt(u8, pyv[dot + 1 ..], 10) catch 12 else 12;
    var machine = env.platform_machine orelse "x86_64";
    // On Windows, the platform tag is win_amd64 / win32, not the raw machine.
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows) {
        machine = if (std.mem.eql(u8, machine, "x86_64") or std.mem.eql(u8, machine, "AMD64"))
            "win_amd64"
        else
            "win32";
    }
    const target = wheel_tags.hostTarget(major, minor, machine);
    return wheel_tags.supportedTags(arena, target);
}

/// Select the best installable file for a resolved (package, version): the
/// best-ranked matching wheel, or — when none and `allow_sdist` — the sdist.
fn selectFile(
    arena: std.mem.Allocator,
    provider: *Provider,
    tags: []const []const u8,
    package: ids.PackageId,
    ver_str: []const u8,
    allow_sdist: bool,
) !?models.FileEntry {
    const pf = try provider.page(package);
    var best: ?models.FileEntry = null;
    var best_rank: usize = std.math.maxInt(usize);
    var sdist: ?models.FileEntry = null;
    const provider_mod = @import("../resolver/provider.zig");
    for (pf.files) |f| {
        if (f.yanked) continue;
        switch (f.kind()) {
            .wheel => {
                const wn = wheel_filename.parse(f.filename) catch continue;
                if (!std.mem.eql(u8, wn.version, ver_str)) continue;
                const rank = (try wheel_tags.matchRank(arena, tags, wn)) orelse continue;
                if (rank < best_rank) {
                    best_rank = rank;
                    best = f;
                }
            },
            .sdist => {
                if (!allow_sdist) continue;
                const sv = provider_mod.sdistVersion(f.filename) orelse continue;
                if (std.mem.eql(u8, sv, ver_str)) sdist = f;
            },
            .other => {},
        }
    }
    return best orelse sdist;
}

pub fn renderVersion(arena: std.mem.Allocator, v: version.Version) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (v.release, 0..) |n, i| {
        if (i != 0) try buf.append(arena, '.');
        try buf.print(arena, "{d}", .{n});
    }
    return buf.toOwnedSlice(arena);
}

fn isSdist(fname: []const u8) bool {
    return std.mem.endsWith(u8, fname, ".tar.gz") or std.mem.endsWith(u8, fname, ".zip");
}

fn stripSha256(hash: []const u8) []const u8 {
    const prefix = "sha256:";
    if (std.mem.startsWith(u8, hash, prefix)) return hash[prefix.len..];
    return hash;
}

fn filenameFromUrl(url: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, url, '/') orelse return url;
    return url[slash + 1 ..];
}

//============================ tests ============================

const testing = std.testing;

test "stripSha256 and filenameFromUrl" {
    try testing.expectEqualStrings("abc", stripSha256("sha256:abc"));
    try testing.expectEqualStrings("abc", stripSha256("abc"));
    try testing.expectEqualStrings(
        "requests-2.32.3-py3-none-any.whl",
        filenameFromUrl("https://files.pythonhosted.org/x/requests-2.32.3-py3-none-any.whl"),
    );
}
