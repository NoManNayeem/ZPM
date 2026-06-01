//! Content-addressed artifact cache under `~/.zpm/cache`.
//!
//! Wheels and sdists are stored at `cache/wheels/<sha256-hex>/<filename>` —
//! keyed by their verified content hash, so identical artifacts dedupe and a
//! present file is known-good. Writes are crash/race-safe: the bytes are
//! streamed to a unique temp file under `~/.zpm/tmp`, fsync'd implicitly by
//! close, then atomically renamed into place (the rename is the commit point).
//!
//! For the MVP the download is buffered in memory (wheels are tens of MB at
//! most and we already hold them to hash); a streaming-to-disk path with an
//! incremental hasher is a later optimization noted in the plan.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const hash = @import("hash.zig");
const paths = @import("../util/paths.zig");
const client_mod = @import("../registry/client.zig");
const Client = client_mod.Client;

pub const Error = error{
    HashMismatch,
    OutOfMemory,
} || anyerror;

pub const Cache = struct {
    io: Io,
    gpa: Allocator,
    layout: paths.Layout,
    /// Monotonic counter for temp-file names (Date.now/random are unavailable
    /// and would hurt reproducibility; a per-process counter suffices since the
    /// final name is content-addressed and the rename is atomic).
    tmp_seq: u64 = 0,

    pub fn init(io: Io, gpa: Allocator, layout: paths.Layout) Cache {
        return .{ .io = io, .gpa = gpa, .layout = layout };
    }

    /// Path where an artifact with `sha256_hex` and `filename` lives once
    /// cached. Allocated in `arena`.
    pub fn artifactPath(self: Cache, arena: Allocator, sha256_hex: []const u8, filename: []const u8) ![]const u8 {
        const wheels = try self.layout.wheelsDir(arena);
        return std.fs.path.join(arena, &.{ wheels, sha256_hex, filename });
    }

    /// True if an artifact is already cached and present.
    pub fn isCached(self: Cache, arena: Allocator, sha256_hex: []const u8, filename: []const u8) bool {
        const path = self.artifactPath(arena, sha256_hex, filename) catch return false;
        Io.Dir.cwd().access(self.io, path, .{}) catch return false;
        return true;
    }

    /// Ensure an artifact is present in the cache, downloading + verifying if
    /// needed. Returns the on-disk path (in `arena`). `expected_sha256` is the
    /// lowercase hex digest from the index.
    pub fn ensure(
        self: *Cache,
        arena: Allocator,
        client: *Client,
        url: []const u8,
        filename: []const u8,
        expected_sha256: []const u8,
    ) Error![]const u8 {
        if (self.isCached(arena, expected_sha256, filename)) {
            return self.artifactPath(arena, expected_sha256, filename);
        }

        const bytes = try client.get(arena, url, &.{}, client_mod.default_max_body);
        if (!hash.verifyHex(bytes, expected_sha256)) return error.HashMismatch;

        return self.store(arena, expected_sha256, filename, bytes);
    }

    /// Store already-verified bytes at the content-addressed path via atomic
    /// temp-then-rename. Returns the final path.
    pub fn store(
        self: *Cache,
        arena: Allocator,
        sha256_hex: []const u8,
        filename: []const u8,
        bytes: []const u8,
    ) Error![]const u8 {
        const cwd = Io.Dir.cwd();

        // Ensure tmp and destination directories exist.
        const tmp_dir = try self.layout.tmpDir(arena);
        try createDirPathIgnoreExisting(cwd, self.io, tmp_dir);

        const wheels = try self.layout.wheelsDir(arena);
        const dest_dir = try std.fs.path.join(arena, &.{ wheels, sha256_hex });
        try createDirPathIgnoreExisting(cwd, self.io, dest_dir);

        const final_path = try std.fs.path.join(arena, &.{ dest_dir, filename });

        // Another process may have populated it meanwhile.
        if (self.isCached(arena, sha256_hex, filename)) return final_path;

        // Write to a unique temp file, then rename into place.
        self.tmp_seq += 1;
        const tmp_name = try std.fmt.allocPrint(arena, "dl-{s}-{d}.part", .{ sha256_hex, self.tmp_seq });
        const tmp_path = try std.fs.path.join(arena, &.{ tmp_dir, tmp_name });

        {
            var file = try cwd.createFile(self.io, tmp_path, .{ .truncate = true });
            defer file.close(self.io);
            var wbuf: [64 * 1024]u8 = undefined;
            var fw = file.writer(self.io, &wbuf);
            try fw.interface.writeAll(bytes);
            try fw.interface.flush();
        }

        cwd.rename(tmp_path, cwd, final_path, self.io) catch |err| {
            // If the destination now exists (race), treat as success.
            if (self.isCached(arena, sha256_hex, filename)) return final_path;
            return err;
        };

        return final_path;
    }
};

/// makePath-equivalent that tolerates the path already existing.
fn createDirPathIgnoreExisting(dir: Io.Dir, io: Io, sub_path: []const u8) !void {
    dir.createDirPath(io, sub_path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

//============================ tests ============================

const testing = std.testing;

test "store writes content-addressed and reports cached" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();

    // Use a unique temp root so the test is hermetic. The destination is
    // content-addressed, so a fixed suffix is fine as long as we clean up.
    const root = "/tmp/zpm-cache-test-store";
    Io.Dir.cwd().deleteTree(io, root) catch {};
    const layout: paths.Layout = .{ .root = root };
    defer Io.Dir.cwd().deleteTree(io, root) catch {};

    var cache = Cache.init(io, testing.allocator, layout);

    const data = "hello wheel bytes";
    const digest = hash.sha256(data);
    const hex = try hash.toHexAlloc(arena, digest);

    try testing.expect(!cache.isCached(arena, hex, "pkg.whl"));
    const path = try cache.store(arena, hex, "pkg.whl", data);
    try testing.expect(std.mem.endsWith(u8, path, "pkg.whl"));
    try testing.expect(cache.isCached(arena, hex, "pkg.whl"));

    // Round-trip the bytes back.
    const read = try Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    try testing.expectEqualStrings(data, read);
}

test "artifactPath places file under sha dir" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();
    var threaded = std.Io.Threaded.init_single_threaded;
    const cache = Cache.init(threaded.io(), testing.allocator, .{ .root = "/x/.zpm" });
    const p = try cache.artifactPath(arena, "abcd", "foo.whl");
    try testing.expectEqualStrings("/x/.zpm/cache/wheels/abcd/foo.whl", p);
}
