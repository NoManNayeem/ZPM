//! PEP 427 wheel filename parsing.
//!
//! Format: {distribution}-{version}(-{build})?-{pythontag}-{abitag}-{platformtag}.whl
//!   - distribution: project name, normalized then '-' -> '_'
//!   - build: optional, starts with a digit, NOT part of the version
//!   - the final three components are compatibility tags; each may be a
//!     compressed set joined by '.', e.g. "py2.py3-none-any".
//! Components after the version contain no '-', so we can split from the right.

const std = @import("std");

pub const ParseError = error{
    NotAWheel,
    TooFewParts,
    EmptyComponent,
};

pub const WheelName = struct {
    distribution: []const u8,
    version: []const u8,
    build: ?[]const u8 = null,
    python_tag: []const u8,
    abi_tag: []const u8,
    platform_tag: []const u8,

    /// Expand the compressed tag sets into individual `{py}-{abi}-{plat}`
    /// tags. Caller provides the arena. e.g. "py2.py3", "none", "any" yields
    /// "py2-none-any" and "py3-none-any".
    pub fn expandTags(self: WheelName, arena: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var py_it = std.mem.splitScalar(u8, self.python_tag, '.');
        while (py_it.next()) |py| {
            var abi_it = std.mem.splitScalar(u8, self.abi_tag, '.');
            while (abi_it.next()) |abi| {
                var plat_it = std.mem.splitScalar(u8, self.platform_tag, '.');
                while (plat_it.next()) |plat| {
                    try out.append(arena, try std.fmt.allocPrint(arena, "{s}-{s}-{s}", .{ py, abi, plat }));
                }
            }
        }
        return out.toOwnedSlice(arena);
    }
};

pub fn parse(filename: []const u8) ParseError!WheelName {
    if (!std.mem.endsWith(u8, filename, ".whl")) return error.NotAWheel;
    const stem = filename[0 .. filename.len - 4];

    // Split on '-'. The last three are tags; before them is version (and
    // optional build); the first is the distribution.
    var parts: [16][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, stem, '-');
    while (it.next()) |p| {
        if (n >= parts.len) return error.TooFewParts; // pathologically long
        parts[n] = p;
        n += 1;
    }
    // Minimum: dist, version, py, abi, plat = 5.
    if (n < 5) return error.TooFewParts;

    const platform_tag = parts[n - 1];
    const abi_tag = parts[n - 2];
    const python_tag = parts[n - 3];
    const distribution = parts[0];

    // Between distribution (index 0) and the three tags lie version and an
    // optional build tag. If there are 6 parts, index 2 is the build tag.
    var version: []const u8 = undefined;
    var build: ?[]const u8 = null;
    const middle_count = (n - 3) - 1; // parts strictly between dist and tags + version slot
    if (middle_count == 1) {
        version = parts[1];
    } else if (middle_count == 2) {
        version = parts[1];
        build = parts[2];
    } else {
        // Versions never contain '-', so anything else is malformed.
        return error.TooFewParts;
    }

    inline for (.{ distribution, version, python_tag, abi_tag, platform_tag }) |c| {
        if (c.len == 0) return error.EmptyComponent;
    }

    return .{
        .distribution = distribution,
        .version = version,
        .build = build,
        .python_tag = python_tag,
        .abi_tag = abi_tag,
        .platform_tag = platform_tag,
    };
}

//============================ tests ============================

const testing = std.testing;

test "parse pure-python wheel" {
    const w = try parse("requests-2.32.3-py3-none-any.whl");
    try testing.expectEqualStrings("requests", w.distribution);
    try testing.expectEqualStrings("2.32.3", w.version);
    try testing.expect(w.build == null);
    try testing.expectEqualStrings("py3", w.python_tag);
    try testing.expectEqualStrings("none", w.abi_tag);
    try testing.expectEqualStrings("any", w.platform_tag);
}

test "parse compiled manylinux wheel" {
    const w = try parse("numpy-2.3.2-cp313-cp313-manylinux_2_17_x86_64.whl");
    try testing.expectEqualStrings("numpy", w.distribution);
    try testing.expectEqualStrings("2.3.2", w.version);
    try testing.expectEqualStrings("cp313", w.python_tag);
    try testing.expectEqualStrings("cp313", w.abi_tag);
    try testing.expectEqualStrings("manylinux_2_17_x86_64", w.platform_tag);
}

test "parse wheel with build tag" {
    const w = try parse("foo-1.0-1-py3-none-any.whl");
    try testing.expectEqualStrings("foo", w.distribution);
    try testing.expectEqualStrings("1.0", w.version);
    try testing.expectEqualStrings("1", w.build.?);
}

test "expand compressed tag set" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const w = try parse("six-1.16.0-py2.py3-none-any.whl");
    const tags = try w.expandTags(ta.allocator());
    try testing.expectEqual(@as(usize, 2), tags.len);
    try testing.expectEqualStrings("py2-none-any", tags[0]);
    try testing.expectEqualStrings("py3-none-any", tags[1]);
}

test "reject non-wheel and malformed" {
    try testing.expectError(error.NotAWheel, parse("requests-2.32.3.tar.gz"));
    try testing.expectError(error.TooFewParts, parse("foo-1.0.whl"));
}
