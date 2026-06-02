//! `zpm add <pkg>...` — add requirements to pyproject.toml, resolve the full
//! graph against PyPI, write zpm.lock, and sync the .venv.

const std = @import("std");
const Context = @import("../context.zig").Context;
const Client = @import("../registry/client.zig").Client;
const common = @import("common.zig");

pub fn run(ctx: *Context, args: []const []const u8) !u8 {
    if (args.len == 0) {
        ctx.ui.fatal("zpm add: expected at least one package name", .{});
        return 2;
    }

    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Merge the new specs into pyproject.toml's dependency list.
    var project = try common.readProject(ctx, arena);
    var deps = project.dependencies;
    for (args) |spec| {
        const tmp: @TypeOf(project) = .{ .dependencies = deps };
        deps = try tmp.withDependency(arena, spec);
    }
    project.dependencies = deps;
    if (project.name.len == 0) project.name = "app";
    try common.writeProject(ctx, arena, project);

    // Discover interpreter + resolve the full dependency list.
    const interp = common.discoverEnv(ctx, arena) catch {
        ctx.ui.fatal("zpm add: no Python interpreter found on PATH", .{});
        return 1;
    };
    ctx.ui.info("Using Python {s} ({s})", .{ interp.version_full, interp.path });
    const env = common.targetEnv(interp);

    var client = Client.init(ctx.gpa, ctx.io);
    defer client.deinit();

    ctx.ui.info("Resolving dependencies...", .{});
    const resolved = common.resolve(ctx, arena, &client, env, project.dependencies, true) catch |err| {
        switch (err) {
            error.NoSolution => ctx.ui.fatal("zpm add: no solution — requirements conflict", .{}),
            else => ctx.ui.fatal("zpm add: resolution failed: {s}", .{@errorName(err)}),
        }
        return 1;
    };

    // Write the lock and sync.
    const lock = try common.buildLock(arena, env, resolved);
    try common.writeLock(ctx, arena, lock);

    if (ctx.ui.json) {
        try ctx.ui.print("{{\"resolved\":[", .{});
        for (resolved, 0..) |r, i| {
            if (i != 0) try ctx.ui.print(",", .{});
            try ctx.ui.print("{{\"name\":\"{s}\",\"version\":\"{s}\"}}", .{ r.name, r.version_str });
        }
        try ctx.ui.print("]}}\n", .{});
    } else {
        ctx.ui.info("Resolved {d} package(s):", .{resolved.len});
        for (resolved) |r| ctx.ui.info("  {s} {s}", .{ r.name, r.version_str });
    }

    const installed = common.syncLock(ctx, arena, &client, interp, lock) catch |err| {
        ctx.ui.fatal("zpm add: install failed: {s}", .{@errorName(err)});
        return 1;
    };
    ctx.ui.info("Installed {d} package(s) into .venv", .{installed});
    return 0;
}
