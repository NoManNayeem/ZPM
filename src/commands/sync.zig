//! `zpm sync` — make the .venv exactly match zpm.lock. If no lock exists, hint
//! the user to run `zpm lock` first.

const std = @import("std");
const Context = @import("../context.zig").Context;
const Client = @import("../registry/client.zig").Client;
const common = @import("common.zig");

pub fn run(ctx: *Context, args: []const []const u8) !u8 {
    _ = args;
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lock = (try common.readLock(ctx, arena)) orelse {
        ctx.ui.fatal("zpm sync: no {s} found — run `zpm lock` first", .{common.lock_name});
        return 1;
    };

    const interp = common.discoverEnv(ctx, arena) catch {
        ctx.ui.fatal("zpm sync: no Python interpreter found on PATH", .{});
        return 1;
    };
    ctx.ui.info("Using Python {s}", .{interp.version_full});

    var client = Client.init(ctx.gpa, ctx.io);
    defer client.deinit();

    const installed = common.syncLock(ctx, arena, &client, interp, lock) catch |err| {
        ctx.ui.fatal("zpm sync: failed: {s}", .{@errorName(err)});
        return 1;
    };

    if (ctx.ui.json) {
        try ctx.ui.print("{{\"installed\":{d}}}\n", .{installed});
    } else {
        ctx.ui.info("Synced {d} package(s) into .venv", .{installed});
    }
    return 0;
}
