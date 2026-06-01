//! The universal `zpm.lock` format (TOML) and its reader/writer.
//!
//! Schema (mirrors uv.lock's shape, trimmed to v0.1):
//!   version = 1
//!   revision = 1
//!   requires-python = ">=3.9"
//!   resolution-markers = [ "...", ... ]   # selectors of active forks
//!
//!   [[package]]
//!   name = "requests"
//!   version = "2.32.3"
//!   markers = [ "sys_platform == 'linux'", ... ]   # forks this row applies to
//!   [[package.wheels]]
//!   url = "https://.../requests-2.32.3-py3-none-any.whl"
//!   hash = "sha256:..."
//!   size = 64928
//!
//! Portable: a package row carries the full set of fork markers it applies to
//! and all its wheels, so install on any covered platform reads one lock.

const std = @import("std");
const Allocator = std.mem.Allocator;
const toml = @import("../toml/toml.zig");

pub const schema_version: i64 = 1;

pub const Wheel = struct {
    url: []const u8,
    /// "sha256:<hex>" form.
    hash: []const u8,
    size: ?u64 = null,
};

pub const Package = struct {
    name: []const u8,
    version: []const u8,
    /// Fork selectors under which this package/version applies (empty = all).
    markers: []const []const u8 = &.{},
    wheels: []const Wheel = &.{},
};

pub const Lock = struct {
    revision: i64 = 1,
    requires_python: ?[]const u8 = null,
    resolution_markers: []const []const u8 = &.{},
    packages: []const Package,

    //------------------------- writing -------------------------

    pub fn write(self: Lock, w: *std.Io.Writer) !void {
        try w.print("version = {d}\n", .{schema_version});
        try w.print("revision = {d}\n", .{self.revision});
        if (self.requires_python) |rp| {
            try w.writeAll("requires-python = ");
            try toml.writeString(w, rp);
            try w.writeByte('\n');
        }
        if (self.resolution_markers.len > 0) {
            try w.writeAll("resolution-markers = [");
            for (self.resolution_markers, 0..) |m, i| {
                if (i != 0) try w.writeAll(", ");
                try toml.writeString(w, m);
            }
            try w.writeAll("]\n");
        }

        for (self.packages) |pkg| {
            try w.writeAll("\n[[package]]\n");
            try w.writeAll("name = ");
            try toml.writeString(w, pkg.name);
            try w.writeByte('\n');
            try w.writeAll("version = ");
            try toml.writeString(w, pkg.version);
            try w.writeByte('\n');
            if (pkg.markers.len > 0) {
                try w.writeAll("markers = [");
                for (pkg.markers, 0..) |m, i| {
                    if (i != 0) try w.writeAll(", ");
                    try toml.writeString(w, m);
                }
                try w.writeAll("]\n");
            }
            for (pkg.wheels) |wh| {
                try w.writeAll("\n[[package.wheels]]\n");
                try w.writeAll("url = ");
                try toml.writeString(w, wh.url);
                try w.writeByte('\n');
                try w.writeAll("hash = ");
                try toml.writeString(w, wh.hash);
                try w.writeByte('\n');
                if (wh.size) |sz| try w.print("size = {d}\n", .{sz});
            }
        }
    }

    pub fn writeAlloc(self: Lock, arena: Allocator) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        var aw = std.Io.Writer.Allocating.fromArrayList(arena, &buf);
        try self.write(&aw.writer);
        return aw.written();
    }

    //------------------------- reading -------------------------

    pub fn parse(arena: Allocator, source: []const u8) !Lock {
        const root = try toml.parse(arena, source);

        var lock: Lock = .{ .packages = &.{} };
        if (root.get("revision")) |v| {
            if (v == .integer) lock.revision = v.integer;
        }
        lock.requires_python = root.getString("requires-python");
        if (root.get("resolution-markers")) |v| {
            lock.resolution_markers = try stringArray(arena, v);
        }

        if (root.get("package")) |pkgs_val| {
            if (pkgs_val == .array) {
                var pkgs: std.ArrayList(Package) = .empty;
                for (pkgs_val.array) |pv| {
                    if (pv != .table) continue;
                    const pt = pv.table;
                    var pkg: Package = .{
                        .name = pt.getString("name") orelse continue,
                        .version = pt.getString("version") orelse continue,
                    };
                    if (pt.get("markers")) |m| pkg.markers = try stringArray(arena, m);
                    if (pt.get("wheels")) |wv| {
                        if (wv == .array) {
                            var whs: std.ArrayList(Wheel) = .empty;
                            for (wv.array) |wvi| {
                                if (wvi != .table) continue;
                                const wt = wvi.table;
                                var wh: Wheel = .{
                                    .url = wt.getString("url") orelse continue,
                                    .hash = wt.getString("hash") orelse continue,
                                };
                                if (wt.get("size")) |sz| {
                                    if (sz == .integer and sz.integer >= 0) wh.size = @intCast(sz.integer);
                                }
                                try whs.append(arena, wh);
                            }
                            pkg.wheels = try whs.toOwnedSlice(arena);
                        }
                    }
                    try pkgs.append(arena, pkg);
                }
                lock.packages = try pkgs.toOwnedSlice(arena);
            }
        }
        return lock;
    }
};

fn stringArray(arena: Allocator, v: toml.Value) ![]const []const u8 {
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array) |item| {
        if (item == .string) try out.append(arena, item.string);
    }
    return out.toOwnedSlice(arena);
}

//============================ tests ============================

const testing = std.testing;

test "write then parse round-trips a lock" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();

    const wheels = [_]Wheel{.{
        .url = "https://files.pythonhosted.org/x/requests-2.32.3-py3-none-any.whl",
        .hash = "sha256:abc123",
        .size = 64928,
    }};
    const packages = [_]Package{
        .{
            .name = "requests",
            .version = "2.32.3",
            .markers = &.{ "sys_platform == 'linux'", "sys_platform == 'darwin'" },
            .wheels = &wheels,
        },
        .{ .name = "urllib3", .version = "2.2.0" },
    };
    const lock: Lock = .{
        .revision = 1,
        .requires_python = ">=3.9",
        .resolution_markers = &.{ "sys_platform == 'linux'", "sys_platform == 'darwin'" },
        .packages = &packages,
    };

    const text = try lock.writeAlloc(arena);
    // Sanity: the text mentions the headers.
    try testing.expect(std.mem.indexOf(u8, text, "[[package]]") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[[package.wheels]]") != null);

    const parsed = try Lock.parse(arena, text);
    try testing.expectEqual(@as(i64, 1), parsed.revision);
    try testing.expectEqualStrings(">=3.9", parsed.requires_python.?);
    try testing.expectEqual(@as(usize, 2), parsed.resolution_markers.len);
    try testing.expectEqual(@as(usize, 2), parsed.packages.len);

    const req = parsed.packages[0];
    try testing.expectEqualStrings("requests", req.name);
    try testing.expectEqualStrings("2.32.3", req.version);
    try testing.expectEqual(@as(usize, 2), req.markers.len);
    try testing.expectEqual(@as(usize, 1), req.wheels.len);
    try testing.expectEqualStrings("sha256:abc123", req.wheels[0].hash);
    try testing.expectEqual(@as(u64, 64928), req.wheels[0].size.?);

    try testing.expectEqualStrings("urllib3", parsed.packages[1].name);
    try testing.expectEqual(@as(usize, 0), parsed.packages[1].wheels.len);
}
