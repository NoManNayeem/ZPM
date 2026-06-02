//! `zpm lock` — resolve the project's dependencies and write zpm.lock. Does NOT
//! touch the environment (no install).

const std = @import("std");
const Context = @import("../context.zig").Context;
const Client = @import("../registry/client.zig").Client;
const common = @import("common.zig");

pub fn run(ctx: *Context, args: []const []const u8) !u8 {
    _ = args;
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const project = try common.readProject(ctx, arena);
    if (project.dependencies.len == 0) {
        ctx.ui.info("zpm lock: no dependencies to resolve", .{});
        const empty = try common.buildLock(arena, undefined, &.{});
        try common.writeLock(ctx, arena, empty);
        return 0;
    }

    const interp = common.discoverEnv(ctx, arena) catch {
        ctx.ui.fatal("zpm lock: no Python interpreter found on PATH", .{});
        return 1;
    };
    const env = common.targetEnv(interp);

    var client = Client.init(ctx.gpa, ctx.io);
    defer client.deinit();

    ctx.ui.info("Resolving dependencies...", .{});
    const resolved = common.resolve(ctx, arena, &client, env, project.dependencies, true) catch |err| {
        switch (err) {
            error.NoSolution => ctx.ui.fatal("zpm lock: no solution — requirements conflict", .{}),
            else => ctx.ui.fatal("zpm lock: resolution failed: {s}", .{@errorName(err)}),
        }
        return 1;
    };

    const lock = try common.buildLock(arena, env, resolved);
    try common.writeLock(ctx, arena, lock);

    if (ctx.ui.json) {
        try ctx.ui.print("{{\"locked\":{d}}}\n", .{resolved.len});
    } else {
        ctx.ui.info("Locked {d} package(s) to {s}", .{ resolved.len, common.lock_name });
    }
    return 0;
}
