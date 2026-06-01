//! PubGrub terms and incompatibilities.
//!
//! A `Term` is a statement about a single package: a `VersionSet` plus a sign.
//!   positive: "the chosen version of P is in S"
//!   negative: "the chosen version of P is NOT in S"
//!
//! An `Incompatibility` is a conjunction of terms that must never all hold at
//! once — the unit of knowledge PubGrub propagates and learns. External
//! incompatibilities come from dependency facts; derived ones come from
//! conflict resolution.
//!
//! Packages are identified by an opaque `PackageId` (an index into a registry
//! of package keys held by the solver), so virtual packages (base / per-extra /
//! per-marker) introduced by the universal-forking layer are just additional
//! ids — the core never inspects the name.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vset = @import("version_set.zig");
const VersionSet = vset.VersionSet;
const version = @import("version.zig");
const Version = version.Version;

pub const PackageId = u32;

/// Relation of a term to a set of assignments, used by unit propagation.
pub const Relation = enum {
    /// The term is guaranteed true by what we already know.
    satisfied,
    /// The term is guaranteed false.
    contradicted,
    /// Neither — we don't know yet.
    inconclusive,
};

pub const Term = struct {
    package: PackageId,
    set: VersionSet,
    /// positive = "version ∈ set"; negative = "version ∉ set".
    positive: bool,

    pub fn positiveTerm(package: PackageId, vs: VersionSet) Term {
        return .{ .package = package, .set = vs, .positive = true };
    }

    pub fn negativeTerm(package: PackageId, vs: VersionSet) Term {
        return .{ .package = package, .set = vs, .positive = false };
    }

    /// The "allowed versions" this term asserts: the set for a positive term,
    /// the complement for a negative one.
    pub fn allowed(self: Term, arena: Allocator) !VersionSet {
        return if (self.positive) self.set else self.set.complement(arena);
    }

    pub fn negate(self: Term) Term {
        return .{ .package = self.package, .set = self.set, .positive = !self.positive };
    }

    /// Intersection of two terms over the SAME package, as a term.
    /// Combines according to sign (positive ∩ = set intersection;
    /// negative terms intersect their complements, etc.).
    pub fn intersect(self: Term, other: Term, arena: Allocator) !Term {
        std.debug.assert(self.package == other.package);
        const a = try self.allowed(arena);
        const b = try other.allowed(arena);
        const both = try a.intersect(b, arena);
        return positiveTerm(self.package, both);
    }

    /// Does `self` satisfy `other`? I.e. is every assignment consistent with
    /// `self` also consistent with `other` — `allowed(self) ⊆ allowed(other)`.
    pub fn satisfies(self: Term, other: Term, arena: Allocator) !bool {
        const a = try self.allowed(arena);
        const b = try other.allowed(arena);
        return a.subsetOf(b, arena);
    }

    /// Relationship of `other` to the accumulated term `self` (the package's
    /// current derived constraint). PubGrub's `relation` operation:
    ///   - satisfied if allowed(self) ⊆ allowed(other)
    ///   - contradicted if allowed(self) ∩ allowed(other) = ∅
    ///   - inconclusive otherwise
    pub fn relationTo(self: Term, other: Term, arena: Allocator) !Relation {
        const a = try self.allowed(arena);
        const b = try other.allowed(arena);
        if (try a.subsetOf(b, arena)) return .satisfied;
        const inter = try a.intersect(b, arena);
        if (inter.isEmpty()) return .contradicted;
        return .inconclusive;
    }

    pub fn isEmpty(self: Term, arena: Allocator) !bool {
        const a = try self.allowed(arena);
        return a.isEmpty();
    }
};

/// A conjunction of terms that cannot all be true. Terms are over distinct
/// packages (the solver normalizes by intersecting same-package terms).
pub const Incompatibility = struct {
    terms: []const Term,
    cause: Cause,

    pub const Cause = union(enum) {
        /// The root requirement that seeds the solve.
        root,
        /// "package P at version V depends on its dependency term".
        dependency,
        /// "no versions of P match the requested set".
        no_versions,
        /// Learned during conflict resolution from two parent incompatibilities.
        derived: struct { left: usize, right: usize },
    };

    /// Find the term for `package`, if present.
    pub fn termFor(self: Incompatibility, package: PackageId) ?Term {
        for (self.terms) |t| {
            if (t.package == package) return t;
        }
        return null;
    }
};

//============================ tests ============================

const testing = std.testing;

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

fn set(arena: Allocator, spec: []const u8) VersionSet {
    var arb: ?vset.Arbitrary = null;
    return vset.parse(arena, spec, &arb) catch unreachable;
}

test "positive term allowed is its set; negative is complement" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const s = set(arena, ">=1.0,<2.0");
    const pos = Term.positiveTerm(0, s);
    const neg = Term.negativeTerm(0, s);
    const v15 = version.parse(arena, "1.5") catch unreachable;
    const v25 = version.parse(arena, "2.5") catch unreachable;
    const pa = try pos.allowed(arena);
    const na = try neg.allowed(arena);
    try testing.expect(pa.contains(v15) and !pa.contains(v25));
    try testing.expect(!na.contains(v15) and na.contains(v25));
}

test "relation: satisfied / contradicted / inconclusive" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const wide = Term.positiveTerm(0, set(arena, ">=1.0,<3.0"));
    const narrow = Term.positiveTerm(0, set(arena, ">=1.5,<2.0"));
    const disjoint = Term.positiveTerm(0, set(arena, ">=5.0"));
    const overlap = Term.positiveTerm(0, set(arena, ">=2.5,<4.0"));

    // narrow ⊆ wide => narrow satisfies wide
    try testing.expectEqual(Relation.satisfied, try narrow.relationTo(wide, arena));
    // disjoint from wide
    try testing.expectEqual(Relation.contradicted, try disjoint.relationTo(wide, arena));
    // overlaps wide but not subset
    try testing.expectEqual(Relation.inconclusive, try overlap.relationTo(wide, arena));
}

test "intersect narrows the set" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const a = Term.positiveTerm(0, set(arena, ">=1.0,<3.0"));
    const b = Term.positiveTerm(0, set(arena, ">=2.0,<4.0"));
    const c = try a.intersect(b, arena);
    const allowed = try c.allowed(arena);
    const v25 = version.parse(arena, "2.5") catch unreachable;
    const v15 = version.parse(arena, "1.5") catch unreachable;
    try testing.expect(allowed.contains(v25));
    try testing.expect(!allowed.contains(v15));
}

test "incompatibility termFor" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const terms = [_]Term{
        Term.positiveTerm(1, set(arena, ">=1.0")),
        Term.negativeTerm(2, set(arena, ">=2.0")),
    };
    const ic: Incompatibility = .{ .terms = &terms, .cause = .dependency };
    try testing.expect(ic.termFor(1) != null);
    try testing.expect(ic.termFor(2).?.positive == false);
    try testing.expect(ic.termFor(3) == null);
}
