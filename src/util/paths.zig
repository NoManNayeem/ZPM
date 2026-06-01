//! Resolution of ZPM's on-disk locations.
//!
//! The cache/data root is `~/.zpm` by default, overridable via `$ZPM_HOME`.
//! HOME comes from the process environment (`$HOME` on POSIX, `$USERPROFILE`
//! on Windows). All returned paths are allocated in the provided allocator
//! (typically the process arena).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    NoHomeDirectory,
    OutOfMemory,
};

pub const Layout = struct {
    /// The ZPM root, e.g. /Users/x/.zpm
    root: []const u8,

    pub fn cacheDir(self: Layout, arena: Allocator) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.root, "cache" });
    }
    pub fn wheelsDir(self: Layout, arena: Allocator) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.root, "cache", "wheels" });
    }
    pub fn indexDir(self: Layout, arena: Allocator) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.root, "cache", "index" });
    }
    pub fn sdistsDir(self: Layout, arena: Allocator) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.root, "cache", "sdists" });
    }
    pub fn tmpDir(self: Layout, arena: Allocator) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.root, "tmp" });
    }
    pub fn pythonDir(self: Layout, arena: Allocator) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.root, "python" });
    }
};

/// Resolve the ZPM root from the environment. `$ZPM_HOME` wins; otherwise
/// `<home>/.zpm`.
pub fn resolve(arena: Allocator, environ: std.process.Environ) Error!Layout {
    if (environ.getPosix("ZPM_HOME")) |zpm_home| {
        return .{ .root = try arena.dupe(u8, zpm_home) };
    }
    const home = homeDir(environ) orelse return error.NoHomeDirectory;
    const root = std.fs.path.join(arena, &.{ home, ".zpm" }) catch return error.OutOfMemory;
    return .{ .root = root };
}

fn homeDir(environ: std.process.Environ) ?[]const u8 {
    if (environ.getPosix("HOME")) |h| {
        if (h.len > 0) return h;
    }
    if (environ.getPosix("USERPROFILE")) |h| {
        if (h.len > 0) return h;
    }
    return null;
}

//============================ tests ============================

const testing = std.testing;

test "resolve uses ZPM_HOME override" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();

    // Build a synthetic environment block with ZPM_HOME set.
    const block = [_:null]?[*:0]const u8{"ZPM_HOME=/tmp/zpmtest"};
    const environ: std.process.Environ = .{ .block = .{ .slice = &block } };

    const layout = try resolve(arena, environ);
    try testing.expectEqualStrings("/tmp/zpmtest", layout.root);
    const wheels = try layout.wheelsDir(arena);
    try testing.expectEqualStrings("/tmp/zpmtest/cache/wheels", wheels);
}

test "resolve falls back to HOME/.zpm" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();

    const block = [_:null]?[*:0]const u8{"HOME=/home/alice"};
    const environ: std.process.Environ = .{ .block = .{ .slice = &block } };

    const layout = try resolve(arena, environ);
    try testing.expectEqualStrings("/home/alice/.zpm", layout.root);
}

test "resolve errors with no home" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const environ: std.process.Environ = .empty;
    try testing.expectError(error.NoHomeDirectory, resolve(ta.allocator(), environ));
}
