//! `zpm remove <pkg>...` — drop dependencies from pyproject.toml, re-resolve,
//! rewrite zpm.lock, and re-sync the .venv.

const std = @import("std");
const Context = @import("../context.zig").Context;
const Client = @import("../registry/client.zig").Client;
const common = @import("common.zig");

pub fn run(ctx: *Context, args: []const []const u8) !u8 {
    if (args.len == 0) {
        ctx.ui.fatal("zpm remove: expected at least one package name", .{});
        return 2;
    }

    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var project = try common.readProject(ctx, arena);
    var deps = project.dependencies;
    var any_removed = false;
    for (args) |name| {
        var removed = false;
        const tmp: @TypeOf(project) = .{ .dependencies = deps };
        deps = try tmp.withoutDependency(arena, name, &removed);
        if (removed) {
            any_removed = true;
        } else {
            ctx.ui.info("zpm remove: '{s}' was not a dependency", .{name});
        }
    }
    if (!any_removed) {
        ctx.ui.fatal("zpm remove: nothing to remove", .{});
        return 1;
    }
    project.dependencies = deps;
    try common.writeProject(ctx, arena, project);

    // Re-resolve the remaining deps and re-lock/sync.
    const interp = common.discoverEnv(ctx, arena) catch {
        ctx.ui.fatal("zpm remove: no Python interpreter found on PATH", .{});
        return 1;
    };
    const env = common.targetEnv(interp);

    var client = Client.init(ctx.gpa, ctx.io);
    defer client.deinit();

    const resolved = if (project.dependencies.len == 0)
        &[_]common.Resolved{}
    else
        common.resolve(ctx, arena, &client, env, project.dependencies, true) catch |err| {
            ctx.ui.fatal("zpm remove: re-resolution failed: {s}", .{@errorName(err)});
            return 1;
        };

    const lock = try common.buildLock(arena, env, resolved);
    try common.writeLock(ctx, arena, lock);

    const installed = common.syncLock(ctx, arena, &client, interp, lock) catch |err| {
        ctx.ui.fatal("zpm remove: re-sync failed: {s}", .{@errorName(err)});
        return 1;
    };
    ctx.ui.info("Removed; {d} package(s) now in .venv", .{installed});
    return 0;
}
