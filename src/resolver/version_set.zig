//! PEP 440 specifiers as set operations over the version ordering.
//!
//! A `VersionSet` is a union of disjoint, ascending, half-open intervals in
//! "cut space". A `Cut` is a position *between* versions — either just before
//! or just after a given version, or ±infinity. Inclusive/exclusive bounds and
//! adjacency all fall out of cut ordering, so we never need a synthetic
//! "successor" version:
//!
//!   lower bound  inclusive v  -> cut .before(v)   (the interval starts at v)
//!   lower bound  exclusive v  -> cut .after(v)
//!   upper bound  inclusive v  -> cut .after(v)     (the interval ends after v)
//!   upper bound  exclusive v  -> cut .before(v)
//!
//! An interval is `[lo, hi)` in cut space; it is empty iff `lo >= hi`. This is
//! closed under the union / intersection / complement that PubGrub needs.
//!
//! ALLOCATION MODEL: all operations take an allocator that is expected to be an
//! arena (one per resolution). Nothing is freed individually — synthetic
//! versions created while parsing specifiers (e.g. the upper bound of `==2.*`)
//! and the interval arrays all live until the arena is reset. This matches the
//! resolver's "arena per unit of work" strategy and keeps the set algebra free
//! of ownership bookkeeping.
//!
//! Pre-release admissibility is NOT encoded in the intervals: per PEP 440 it
//! depends on global context (was a pre-release requested, are all candidates
//! pre-releases), so the resolver applies it as a filter over candidate
//! versions. `===` arbitrary equality is likewise reported out-of-band.

const std = @import("std");
const Allocator = std.mem.Allocator;
const version = @import("version.zig");
const Version = version.Version;

/// A position between versions. Ordering: neg_inf < … < pos_inf, and for the
/// same version, `.before` precedes `.after`.
pub const Cut = union(enum) {
    neg_inf,
    pos_inf,
    before: Version,
    after: Version,

    pub fn order(a: Cut, b: Cut) std.math.Order {
        return switch (a) {
            .neg_inf => switch (b) {
                .neg_inf => .eq,
                else => .lt,
            },
            .pos_inf => switch (b) {
                .pos_inf => .eq,
                else => .gt,
            },
            .before => |va| switch (b) {
                .neg_inf => .gt,
                .pos_inf => .lt,
                .before => |vb| va.order(vb),
                .after => |vb| switch (va.order(vb)) {
                    .eq => .lt, // before(v) < after(v)
                    else => |o| o,
                },
            },
            .after => |va| switch (b) {
                .neg_inf => .gt,
                .pos_inf => .lt,
                .before => |vb| switch (va.order(vb)) {
                    .eq => .gt, // after(v) > before(v)
                    else => |o| o,
                },
                .after => |vb| va.order(vb),
            },
        };
    }
};

/// Half-open interval [lo, hi) in cut space.
pub const Interval = struct {
    lo: Cut,
    hi: Cut,

    fn isEmpty(iv: Interval) bool {
        return iv.lo.order(iv.hi) != .lt;
    }
};

pub const VersionSet = struct {
    /// Disjoint, ascending intervals. Empty slice = the empty set.
    intervals: []const Interval,

    pub const empty: VersionSet = .{ .intervals = &.{} };

    pub fn any(arena: Allocator) !VersionSet {
        const ivs = try arena.alloc(Interval, 1);
        ivs[0] = .{ .lo = .neg_inf, .hi = .pos_inf };
        return .{ .intervals = ivs };
    }

    pub fn isEmpty(self: VersionSet) bool {
        return self.intervals.len == 0;
    }

    /// A set containing exactly one version (the point set `[v, v]`).
    pub fn singleton(arena: Allocator, v: Version) !VersionSet {
        return fromInterval(arena, .{ .lo = .{ .before = v }, .hi = .{ .after = v } });
    }

    /// Structural equality of two normalized sets (same disjoint ascending
    /// intervals). Relies on the module invariant that all sets are normalized.
    pub fn eql(self: VersionSet, other: VersionSet) bool {
        if (self.intervals.len != other.intervals.len) return false;
        for (self.intervals, other.intervals) |a, b| {
            if (a.lo.order(b.lo) != .eq or a.hi.order(b.hi) != .eq) return false;
        }
        return true;
    }

    /// True if every version in `self` is also in `other` (self ⊆ other).
    /// Computed as `self \ other == ∅`.
    pub fn subsetOf(self: VersionSet, other: VersionSet, arena: Allocator) !bool {
        const diff = try self.difference(other, arena);
        return diff.isEmpty();
    }

    /// Membership: `v` is in the set iff some interval brackets it. Using cuts,
    /// `v` is in `[lo, hi)` iff `lo <= before(v)` and `after(v) <= hi`.
    pub fn contains(self: VersionSet, v: Version) bool {
        const bv: Cut = .{ .before = v };
        const av: Cut = .{ .after = v };
        for (self.intervals) |iv| {
            if (iv.lo.order(bv) != .gt and av.order(iv.hi) != .gt) return true;
        }
        return false;
    }

    fn fromInterval(arena: Allocator, iv: Interval) !VersionSet {
        if (iv.isEmpty()) return VersionSet.empty;
        const ivs = try arena.alloc(Interval, 1);
        ivs[0] = iv;
        return .{ .intervals = ivs };
    }

    /// (-inf,+inf) minus this set. Input is disjoint & ascending (invariant).
    pub fn complement(self: VersionSet, arena: Allocator) !VersionSet {
        var out: std.ArrayList(Interval) = .empty;
        var cursor: Cut = .neg_inf;
        for (self.intervals) |iv| {
            if (cursor.order(iv.lo) == .lt) {
                try out.append(arena, .{ .lo = cursor, .hi = iv.lo });
            }
            cursor = iv.hi;
        }
        if (cursor.order(.pos_inf) == .lt) {
            try out.append(arena, .{ .lo = cursor, .hi = .pos_inf });
        }
        return .{ .intervals = try out.toOwnedSlice(arena) };
    }

    /// Intersection via ordered merge of two disjoint ascending lists.
    pub fn intersect(self: VersionSet, other: VersionSet, arena: Allocator) !VersionSet {
        var out: std.ArrayList(Interval) = .empty;
        var i: usize = 0;
        var j: usize = 0;
        while (i < self.intervals.len and j < other.intervals.len) {
            const a = self.intervals[i];
            const b = other.intervals[j];
            const lo: Cut = if (a.lo.order(b.lo) == .gt) a.lo else b.lo;
            const hi: Cut = if (a.hi.order(b.hi) == .lt) a.hi else b.hi;
            const iv: Interval = .{ .lo = lo, .hi = hi };
            if (!iv.isEmpty()) try out.append(arena, iv);
            if (a.hi.order(b.hi) == .lt) i += 1 else j += 1;
        }
        return .{ .intervals = try out.toOwnedSlice(arena) };
    }

    /// Union, normalized to disjoint ascending intervals (overlaps/adjacencies
    /// that share a cut are merged).
    pub fn unite(self: VersionSet, other: VersionSet, arena: Allocator) !VersionSet {
        var merged: std.ArrayList(Interval) = .empty;
        try merged.appendSlice(arena, self.intervals);
        try merged.appendSlice(arena, other.intervals);
        std.mem.sort(Interval, merged.items, {}, struct {
            fn lessThan(_: void, a: Interval, b: Interval) bool {
                return a.lo.order(b.lo) == .lt;
            }
        }.lessThan);

        var out: std.ArrayList(Interval) = .empty;
        for (merged.items) |iv| {
            if (iv.isEmpty()) continue;
            if (out.items.len == 0) {
                try out.append(arena, iv);
                continue;
            }
            const last = &out.items[out.items.len - 1];
            if (iv.lo.order(last.hi) != .gt) { // overlaps or touches
                if (last.hi.order(iv.hi) == .lt) last.hi = iv.hi;
            } else {
                try out.append(arena, iv);
            }
        }
        return .{ .intervals = try out.toOwnedSlice(arena) };
    }

    pub fn difference(self: VersionSet, other: VersionSet, arena: Allocator) !VersionSet {
        const comp = try other.complement(arena);
        return self.intersect(comp, arena);
    }
};

//============================ specifier parsing ============================

pub const SpecError = error{
    EmptySpecifier,
    UnknownOperator,
    InvalidWildcard,
    OutOfMemory,
} || version.ParseError;

/// A `===` arbitrary-equality literal, reported out-of-band.
pub const Arbitrary = struct { literal: []const u8 };

/// Increment the last release component, returning a new Version (release
/// allocated in `arena`). Used to build the exclusive upper bound of wildcard
/// and `~=` ranges, e.g. `==2.*` -> upper exclusive `3`.
fn bumpLast(arena: Allocator, v: Version) !Version {
    const rel = try arena.dupe(u64, v.release);
    rel[rel.len - 1] += 1;
    return .{ .epoch = v.epoch, .release = rel };
}

/// Strip pre/post/dev/local, keeping epoch+release — the smallest version
/// sharing this release prefix (for wildcard lower bounds and `~=`).
fn releaseOnly(v: Version) Version {
    return .{ .epoch = v.epoch, .release = v.release };
}

/// `==prefix.*` (or its complement) as an interval [prefix, prefix-with-last+1).
fn wildcardRange(arena: Allocator, prefix: Version) !VersionSet {
    const lo = releaseOnly(prefix);
    const hi = try bumpLast(arena, releaseOnly(prefix));
    return VersionSet.fromInterval(arena, .{ .lo = .{ .before = lo }, .hi = .{ .before = hi } });
}

/// Parse one specifier clause. `===` sets `arbitrary` and returns the full set.
pub fn parseClause(
    arena: Allocator,
    clause: []const u8,
    arbitrary: *?Arbitrary,
) SpecError!VersionSet {
    const c = std.mem.trim(u8, clause, " \t");
    if (c.len == 0) return error.EmptySpecifier;

    const ops = [_][]const u8{ "===", "~=", "==", "!=", "<=", ">=", "<", ">" };
    var op: []const u8 = "";
    for (ops) |candidate| {
        if (std.mem.startsWith(u8, c, candidate)) {
            op = candidate;
            break;
        }
    }
    if (op.len == 0) return error.UnknownOperator;
    const rhs = std.mem.trim(u8, c[op.len..], " \t");

    if (std.mem.eql(u8, op, "===")) {
        arbitrary.* = .{ .literal = rhs };
        return VersionSet.any(arena);
    }

    const has_wildcard = std.mem.endsWith(u8, rhs, ".*");
    const ver_str = if (has_wildcard) rhs[0 .. rhs.len - 2] else rhs;

    if (has_wildcard) {
        if (!std.mem.eql(u8, op, "==") and !std.mem.eql(u8, op, "!=")) {
            return error.InvalidWildcard;
        }
        const prefix = try version.parse(arena, ver_str);
        const range = try wildcardRange(arena, prefix);
        return if (std.mem.eql(u8, op, "==")) range else range.complement(arena);
    }

    const v = try version.parse(arena, ver_str);
    if (std.mem.eql(u8, op, "==")) {
        return VersionSet.fromInterval(arena, .{ .lo = .{ .before = v }, .hi = .{ .after = v } });
    } else if (std.mem.eql(u8, op, "!=")) {
        const pt: VersionSet = .{ .intervals = blk: {
            const ivs = try arena.alloc(Interval, 1);
            ivs[0] = .{ .lo = .{ .before = v }, .hi = .{ .after = v } };
            break :blk ivs;
        } };
        return pt.complement(arena);
    } else if (std.mem.eql(u8, op, ">=")) {
        return VersionSet.fromInterval(arena, .{ .lo = .{ .before = v }, .hi = .pos_inf });
    } else if (std.mem.eql(u8, op, ">")) {
        return VersionSet.fromInterval(arena, .{ .lo = .{ .after = v }, .hi = .pos_inf });
    } else if (std.mem.eql(u8, op, "<=")) {
        return VersionSet.fromInterval(arena, .{ .lo = .neg_inf, .hi = .{ .after = v } });
    } else if (std.mem.eql(u8, op, "<")) {
        return VersionSet.fromInterval(arena, .{ .lo = .neg_inf, .hi = .{ .before = v } });
    } else if (std.mem.eql(u8, op, "~=")) {
        // ~=X.Y == >=X.Y AND ==X.* ; requires >= 2 release components.
        if (v.release.len < 2) return error.InvalidWildcard;
        const lower = try VersionSet.fromInterval(arena, .{ .lo = .{ .before = v }, .hi = .pos_inf });
        var prefix = releaseOnly(v);
        prefix.release = v.release[0 .. v.release.len - 1];
        const upper = try wildcardRange(arena, prefix);
        return lower.intersect(upper, arena);
    }
    return error.UnknownOperator;
}

/// Parse a full comma-separated specifier set, intersecting the clauses.
pub fn parse(arena: Allocator, spec: []const u8, arbitrary: *?Arbitrary) SpecError!VersionSet {
    const trimmed = std.mem.trim(u8, spec, " \t");
    if (trimmed.len == 0) return VersionSet.any(arena);

    var acc = try VersionSet.any(arena);
    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |clause| {
        if (std.mem.trim(u8, clause, " \t").len == 0) continue;
        const cs = try parseClause(arena, clause, arbitrary);
        acc = try acc.intersect(cs, arena);
    }
    return acc;
}

//============================ tests ============================

const testing = std.testing;

const TestArena = struct {
    a: std.heap.ArenaAllocator,
    fn init() TestArena {
        return .{ .a = std.heap.ArenaAllocator.init(testing.allocator) };
    }
    fn deinit(self: *TestArena) void {
        self.a.deinit();
    }
    fn alloc(self: *TestArena) Allocator {
        return self.a.allocator();
    }
};

fn mkSet(arena: Allocator, spec: []const u8) VersionSet {
    var arb: ?Arbitrary = null;
    return parse(arena, spec, &arb) catch unreachable;
}

fn mkVer(arena: Allocator, s: []const u8) Version {
    return version.parse(arena, s) catch unreachable;
}

test "any contains everything; empty contains nothing" {
    var ta = TestArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const a = try VersionSet.any(arena);
    try testing.expect(a.contains(mkVer(arena, "1.2.3")));
    try testing.expect(!VersionSet.empty.contains(mkVer(arena, "1.2.3")));
}

test ">= and < bounds" {
    var ta = TestArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const s = mkSet(arena, ">=2.0,<3.0");
    try testing.expect(!s.contains(mkVer(arena, "1.9")));
    try testing.expect(s.contains(mkVer(arena, "2.0")));
    try testing.expect(s.contains(mkVer(arena, "2.9.9")));
    try testing.expect(!s.contains(mkVer(arena, "3.0")));
}

test "exclusive > excludes the bound itself" {
    var ta = TestArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const s = mkSet(arena, ">2.0");
    try testing.expect(!s.contains(mkVer(arena, "2.0")));
    try testing.expect(s.contains(mkVer(arena, "2.0.1")));
}

test "== is a point set" {
    var ta = TestArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const s = mkSet(arena, "==2.2");
    try testing.expect(s.contains(mkVer(arena, "2.2")));
    try testing.expect(s.contains(mkVer(arena, "2.2.0"))); // zero-pad equal
    try testing.expect(!s.contains(mkVer(arena, "2.2.1")));
    try testing.expect(!s.contains(mkVer(arena, "2.1")));
}

test "!= excludes exactly one version" {
    var ta = TestArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const s = mkSet(arena, "!=1.5");
    try testing.expect(!s.contains(mkVer(arena, "1.5")));
    try testing.expect(s.contains(mkVer(arena, "1.4")));
    try testing.expect(s.contains(mkVer(arena, "1.6")));
}

test "== wildcard prefix match" {
    var ta = TestArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const s = mkSet(arena, "==2.2.*");
    try testing.expect(s.contains(mkVer(arena, "2.2")));
    try testing.expect(s.contains(mkVer(arena, "2.2.0")));
    try testing.expect(s.contains(mkVer(arena, "2.2.99")));
    try testing.expect(!s.contains(mkVer(arena, "2.3")));
    try testing.expect(!s.contains(mkVer(arena, "2.1.9")));
}

test "~= compatible release" {
    var ta = TestArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    // ~=2.2 == >=2.2,==2.*  => [2.2, 3.0)
    const s = mkSet(arena, "~=2.2");
    try testing.expect(!s.contains(mkVer(arena, "2.1")));
    try testing.expect(s.contains(mkVer(arena, "2.2")));
    try testing.expect(s.contains(mkVer(arena, "2.9")));
    try testing.expect(!s.contains(mkVer(arena, "3.0")));

    // ~=1.4.5 == >=1.4.5,==1.4.* => [1.4.5, 1.5)
    const t = mkSet(arena, "~=1.4.5");
    try testing.expect(!t.contains(mkVer(arena, "1.4.4")));
    try testing.expect(t.contains(mkVer(arena, "1.4.5")));
    try testing.expect(t.contains(mkVer(arena, "1.4.99")));
    try testing.expect(!t.contains(mkVer(arena, "1.5")));
}

test "intersection and union and complement" {
    var ta = TestArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const a = mkSet(arena, ">=1.0,<2.0");
    const b = mkSet(arena, ">=1.5,<3.0");
    const inter = try a.intersect(b, arena);
    try testing.expect(inter.contains(mkVer(arena, "1.7")));
    try testing.expect(!inter.contains(mkVer(arena, "1.2")));
    try testing.expect(!inter.contains(mkVer(arena, "2.5")));

    const uni = try a.unite(b, arena);
    try testing.expect(uni.contains(mkVer(arena, "1.2")));
    try testing.expect(uni.contains(mkVer(arena, "2.5")));
    try testing.expect(!uni.contains(mkVer(arena, "3.0")));

    const comp = try a.complement(arena);
    try testing.expect(!comp.contains(mkVer(arena, "1.5")));
    try testing.expect(comp.contains(mkVer(arena, "0.9")));
    try testing.expect(comp.contains(mkVer(arena, "2.0")));
}

test "~= requires two components" {
    var ta = TestArena.init();
    defer ta.deinit();
    var arb: ?Arbitrary = null;
    try testing.expectError(error.InvalidWildcard, parse(ta.alloc(), "~=1", &arb));
}

test "=== reported out of band" {
    var ta = TestArena.init();
    defer ta.deinit();
    var arb: ?Arbitrary = null;
    const s = try parse(ta.alloc(), "===1.0+ubuntu1", &arb);
    try testing.expect(!s.isEmpty());
    try testing.expect(arb != null);
    try testing.expectEqualStrings("1.0+ubuntu1", arb.?.literal);
}
