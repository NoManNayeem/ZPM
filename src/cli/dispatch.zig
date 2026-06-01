//! Command dispatch. Translates parsed args into a command invocation and is
//! the single place that maps errors to an exit code. Commands are currently
//! stubs; they will be filled in as lower layers (registry, resolver, wheel,
//! venv) come online.

const std = @import("std");
const args_mod = @import("args.zig");
const Context = @import("../context.zig").Context;
const main_mod = @import("../main.zig");
const add_cmd = @import("../commands/add.zig");
const init_cmd = @import("../commands/init.zig");
const lock_cmd = @import("../commands/lock.zig");
const sync_cmd = @import("../commands/sync.zig");
const remove_cmd = @import("../commands/remove.zig");

const usage =
    \\zpm — Zig Python Manager ({s})
    \\
    \\Usage: zpm [options] <command> [args]
    \\
    \\Commands:
    \\  init            Create pyproject.toml + zpm.lock in the current directory
    \\  add <pkg>...    Add dependencies, resolve, and sync the environment
    \\  remove <pkg>... Remove dependencies, re-resolve, and sync
    \\  sync            Make the environment match zpm.lock
    \\  lock            Resolve dependencies and write zpm.lock
    \\  venv            Create a virtual environment (.venv/)
    \\
    \\Options:
    \\  --json          Emit machine-readable output on stdout
    \\  -q, --quiet     Suppress status output
    \\  -v, -vv         Increase verbosity
    \\  -V, --version   Print version
    \\  -h, --help      Print this help
    \\
;

pub fn run(ctx: *Context, argv: []const []const u8) u8 {
    const parsed = args_mod.parse(ctx.arena, argv) catch {
        ctx.ui.fatal("zpm: out of memory parsing arguments", .{});
        return 1;
    };

    // Apply global flags to the UI before producing any output.
    ctx.ui.json = parsed.json;
    if (parsed.quiet) ctx.ui.verbosity = .quiet;
    if (parsed.verbose == 1) ctx.ui.verbosity = .verbose;
    if (parsed.verbose >= 2) ctx.ui.verbosity = .debug;

    if (parsed.want_version) return printVersion(ctx);
    if (parsed.want_help or parsed.command == null) return printUsage(ctx);

    const command = parsed.command.?;
    return invoke(ctx, command, parsed.rest) catch |err| {
        ctx.ui.fatal("zpm: {s} failed: {s}", .{ @tagName(command), @errorName(err) });
        return 1;
    };
}

fn invoke(ctx: *Context, command: args_mod.Command, rest: []const []const u8) !u8 {
    switch (command) {
        .version => return printVersion(ctx),
        .help => return printUsage(ctx),
        .init => return init_cmd.run(ctx, rest),
        .add => return add_cmd.run(ctx, rest),
        .remove => return remove_cmd.run(ctx, rest),
        .sync => return sync_cmd.run(ctx, rest),
        .lock => return lock_cmd.run(ctx, rest),
        .venv => return stub(ctx, "venv", rest),
    }
}

fn printVersion(ctx: *Context) u8 {
    if (ctx.ui.json) {
        ctx.ui.print("{{\"version\":\"{s}\"}}\n", .{main_mod.version}) catch {};
    } else {
        ctx.ui.print("zpm {s}\n", .{main_mod.version}) catch {};
    }
    return 0;
}

fn printUsage(ctx: *Context) u8 {
    ctx.ui.print(usage, .{main_mod.version}) catch {};
    return 0;
}

/// Temporary placeholder until each command is implemented.
fn stub(ctx: *Context, name: []const u8, rest: []const []const u8) !u8 {
    ctx.ui.info("zpm {s}: not yet implemented ({d} arg(s))", .{ name, rest.len });
    return 0;
}

test "dispatch version returns 0" {
    var threaded = std.Io.Threaded.init_single_threaded;
    var ctx = Context.init(.{
        .io = threaded.io(),
        .gpa = std.testing.allocator,
        .arena = std.testing.allocator,
        .environ = .empty,
    });
    defer ctx.deinit();
    const argv = &[_][]const u8{ "zpm", "version" };
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, argv));
}
