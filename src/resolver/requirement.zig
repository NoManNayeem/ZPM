//! PEP 508 dependency specifiers.
//!
//! Grammar:
//!   requirement := name [extras] (versionspec | '@' url) [';' marker]
//!   extras      := '[' name (',' name)* ']'
//!   name        := identifier (letters, digits, '.', '-', '_')
//!
//! Examples this must parse:
//!   "requests"
//!   "requests >= 2.8.1, == 2.8.*"
//!   "requests [security,tests] >= 2.8.1 ; python_version < '3.7'"
//!   "name @ https://example.com/pkg.whl ; sys_platform == 'linux'"
//!
//! Names are normalized (PEP 503): lowercase, runs of [-_.] collapsed to '-'.
//! The version specifier text is parsed into a `VersionSet` (see version_set),
//! and the optional marker into a marker AST (see marker). All allocations use
//! the provided arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vset = @import("version_set.zig");
const marker = @import("marker.zig");

pub const ParseError = error{
    EmptyName,
    InvalidName,
    UnterminatedExtras,
    OutOfMemory,
} || vset.SpecError || marker.ParseError;

pub const Requirement = struct {
    /// PEP 503 normalized name.
    name: []const u8,
    extras: []const []const u8 = &.{},
    /// Version constraint. Defaults to "any" when no specifier is given.
    version_set: vset.VersionSet,
    /// `===` arbitrary-equality literal, if the specifier used `===`.
    arbitrary: ?vset.Arbitrary = null,
    /// Direct URL (the `@ url` form), mutually exclusive with a specifier.
    url: ?[]const u8 = null,
    /// Optional environment marker AST (null = unconditional).
    marker: ?*const marker.Node = null,

    /// Whether this requirement applies under `env` (tri-state for partial
    /// environments). No marker => always `yes`.
    pub fn applies(self: Requirement, arena: Allocator, env: marker.Env) marker.Tri {
        const m = self.marker orelse return .yes;
        return marker.eval(arena, m, env);
    }
};

/// Normalize a project name per PEP 503: lowercase and collapse runs of
/// `-`, `_`, `.` into a single `-`. Allocates in `arena`.
pub fn normalizeName(arena: Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var prev_sep = false;
    for (name) |ch| {
        const c = std.ascii.toLower(ch);
        if (c == '-' or c == '_' or c == '.') {
            if (!prev_sep) {
                try out.append(arena, '-');
                prev_sep = true;
            }
        } else {
            try out.append(arena, c);
            prev_sep = false;
        }
    }
    return out.toOwnedSlice(arena);
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

pub fn parse(arena: Allocator, input: []const u8) ParseError!Requirement {
    var s = std.mem.trim(u8, input, " \t");
    if (s.len == 0) return error.EmptyName;

    // name
    var idx: usize = 0;
    while (idx < s.len and isNameChar(s[idx])) idx += 1;
    if (idx == 0) return error.EmptyName;
    const raw_name = s[0..idx];
    const name = try normalizeName(arena, raw_name);
    s = std.mem.trimStart(u8, s[idx..], " \t");

    var req: Requirement = .{ .name = name, .version_set = try vset.VersionSet.any(arena) };

    // [extras]
    if (s.len > 0 and s[0] == '[') {
        const close = std.mem.indexOfScalar(u8, s, ']') orelse return error.UnterminatedExtras;
        const inside = s[1..close];
        var extras: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, inside, ',');
        while (it.next()) |e| {
            const trimmed = std.mem.trim(u8, e, " \t");
            if (trimmed.len == 0) continue;
            try extras.append(arena, try normalizeName(arena, trimmed));
        }
        req.extras = try extras.toOwnedSlice(arena);
        s = std.mem.trimStart(u8, s[close + 1 ..], " \t");
    }

    // Split off the marker (everything after the first ';').
    var spec_part = s;
    var marker_part: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, s, ';')) |semi| {
        spec_part = std.mem.trim(u8, s[0..semi], " \t");
        marker_part = std.mem.trim(u8, s[semi + 1 ..], " \t");
    }

    // URL form (`@ url`) vs version specifier.
    if (spec_part.len > 0 and spec_part[0] == '@') {
        req.url = std.mem.trim(u8, spec_part[1..], " \t");
    } else if (spec_part.len > 0) {
        var arb: ?vset.Arbitrary = null;
        req.version_set = try vset.parse(arena, spec_part, &arb);
        req.arbitrary = arb;
    }

    if (marker_part) |mp| {
        if (mp.len > 0) req.marker = try marker.parse(arena, mp);
    }

    return req;
}

//============================ tests ============================

const testing = std.testing;
const version = @import("version.zig");

const TArena = struct {
    a: std.heap.ArenaAllocator,
    fn init() TArena {
        return .{ .a = std.heap.ArenaAllocator.init(testing.allocator) };
    }
    fn deinit(self: *TArena) void {
        self.a.deinit();
    }
    fn alloc(self: *TArena) Allocator {
        return self.a.allocator();
    }
};

test "normalize name collapses separators and lowercases" {
    var ta = TArena.init();
    defer ta.deinit();
    try testing.expectEqualStrings("zope-interface", try normalizeName(ta.alloc(), "Zope.Interface"));
    try testing.expectEqualStrings("a-b", try normalizeName(ta.alloc(), "A__b"));
    try testing.expectEqualStrings("flask", try normalizeName(ta.alloc(), "Flask"));
}

test "parse bare name" {
    var ta = TArena.init();
    defer ta.deinit();
    const r = try parse(ta.alloc(), "requests");
    try testing.expectEqualStrings("requests", r.name);
    try testing.expectEqual(@as(usize, 0), r.extras.len);
    try testing.expect(r.marker == null);
    try testing.expect(r.url == null);
}

test "parse name with specifier" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const r = try parse(arena, "requests >= 2.8.1, < 3.0");
    try testing.expectEqualStrings("requests", r.name);
    const v_ok = try version.parse(arena, "2.9");
    const v_lo = try version.parse(arena, "2.8.0");
    const v_hi = try version.parse(arena, "3.0");
    try testing.expect(r.version_set.contains(v_ok));
    try testing.expect(!r.version_set.contains(v_lo));
    try testing.expect(!r.version_set.contains(v_hi));
}

test "parse extras and marker" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const r = try parse(arena, "requests [security, tests] >= 2.8.1 ; python_version < \"3.7\"");
    try testing.expectEqualStrings("requests", r.name);
    try testing.expectEqual(@as(usize, 2), r.extras.len);
    try testing.expectEqualStrings("security", r.extras[0]);
    try testing.expectEqualStrings("tests", r.extras[1]);
    try testing.expect(r.marker != null);
    try testing.expectEqual(marker.Tri.yes, r.applies(arena, .{ .python_version = "3.6" }));
    try testing.expectEqual(marker.Tri.no, r.applies(arena, .{ .python_version = "3.12" }));
}

test "parse url form" {
    var ta = TArena.init();
    defer ta.deinit();
    const r = try parse(ta.alloc(), "mypkg @ https://example.com/mypkg-1.0-py3-none-any.whl ; sys_platform == 'linux'");
    try testing.expectEqualStrings("mypkg", r.name);
    try testing.expect(r.url != null);
    try testing.expectEqualStrings("https://example.com/mypkg-1.0-py3-none-any.whl", r.url.?);
    try testing.expect(r.marker != null);
}

test "applies is yes when no marker" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const r = try parse(arena, "flask");
    try testing.expectEqual(marker.Tri.yes, r.applies(arena, .{}));
}

test "parse rejects empty" {
    var ta = TArena.init();
    defer ta.deinit();
    try testing.expectError(error.EmptyName, parse(ta.alloc(), "   "));
}
