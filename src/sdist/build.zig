//! Best-effort source-distribution build (PEP 517) via a Python found on PATH.
//!
//! When resolution selects a package that has no wheel compatible with the
//! target, ZPM can fall back to building one from its sdist. Building requires
//! a working Python + build frontend, which undercuts the "no Python needed"
//! story — hence "best effort": we shell out to the venv/base interpreter's
//! `pip wheel` to produce a wheel into an output dir, then hand that wheel to
//! the normal installer. If no Python or pip is available, the caller surfaces
//! a clear error.
//!
//! We use `pip wheel` rather than `python -m build` because pip is far more
//! commonly present and handles fetching build deps itself. This is a pragmatic
//! v0.1 choice; a pure PEP 517 frontend is a later refinement.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = error{
    BuildFailed,
    NoWheelProduced,
    OutOfMemory,
} || anyerror;

/// Build a wheel from `sdist_path` (a .tar.gz/.zip on disk) using `python`'s
/// pip, writing into `out_dir`. Returns the built wheel's path (in `arena`).
pub fn buildWheel(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    python: []const u8,
    sdist_path: []const u8,
    out_dir: []const u8,
) Error![]const u8 {
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(io, out_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    // pip wheel --no-deps --no-build-isolation? Keep build isolation ON so pip
    // fetches build backends; --no-deps so it only builds THIS sdist (ZPM has
    // already resolved the dependency graph).
    const argv = [_][]const u8{
        python,        "-m",   "pip",      "wheel",
        "--no-deps",   "--wheel-dir", out_dir, sdist_path,
    };
    const result = std.process.run(gpa, io, .{ .argv = &argv }) catch return error.BuildFailed;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.BuildFailed;

    // Find the .whl that pip produced in out_dir.
    return findWheel(io, arena, out_dir) orelse error.NoWheelProduced;
}

fn findWheel(io: Io, arena: Allocator, out_dir: []const u8) ?[]const u8 {
    var dir = Io.Dir.cwd().openDir(io, out_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".whl")) {
            return std.fs.path.join(arena, &.{ out_dir, entry.name }) catch null;
        }
    }
    return null;
}

//============================ tests ============================

const testing = std.testing;

test "findWheel locates a produced wheel" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();

    const dir = "/tmp/zpm-sdist-test";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    Io.Dir.cwd().createDirPath(io, dir) catch {};
    const whl = dir ++ "/foo-1.0-py3-none-any.whl";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = whl, .data = "PK" });

    const found = findWheel(io, arena, dir).?;
    try testing.expect(std.mem.endsWith(u8, found, "foo-1.0-py3-none-any.whl"));
}

test "findWheel returns null when none present" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();

    const dir = "/tmp/zpm-sdist-empty";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    Io.Dir.cwd().createDirPath(io, dir) catch {};
    try testing.expect(findWheel(io, ta.allocator(), dir) == null);
}
