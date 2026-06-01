//! Core metadata (METADATA file) parsing — the email/RFC822-style key:value
//! header format shared by wheels' `.dist-info/METADATA` and the standalone
//! `.metadata` files served by PEP 658. We extract the fields the resolver
//! needs: Requires-Dist (repeatable), Requires-Python, Name, Version, and
//! Provides-Extra.
//!
//! The format: header lines `Key: value`, continuation lines folded with
//! leading whitespace, a blank line, then the free-text body (the long
//! description) which we ignore. Keys are case-insensitive.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Metadata = struct {
    name: ?[]const u8 = null,
    version: ?[]const u8 = null,
    requires_python: ?[]const u8 = null,
    /// Raw PEP 508 requirement strings from Requires-Dist headers.
    requires_dist: []const []const u8 = &.{},
    /// Extra names declared via Provides-Extra.
    provides_extra: []const []const u8 = &.{},
};

pub fn parse(arena: Allocator, content: []const u8) !Metadata {
    var name: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    var requires_python: ?[]const u8 = null;
    var requires_dist: std.ArrayList([]const u8) = .empty;
    var provides_extra: std.ArrayList([]const u8) = .empty;

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        // Blank line => end of headers; ignore the body.
        if (line.len == 0) break;
        // Continuation lines (folded) start with whitespace; the resolver
        // doesn't need folded values, so skip them.
        if (line[0] == ' ' or line[0] == '\t') continue;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(key, "Name")) {
            name = try arena.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Version")) {
            version = try arena.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Requires-Python")) {
            requires_python = try arena.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Requires-Dist")) {
            try requires_dist.append(arena, try arena.dupe(u8, value));
        } else if (std.ascii.eqlIgnoreCase(key, "Provides-Extra")) {
            try provides_extra.append(arena, try arena.dupe(u8, value));
        }
    }

    return .{
        .name = name,
        .version = version,
        .requires_python = requires_python,
        .requires_dist = try requires_dist.toOwnedSlice(arena),
        .provides_extra = try provides_extra.toOwnedSlice(arena),
    };
}

//============================ tests ============================

const testing = std.testing;

const sample =
    "Metadata-Version: 2.1\n" ++
    "Name: requests\n" ++
    "Version: 2.32.3\n" ++
    "Requires-Python: >=3.8\n" ++
    "Requires-Dist: charset-normalizer (<4,>=2)\n" ++
    "Requires-Dist: idna (<4,>=2.5)\n" ++
    "Requires-Dist: urllib3 (<3,>=1.21.1)\n" ++
    "Requires-Dist: PySocks (!=1.5.7,>=1.5.6) ; extra == 'socks'\n" ++
    "Provides-Extra: socks\n" ++
    "\n" ++
    "This is the long description and should be ignored.\n" ++
    "Requires-Dist: not-a-real-dep (this is in the body)\n";

test "parse core metadata fields" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();

    const md = try parse(arena, sample);
    try testing.expectEqualStrings("requests", md.name.?);
    try testing.expectEqualStrings("2.32.3", md.version.?);
    try testing.expectEqualStrings(">=3.8", md.requires_python.?);
    // 4 Requires-Dist in headers; the body line is NOT counted.
    try testing.expectEqual(@as(usize, 4), md.requires_dist.len);
    try testing.expectEqualStrings("charset-normalizer (<4,>=2)", md.requires_dist[0]);
    try testing.expectEqual(@as(usize, 1), md.provides_extra.len);
    try testing.expectEqualStrings("socks", md.provides_extra[0]);
}

test "parse tolerates missing fields" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const md = try parse(ta.allocator(), "Metadata-Version: 2.1\nName: foo\n\n");
    try testing.expectEqualStrings("foo", md.name.?);
    try testing.expect(md.version == null);
    try testing.expectEqual(@as(usize, 0), md.requires_dist.len);
}
