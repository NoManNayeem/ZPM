//! PEP 440 version identifiers and comparison.
//!
//! Grammar (normalized form):
//!   [N!]N(.N)*[{a|b|rc}N][.postN][.devN][+local]
//!
//! Ordering (lowest to highest) within one release:
//!   .devN  <  aN/bN/rcN (pre)  <  (final)  <  .postN
//! and a release with a local segment sorts after the same release without one.
//! Epochs sort first. Release tuples are compared element-wise with the shorter
//! tuple zero-padded.
//!
//! This module deliberately keeps `Version` allocation-light: the release tuple
//! and local segments are slices the caller owns (typically an arena). Parsing
//! borrows from the input string for local-segment identifiers.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ParseError = error{
    Empty,
    InvalidEpoch,
    InvalidRelease,
    InvalidPreRelease,
    InvalidPost,
    InvalidDev,
    InvalidLocal,
    TrailingGarbage,
    OutOfMemory,
};

/// Pre-release phase. The numeric order (dev < a < b < rc < final) is encoded
/// by `phaseRank` so comparison is a simple integer compare.
pub const PreKind = enum { alpha, beta, rc };

pub const PreRelease = struct {
    kind: PreKind,
    n: u64,
};

/// A single local-version segment is either numeric or a string. Numeric
/// segments sort after… no: per PEP 440, when comparing two local segments, a
/// numeric segment sorts *above* an alphanumeric one, and numbers compare
/// numerically while strings compare lexically (ASCII, case-insensitive after
/// normalization to lowercase).
pub const LocalSegment = union(enum) {
    number: u64,
    string: []const u8,
};

pub const Version = struct {
    epoch: u64 = 0,
    /// Release segment, e.g. {1, 4, 5}. At least one element after parse.
    release: []const u64,
    pre: ?PreRelease = null,
    post: ?u64 = null,
    dev: ?u64 = null,
    local: []const LocalSegment = &.{},

    pub fn deinit(self: *const Version, gpa: Allocator) void {
        gpa.free(self.release);
        for (self.local) |seg| switch (seg) {
            .string => |s| gpa.free(s),
            .number => {},
        };
        if (self.local.len != 0) gpa.free(self.local);
    }

    /// True if this version is a pre-release or dev release (matters for the
    /// PEP 440 rule that pre-releases are excluded by default).
    pub fn isPreRelease(self: Version) bool {
        return self.pre != null or self.dev != null;
    }

    /// Release element at index i, zero-padded past the end of the tuple.
    fn releaseAt(self: Version, i: usize) u64 {
        return if (i < self.release.len) self.release[i] else 0;
    }

    pub fn order(a: Version, b: Version) std.math.Order {
        if (a.epoch != b.epoch) return std.math.order(a.epoch, b.epoch);

        const n = @max(a.release.len, b.release.len);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const o = std.math.order(a.releaseAt(i), b.releaseAt(i));
            if (o != .eq) return o;
        }

        // Same release tuple: compare pre, then post, then dev as separate
        // sequential keys (the PEP 440 _cmpkey scheme), then local.
        {
            const o = a.preKey().order(b.preKey());
            if (o != .eq) return o;
        }
        {
            const o = a.postKey().order(b.postKey());
            if (o != .eq) return o;
        }
        {
            const o = a.devKey().order(b.devKey());
            if (o != .eq) return o;
        }
        return orderLocal(a.local, b.local);
    }

    // A three-state comparison key: -inf < any finite < +inf, finite by value.
    // PEP 440 uses sentinels so that, e.g., a release with no dev (Inf) sorts
    // after one that has a dev component.
    const Key = struct {
        state: enum { neg_inf, finite, pos_inf },
        val: u64 = 0,

        fn order(x: Key, y: Key) std.math.Order {
            const rank = struct {
                fn f(k: Key) u8 {
                    return switch (k.state) {
                        .neg_inf => 0,
                        .finite => 1,
                        .pos_inf => 2,
                    };
                }
            }.f;
            const rx = rank(x);
            const ry = rank(y);
            if (rx != ry) return std.math.order(rx, ry);
            if (x.state == .finite) return std.math.order(x.val, y.val);
            return .eq;
        }
    };

    // pre: -inf when this is a dev release with no pre and no post (sorts
    // before any pre-release); +inf when there is no pre at all (sorts after
    // pre-releases); otherwise the pre value (phase rank packed above number).
    fn preKey(self: Version) Key {
        if (self.pre) |p| {
            const rank: u64 = switch (p.kind) {
                .alpha => 0,
                .beta => 1,
                .rc => 2,
            };
            return .{ .state = .finite, .val = (rank << 32) | p.n };
        }
        if (self.post == null and self.dev != null) return .{ .state = .neg_inf };
        return .{ .state = .pos_inf };
    }

    // post: -inf when absent (a non-post release precedes its post releases).
    fn postKey(self: Version) Key {
        if (self.post) |pn| return .{ .state = .finite, .val = pn };
        return .{ .state = .neg_inf };
    }

    // dev: +inf when absent (a release with a dev component precedes the same
    // release without one).
    fn devKey(self: Version) Key {
        if (self.dev) |d| return .{ .state = .finite, .val = d };
        return .{ .state = .pos_inf };
    }
};

fn orderLocal(a: []const LocalSegment, b: []const LocalSegment) std.math.Order {
    // A version with a local segment sorts above the same without one.
    const n = @max(a.len, b.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i >= a.len) return .lt; // a ran out first => a < b
        if (i >= b.len) return .gt;
        const sa = a[i];
        const sb = b[i];
        // Numeric segment sorts above a string segment.
        switch (sa) {
            .number => |na| switch (sb) {
                .number => |nb| {
                    const o = std.math.order(na, nb);
                    if (o != .eq) return o;
                },
                .string => return .gt,
            },
            .string => |stra| switch (sb) {
                .number => return .lt,
                .string => |strb| {
                    const o = std.mem.order(u8, stra, strb);
                    if (o != .eq) return o;
                },
            },
        }
    }
    return .eq;
}

pub fn eql(a: Version, b: Version) bool {
    return a.order(b) == .eq;
}

const Parser = struct {
    s: []const u8,
    i: usize = 0,

    fn peek(p: *Parser) ?u8 {
        return if (p.i < p.s.len) p.s[p.i] else null;
    }

    fn eat(p: *Parser, c: u8) bool {
        if (p.peek() == c) {
            p.i += 1;
            return true;
        }
        return false;
    }

    fn readNumber(p: *Parser) ?u64 {
        const start = p.i;
        while (p.peek()) |c| {
            if (c < '0' or c > '9') break;
            p.i += 1;
        }
        if (p.i == start) return null;
        return std.fmt.parseInt(u64, p.s[start..p.i], 10) catch null;
    }

    /// Consume an optional separator run of '.', '-', or '_' (PEP 440 allows
    /// any of these between pre/post/dev components in non-normalized input).
    fn eatSep(p: *Parser) void {
        while (p.peek()) |c| {
            if (c == '.' or c == '-' or c == '_') p.i += 1 else break;
        }
    }

    fn matchKeyword(p: *Parser, kw: []const u8) bool {
        if (p.i + kw.len > p.s.len) return false;
        if (std.ascii.eqlIgnoreCase(p.s[p.i .. p.i + kw.len], kw)) {
            p.i += kw.len;
            return true;
        }
        return false;
    }
};

/// Parse a PEP 440 version. Leading 'v' and surrounding whitespace are
/// tolerated (PEP 440 normalization). Allocates the release tuple and any
/// local string segments with `gpa`.
pub fn parse(gpa: Allocator, input: []const u8) ParseError!Version {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len == 0) return error.Empty;

    var p: Parser = .{ .s = trimmed };
    if (p.peek()) |c| { // optional leading v/V
        if (c == 'v' or c == 'V') p.i += 1;
    }

    // [epoch!]
    var epoch: u64 = 0;
    {
        const save = p.i;
        if (p.readNumber()) |num| {
            if (p.eat('!')) {
                epoch = num;
            } else {
                p.i = save; // not an epoch, rewind
            }
        }
    }

    // release: N(.N)*
    var release: std.ArrayList(u64) = .empty;
    errdefer release.deinit(gpa);
    {
        const first = p.readNumber() orelse return error.InvalidRelease;
        try release.append(gpa, first);
        while (p.peek() == '.') {
            // Look ahead: only consume '.' if a digit follows (else it may be
            // a ".post"/".dev" separator).
            if (p.i + 1 < p.s.len and p.s[p.i + 1] >= '0' and p.s[p.i + 1] <= '9') {
                p.i += 1;
                const num = p.readNumber() orelse return error.InvalidRelease;
                try release.append(gpa, num);
            } else break;
        }
    }

    var ver: Version = .{ .epoch = epoch, .release = try release.toOwnedSlice(gpa) };
    errdefer gpa.free(ver.release);

    // pre-release: [{a|b|rc|alpha|beta|c|pre|preview}[N]]
    {
        const save = p.i;
        p.eatSep();
        var kind: ?PreKind = null;
        if (p.matchKeyword("alpha") or p.matchKeyword("a")) {
            kind = .alpha;
        } else if (p.matchKeyword("beta") or p.matchKeyword("b")) {
            kind = .beta;
        } else if (p.matchKeyword("preview") or p.matchKeyword("pre") or
            p.matchKeyword("rc") or p.matchKeyword("c"))
        {
            kind = .rc;
        }
        if (kind) |k| {
            p.eatSep();
            const n = p.readNumber() orelse 0;
            ver.pre = .{ .kind = k, .n = n };
        } else {
            p.i = save;
        }
    }

    // post: [.postN | -N | .rev | .r ...]
    {
        const save = p.i;
        p.eatSep();
        var matched = false;
        if (p.matchKeyword("post") or p.matchKeyword("rev") or p.matchKeyword("r")) {
            p.eatSep();
            ver.post = p.readNumber() orelse 0;
            matched = true;
        } else {
            // implicit post: a bare "-N" after release/pre
            p.i = save;
            if (p.peek() == '-') {
                const s2 = p.i;
                p.i += 1;
                if (p.readNumber()) |n| {
                    ver.post = n;
                    matched = true;
                } else {
                    p.i = s2;
                }
            }
        }
        if (!matched) p.i = save;
    }

    // dev: [.devN]
    {
        const save = p.i;
        p.eatSep();
        if (p.matchKeyword("dev")) {
            p.eatSep();
            ver.dev = p.readNumber() orelse 0;
        } else {
            p.i = save;
        }
    }

    // local: [+ (alnum)(.alnum)*]
    if (p.eat('+')) {
        var segs: std.ArrayList(LocalSegment) = .empty;
        errdefer {
            for (segs.items) |seg| switch (seg) {
                .string => |str| gpa.free(str),
                .number => {},
            };
            segs.deinit(gpa);
        }
        while (true) {
            const start = p.i;
            while (p.peek()) |c| {
                if (std.ascii.isAlphanumeric(c)) p.i += 1 else break;
            }
            if (p.i == start) return error.InvalidLocal;
            const part = p.s[start..p.i];
            // All-digit segment is numeric; otherwise a lowercased string.
            const all_digits = for (part) |c| {
                if (c < '0' or c > '9') break false;
            } else true;
            if (all_digits) {
                const num = std.fmt.parseInt(u64, part, 10) catch return error.InvalidLocal;
                try segs.append(gpa, .{ .number = num });
            } else {
                const lower = try std.ascii.allocLowerString(gpa, part);
                try segs.append(gpa, .{ .string = lower });
            }
            if (!(p.eat('.') or p.eat('-') or p.eat('_'))) break;
        }
        ver.local = try segs.toOwnedSlice(gpa);
    }

    if (p.i != p.s.len) return error.TrailingGarbage;
    return ver;
}

//============================ tests ============================

const testing = std.testing;

fn parseOk(s: []const u8) Version {
    return parse(testing.allocator, s) catch unreachable;
}

test "parse basic release" {
    const v = try parse(testing.allocator, "1.4.5");
    defer v.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 0), v.epoch);
    try testing.expectEqualSlices(u64, &.{ 1, 4, 5 }, v.release);
    try testing.expect(v.pre == null and v.post == null and v.dev == null);
}

test "parse epoch and pre/post/dev/local" {
    const v = try parse(testing.allocator, "2!1.0rc1.post2.dev3+abc.5");
    defer v.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 2), v.epoch);
    try testing.expectEqualSlices(u64, &.{ 1, 0 }, v.release);
    try testing.expectEqual(PreKind.rc, v.pre.?.kind);
    try testing.expectEqual(@as(u64, 1), v.pre.?.n);
    try testing.expectEqual(@as(u64, 2), v.post.?);
    try testing.expectEqual(@as(u64, 3), v.dev.?);
    try testing.expectEqual(@as(usize, 2), v.local.len);
    try testing.expectEqualStrings("abc", v.local[0].string);
    try testing.expectEqual(@as(u64, 5), v.local[1].number);
}

test "parse normalizes leading v and whitespace and case" {
    const v = try parse(testing.allocator, "  V1.0.0  ");
    defer v.deinit(testing.allocator);
    try testing.expectEqualSlices(u64, &.{ 1, 0, 0 }, v.release);
}

test "parse alternate spellings of pre-release" {
    inline for (.{ "1.0alpha1", "1.0a1", "1.0-a-1" }) |s| {
        const v = parseOk(s);
        defer v.deinit(testing.allocator);
        try testing.expectEqual(PreKind.alpha, v.pre.?.kind);
        try testing.expectEqual(@as(u64, 1), v.pre.?.n);
    }
    const beta = parseOk("1.0beta2");
    defer beta.deinit(testing.allocator);
    try testing.expectEqual(PreKind.beta, beta.pre.?.kind);
    const c = parseOk("1.0c3");
    defer c.deinit(testing.allocator);
    try testing.expectEqual(PreKind.rc, c.pre.?.kind);
}

test "parse implicit post release" {
    const v = parseOk("1.0-1");
    defer v.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1), v.post.?);
}

test "parse rejects garbage and empty" {
    try testing.expectError(error.Empty, parse(testing.allocator, "   "));
    try testing.expectError(error.InvalidRelease, parse(testing.allocator, "abc"));
    try testing.expectError(error.TrailingGarbage, parse(testing.allocator, "1.0 beta"));
}

// PEP 440's canonical ordering example. Each entry must be strictly less than
// the next.
test "ordering follows PEP 440 example chain" {
    const chain = [_][]const u8{
        "1.0.dev456",
        "1.0a1",
        "1.0a2.dev456",
        "1.0a12.dev456",
        "1.0a12",
        "1.0b1.dev456",
        "1.0b2",
        "1.0b2.post345.dev456",
        "1.0b2.post345",
        "1.0rc1.dev456",
        "1.0rc1",
        "1.0",
        "1.0+abc.5",
        "1.0+abc.7",
        "1.0+5",
        "1.0.post456.dev34",
        "1.0.post456",
        "1.1.dev1",
    };
    for (0..chain.len) |i| {
        const a = parseOk(chain[i]);
        defer a.deinit(testing.allocator);
        for (i + 1..chain.len) |j| {
            const b = parseOk(chain[j]);
            defer b.deinit(testing.allocator);
            testing.expectEqual(std.math.Order.lt, a.order(b)) catch |e| {
                std.debug.print("expected {s} < {s}\n", .{ chain[i], chain[j] });
                return e;
            };
            try testing.expectEqual(std.math.Order.gt, b.order(a));
        }
    }
}

test "zero padding equality: 1.1 == 1.1.0" {
    const a = parseOk("1.1");
    defer a.deinit(testing.allocator);
    const b = parseOk("1.1.0");
    defer b.deinit(testing.allocator);
    try testing.expectEqual(std.math.Order.eq, a.order(b));
    try testing.expect(eql(a, b));
}

test "epoch dominates" {
    const a = parseOk("1!1.0");
    defer a.deinit(testing.allocator);
    const b = parseOk("2.0");
    defer b.deinit(testing.allocator);
    try testing.expectEqual(std.math.Order.gt, a.order(b));
}

test "local numeric sorts above string segment" {
    const a = parseOk("1.0+1");
    defer a.deinit(testing.allocator);
    const b = parseOk("1.0+abc");
    defer b.deinit(testing.allocator);
    try testing.expectEqual(std.math.Order.gt, a.order(b));
}
