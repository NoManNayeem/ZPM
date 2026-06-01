//! Minimal argument parsing: split global flags from the subcommand and its
//! operands. ZPM's grammar is `zpm [global-flags] <command> [command-args]`.

const std = @import("std");

pub const Command = enum {
    init,
    add,
    remove,
    sync,
    lock,
    venv,
    help,
    version,

    pub fn fromString(s: []const u8) ?Command {
        const map = std.StaticStringMap(Command).initComptime(.{
            .{ "init", .init },
            .{ "add", .add },
            .{ "remove", .remove },
            .{ "rm", .remove },
            .{ "sync", .sync },
            .{ "lock", .lock },
            .{ "venv", .venv },
            .{ "help", .help },
            .{ "version", .version },
        });
        return map.get(s);
    }
};

pub const Parsed = struct {
    command: ?Command = null,
    /// Operands following the subcommand (e.g. package names for `add`).
    rest: []const []const u8 = &.{},
    json: bool = false,
    quiet: bool = false,
    verbose: u8 = 0,
    /// True when a global --help/-h or --version was seen before a command.
    want_help: bool = false,
    want_version: bool = false,
};

/// Parse argv (which still includes argv[0]). Recognized global flags are
/// accepted anywhere (before or after the subcommand). The first non-flag token
/// is the command; remaining non-flag tokens become its operands. `rest` is
/// allocated from `arena`.
pub fn parse(arena: std.mem.Allocator, argv: []const []const u8) error{OutOfMemory}!Parsed {
    var result: Parsed = .{};
    var operands: std.ArrayList([]const u8) = .empty;

    var i: usize = 1; // skip argv[0]
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];

        if (std.mem.eql(u8, arg, "--json")) {
            result.json = true;
        } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            result.quiet = true;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            result.verbose +|= 1;
        } else if (std.mem.eql(u8, arg, "-vv")) {
            result.verbose +|= 2;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            result.want_help = true;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            result.want_version = true;
        } else if (result.command == null) {
            // First non-flag token selects the command (unknown words leave
            // command null, surfacing usage).
            result.command = Command.fromString(arg);
            if (result.command == null) try operands.append(arena, arg);
        } else {
            try operands.append(arena, arg);
        }
    }

    result.rest = try operands.toOwnedSlice(arena);
    return result;
}

test "parse extracts command and operands" {
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const argv = &[_][]const u8{ "zpm", "--json", "add", "requests", "flask" };
    const p = try parse(ta.allocator(), argv);
    try std.testing.expectEqual(@as(?Command, .add), p.command);
    try std.testing.expect(p.json);
    try std.testing.expectEqual(@as(usize, 2), p.rest.len);
    try std.testing.expectEqualStrings("requests", p.rest[0]);
}

test "global flags accepted after the command" {
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const argv = &[_][]const u8{ "zpm", "add", "requests", "--json" };
    const p = try parse(ta.allocator(), argv);
    try std.testing.expectEqual(@as(?Command, .add), p.command);
    try std.testing.expect(p.json);
    try std.testing.expectEqual(@as(usize, 1), p.rest.len);
    try std.testing.expectEqualStrings("requests", p.rest[0]);
}

test "parse recognizes version flag with no command" {
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const argv = &[_][]const u8{ "zpm", "--version" };
    const p = try parse(ta.allocator(), argv);
    try std.testing.expect(p.want_version);
    try std.testing.expectEqual(@as(?Command, null), p.command);
}

test "rm aliases remove" {
    var ta = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ta.deinit();
    const argv = &[_][]const u8{ "zpm", "rm", "flask" };
    const p = try parse(ta.allocator(), argv);
    try std.testing.expectEqual(@as(?Command, .remove), p.command);
}
