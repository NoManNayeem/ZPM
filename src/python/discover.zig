//! Discover a usable base Python interpreter on the system (MVP). We shell out
//! to a candidate `python3`/`python` and ask it for its executable path and
//! version via a one-line script, so we get the real sys.executable and
//! version regardless of PATH shims.
//!
//! Managed interpreter downloads (python-build-standalone) are a post-v0.1
//! feature; here we only locate an existing interpreter to base a venv on.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = error{
    NoInterpreterFound,
    OutOfMemory,
} || anyerror;

pub const Interpreter = struct {
    /// Absolute path to the interpreter (sys.executable).
    path: []const u8,
    /// Full version, e.g. "3.12.4".
    version_full: []const u8,
    /// Short "3.12".
    version_short: []const u8,
};

const probe_script =
    "import sys;" ++
    "print(sys.executable);" ++
    "print('%d.%d.%d' % sys.version_info[:3]);" ++
    "print('%d.%d' % sys.version_info[:2])";

/// Try candidate interpreter names on PATH until one responds. Returns its
/// real path and version.
pub fn discover(io: Io, gpa: Allocator, arena: Allocator) Error!Interpreter {
    const candidates = [_][]const u8{ "python3", "python" };
    for (candidates) |cand| {
        if (probe(io, gpa, arena, cand)) |interp| {
            return interp;
        } else |_| {}
    }
    return error.NoInterpreterFound;
}

fn probe(io: Io, gpa: Allocator, arena: Allocator, exe: []const u8) Error!Interpreter {
    const argv = [_][]const u8{ exe, "-c", probe_script };
    const result = std.process.run(gpa, io, .{
        .argv = &argv,
    }) catch return error.NoInterpreterFound;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    if (result.term != .exited or result.term.exited != 0) return error.NoInterpreterFound;

    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, result.stdout, " \r\n"), '\n');
    const path = std.mem.trim(u8, lines.next() orelse return error.NoInterpreterFound, " \r");
    const full = std.mem.trim(u8, lines.next() orelse return error.NoInterpreterFound, " \r");
    const short = std.mem.trim(u8, lines.next() orelse return error.NoInterpreterFound, " \r");

    return .{
        .path = try arena.dupe(u8, path),
        .version_full = try arena.dupe(u8, full),
        .version_short = try arena.dupe(u8, short),
    };
}

//============================ tests ============================

const testing = std.testing;

test "discover finds the system python (if present)" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();

    const interp = discover(io, testing.allocator, ta.allocator()) catch |err| {
        // CI without python: acceptable skip.
        if (err == error.NoInterpreterFound) return error.SkipZigTest;
        return err;
    };
    try testing.expect(interp.path.len > 0);
    // version_short looks like "3.x"
    try testing.expect(std.mem.indexOfScalar(u8, interp.version_short, '.') != null);
}
