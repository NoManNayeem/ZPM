//! PubGrub version solver (port of dart-pub's algorithm, cross-checked against
//! pubgrub-rs).
//!
//! The solver maintains a `PartialSolution`: an ordered list of assignments,
//! each either a DECISION (a concrete version chosen for a package) or a
//! DERIVATION (a term deduced from an incompatibility). Each assignment has a
//! decision level so conflict resolution can backtrack precisely.
//!
//! Main loop:
//!   1. unit propagation: for every incompatibility, if all-but-one of its
//!      terms are satisfied by the partial solution, derive the negation of the
//!      remaining term. If ALL terms are satisfied, that's a conflict -> run
//!      conflict resolution, which learns a new incompatibility and backtracks.
//!   2. decision making: pick a package with a positive undecided derivation,
//!      choose a concrete version, add it as a decision. If no version matches,
//!      add a "no versions" incompatibility (which will trigger a conflict).
//!   3. terminate when there are no more undecided positive derivations.
//!
//! The solver is SYNCHRONOUS and generic over a `DependencyProvider` supplied
//! by the caller (in-memory for tests, registry-backed in production). All
//! allocation uses the provided arena; nothing is freed individually.

const std = @import("std");
const Allocator = std.mem.Allocator;
const term = @import("term.zig");
const Term = term.Term;
const Incompatibility = term.Incompatibility;
const PackageId = term.PackageId;
const Relation = term.Relation;
const vset = @import("version_set.zig");
const VersionSet = vset.VersionSet;
const version = @import("version.zig");
const Version = version.Version;

pub const root_package: PackageId = 0;

/// Decision level of the root. Real package decisions sit above it. The
/// previous-satisfier level during conflict resolution is floored here so
/// backtracking never discards the root assignment and conflicts can trace all
/// the way back to root (which signals NoSolution).
pub const root_decision_level: usize = 1;

/// What the caller must provide. `get_dependencies` returns, for a concrete
/// (package, version), the list of dependency terms (positive terms over other
/// packages). `available_versions` returns versions newest-first that match the
/// constraint; the solver picks the first one that's still allowed.
pub const Dependency = struct {
    package: PackageId,
    set: VersionSet,
};

pub const DependencyProvider = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Versions of `package` allowed by `set`, ordered best-first (the
        /// solver tries index 0 first). May be empty.
        choose_versions: *const fn (ctx: *anyopaque, arena: Allocator, package: PackageId, set: VersionSet) anyerror![]const Version,
        /// Dependencies of `package` at exactly `v`.
        get_dependencies: *const fn (ctx: *anyopaque, arena: Allocator, package: PackageId, v: Version) anyerror![]const Dependency,
    };

    fn chooseVersions(self: DependencyProvider, arena: Allocator, package: PackageId, set: VersionSet) ![]const Version {
        return self.vtable.choose_versions(self.ctx, arena, package, set);
    }
    fn getDependencies(self: DependencyProvider, arena: Allocator, package: PackageId, v: Version) ![]const Dependency {
        return self.vtable.get_dependencies(self.ctx, arena, package, v);
    }
};

pub const Assignment = struct {
    term: Term,
    decision_level: usize,
    /// Index of the deciding incompatibility for a derivation; null for a
    /// decision. Used to walk the cause graph during conflict resolution.
    cause: ?usize,
    is_decision: bool,
};

pub const PartialSolution = struct {
    assignments: std.ArrayList(Assignment),
    arena: Allocator,

    pub fn init(arena: Allocator) PartialSolution {
        return .{ .assignments = .empty, .arena = arena };
    }

    fn currentLevel(self: PartialSolution) usize {
        if (self.assignments.items.len == 0) return 0;
        return self.assignments.items[self.assignments.items.len - 1].decision_level;
    }

    fn addDerivation(self: *PartialSolution, t: Term, cause: usize) !void {
        try self.assignments.append(self.arena, .{
            .term = t,
            .decision_level = self.currentLevel(),
            .cause = cause,
            .is_decision = false,
        });
    }

    fn addDecision(self: *PartialSolution, t: Term) !void {
        try self.assignments.append(self.arena, .{
            .term = t,
            .decision_level = self.currentLevel() + 1,
            .cause = null,
            .is_decision = true,
        });
    }

    /// The accumulated term for `package`: the intersection of every term
    /// assigned to it. Null if the package has no assignments yet.
    fn accumulated(self: PartialSolution, package: PackageId) !?Term {
        var acc: ?Term = null;
        for (self.assignments.items) |a| {
            if (a.term.package != package) continue;
            if (acc) |prev| {
                acc = try prev.intersect(a.term, self.arena);
            } else {
                acc = a.term;
            }
        }
        return acc;
    }

    /// Has `package` been given a concrete decision?
    fn hasDecision(self: PartialSolution, package: PackageId) bool {
        for (self.assignments.items) |a| {
            if (a.is_decision and a.term.package == package) return true;
        }
        return false;
    }

    /// Relation of an incompatibility to the current partial solution:
    /// satisfied (all terms satisfied), contradicted (some term contradicted),
    /// or inconclusive, plus the single inconclusive term when "almost
    /// satisfied" (exactly one inconclusive, rest satisfied).
    const IncompatRelation = struct {
        kind: enum { satisfied, contradicted, almost_satisfied, inconclusive },
        unit_term: ?Term = null,
    };

    fn relationOf(self: PartialSolution, ic: Incompatibility) !IncompatRelation {
        var inconclusive_count: usize = 0;
        var unit_term: ?Term = null;
        for (ic.terms) |t| {
            const acc = try self.accumulated(t.package);
            const rel: Relation = if (acc) |a|
                try a.relationTo(t, self.arena)
            else
                .inconclusive;
            switch (rel) {
                .contradicted => return .{ .kind = .contradicted },
                .inconclusive => {
                    inconclusive_count += 1;
                    unit_term = t;
                },
                .satisfied => {},
            }
        }
        if (inconclusive_count == 0) return .{ .kind = .satisfied };
        if (inconclusive_count == 1) return .{ .kind = .almost_satisfied, .unit_term = unit_term };
        return .{ .kind = .inconclusive };
    }

    /// Drop every assignment whose decision level is strictly greater than
    /// `level` (used by backtracking).
    fn backtrack(self: *PartialSolution, level: usize) void {
        var i = self.assignments.items.len;
        while (i > 0) : (i -= 1) {
            if (self.assignments.items[i - 1].decision_level <= level) break;
        }
        self.assignments.shrinkRetainingCapacity(i);
    }
};

pub const SolveError = error{
    NoSolution,
    OutOfMemory,
} || anyerror;

pub const Solution = struct {
    /// Chosen version per package id (only packages that ended up selected).
    decisions: []const Decision,

    pub const Decision = struct { package: PackageId, version: Version };

    pub fn versionOf(self: Solution, package: PackageId) ?Version {
        for (self.decisions) |d| {
            if (d.package == package) return d.version;
        }
        return null;
    }
};

pub const Solver = struct {
    arena: Allocator,
    provider: DependencyProvider,
    /// All incompatibilities (external + learned). Learned ones reference
    /// parents by index, so this list is append-only.
    incompatibilities: std.ArrayList(Incompatibility),
    solution: PartialSolution,
    /// Packages we still need to process for dependencies (positive, undecided).
    /// Tracked as a simple changed-set; the loop scans for work.

    pub fn init(arena: Allocator, provider: DependencyProvider) Solver {
        return .{
            .arena = arena,
            .provider = provider,
            .incompatibilities = .empty,
            .solution = PartialSolution.init(arena),
        };
    }

    fn addIncompatibility(self: *Solver, ic: Incompatibility) !usize {
        const idx = self.incompatibilities.items.len;
        try self.incompatibilities.append(self.arena, ic);
        return idx;
    }

    /// Seed the solve with the root requirement: root depends on `pkg` ∈ `set`.
    /// Modeled as the incompatibility {root ∈ any, not (pkg ∈ set)} plus a
    /// decision for root.
    pub fn solve(self: *Solver, root_deps: []const Dependency) SolveError!Solution {
        // Decide the root package at a sentinel version so its derivations sit
        // at level 1+.
        const root_set = try VersionSet.any(self.arena);
        try self.solution.addDecision(Term.positiveTerm(root_package, root_set));

        // Root dependencies become incompatibilities: {root, not dep}.
        for (root_deps) |dep| {
            const terms = try self.arena.alloc(Term, 2);
            terms[0] = Term.positiveTerm(root_package, try VersionSet.any(self.arena));
            terms[1] = Term.negativeTerm(dep.package, dep.set);
            _ = try self.addIncompatibility(.{ .terms = terms, .cause = .root });
        }

        var next_package: ?PackageId = null;
        while (true) {
            try self.unitPropagation();

            // Decision making: find a package with a positive accumulated term
            // and no decision yet.
            next_package = try self.chooseNextPackage();
            const pkg = next_package orelse break; // done — everything decided

            try self.decide(pkg);
        }

        return self.extractSolution();
    }

    /// Unit propagation until no incompatibility is "almost satisfied".
    fn unitPropagation(self: *Solver) SolveError!void {
        // Repeatedly scan; a derivation may unlock further propagation.
        var changed = true;
        while (changed) {
            changed = false;
            var i: usize = 0;
            while (i < self.incompatibilities.items.len) : (i += 1) {
                const ic = self.incompatibilities.items[i];
                const rel = try self.solution.relationOf(ic);
                switch (rel.kind) {
                    .satisfied => {
                        // Conflict: resolve it (learns + backtracks) or fail.
                        const learned = try self.resolveConflict(i);
                        // After backtracking, restart scanning from scratch.
                        _ = learned;
                        changed = true;
                        i = 0;
                    },
                    .almost_satisfied => {
                        const unit = rel.unit_term.?;
                        // Derive the negation of the single inconclusive term.
                        try self.solution.addDerivation(unit.negate(), i);
                        changed = true;
                    },
                    .contradicted, .inconclusive => {},
                }
            }
        }
    }

    /// Conflict-driven clause learning + backtracking. Given the index of a
    /// satisfied incompatibility, walk back through the partial solution to
    /// learn a new incompatibility and backtrack to the level where it becomes
    /// unit. Returns the learned incompatibility index. Throws NoSolution if
    /// the conflict reduces to the root.
    fn resolveConflict(self: *Solver, conflict_idx: usize) SolveError!usize {
        var current = self.incompatibilities.items[conflict_idx];

        while (true) {
            // If the incompatibility is empty or contains only the root term,
            // there is no solution.
            if (try self.isRootCause(current)) return error.NoSolution;

            // Find the satisfier: the earliest assignment after which `current`
            // becomes fully satisfied. Identify the term it satisfies and the
            // decision level of the previous satisfier.
            const sat = try self.findSatisfier(current);
            const satisfier = self.solution.assignments.items[sat.index];

            const prev_level = sat.previous_satisfier_level;

            // If the satisfier is a decision, or the previous satisfier is at a
            // lower level, backtrack to prev_level and add `current` — it is now
            // unit and will propagate.
            if (satisfier.is_decision or prev_level < satisfier.decision_level) {
                self.solution.backtrack(prev_level);
                return self.addIncompatibility(current);
            }

            // Otherwise, resolve `current` with the satisfier's cause
            // incompatibility (the one that derived it) using the resolution
            // rule, producing a new `current`, and repeat.
            const cause_idx = satisfier.cause.?;
            const cause_ic = self.incompatibilities.items[cause_idx];
            current = try self.resolutionRule(current, cause_ic, satisfier.term.package);
        }
    }

    /// True if `ic` is unsatisfiable only via the root — i.e. it has no terms,
    /// or its only term is a positive root term.
    fn isRootCause(self: *Solver, ic: Incompatibility) !bool {
        _ = self;
        if (ic.terms.len == 0) return true;
        if (ic.terms.len == 1 and ic.terms[0].package == root_package and ic.terms[0].positive)
            return true;
        return false;
    }

    const Satisfier = struct {
        index: usize,
        previous_satisfier_level: usize,
    };

    /// Locate the assignment that completes satisfaction of `ic`, and the
    /// highest decision level among the OTHER terms' satisfiers (the level to
    /// backtrack to).
    fn findSatisfier(self: *Solver, ic: Incompatibility) !Satisfier {
        // The satisfier of the incompatibility is the term whose satisfying
        // prefix ends LAST. previous_satisfier_level is the highest decision
        // level among the OTHER terms' satisfiers, floored at the root level so
        // backtracking never discards root (and conflicts can trace to root).
        var most_recent_idx: ?usize = null;
        var prev_level: usize = root_decision_level;

        for (ic.terms) |t| {
            const idx = try self.satisfyingPrefixEnd(t);
            if (most_recent_idx == null) {
                most_recent_idx = idx;
            } else if (most_recent_idx.? < idx) {
                // The previous most-recent satisfier is now a "previous" one.
                const lvl = self.solution.assignments.items[most_recent_idx.?].decision_level;
                if (lvl > prev_level) prev_level = lvl;
                most_recent_idx = idx;
            } else {
                const lvl = self.solution.assignments.items[idx].decision_level;
                if (lvl > prev_level) prev_level = lvl;
            }
        }
        return .{ .index = most_recent_idx.?, .previous_satisfier_level = prev_level };
    }

    /// Index of the assignment at which term `t` becomes satisfied by the
    /// accumulated assignments up to and including it.
    fn satisfyingPrefixEnd(self: *Solver, t: Term) !usize {
        var acc: ?Term = null;
        for (self.solution.assignments.items, 0..) |a, i| {
            if (a.term.package != t.package) continue;
            acc = if (acc) |prev| try prev.intersect(a.term, self.arena) else a.term;
            const rel = try acc.?.relationTo(t, self.arena);
            if (rel == .satisfied) return i;
        }
        // Should not happen for a satisfied incompatibility; default to last.
        return self.solution.assignments.items.len - 1;
    }

    /// Resolution rule: given two incompatibilities sharing `package` with
    /// opposite-ish terms, produce their resolvent — the union of their other
    /// terms plus the intersection (over the shared package) of the differing
    /// terms. Simplified: drop the shared package's term and union the rest,
    /// re-intersecting per package.
    fn resolutionRule(self: *Solver, a: Incompatibility, b: Incompatibility, package: PackageId) !Incompatibility {
        var terms: std.ArrayList(Term) = .empty;
        for (a.terms) |t| {
            if (t.package == package) continue;
            try mergeTerm(&terms, t, self.arena);
        }
        for (b.terms) |t| {
            if (t.package == package) continue;
            try mergeTerm(&terms, t, self.arena);
        }
        return .{
            .terms = try terms.toOwnedSlice(self.arena),
            .cause = .{ .derived = .{ .left = 0, .right = 0 } },
        };
    }

    /// Append `t`, intersecting into any existing term for the same package.
    fn mergeTerm(terms: *std.ArrayList(Term), t: Term, arena: Allocator) !void {
        for (terms.items) |*existing| {
            if (existing.package == t.package) {
                existing.* = try existing.intersect(t, arena);
                return;
            }
        }
        try terms.append(arena, t);
    }

    /// Pick the next package to decide: a package that has a positive
    /// accumulated term (so it's required) but no decision yet. Heuristic: the
    /// package with the FEWEST matching versions (surfaces conflicts early).
    fn chooseNextPackage(self: *Solver) !?PackageId {
        var seen: std.ArrayList(PackageId) = .empty;
        var best: ?PackageId = null;
        var best_count: usize = std.math.maxInt(usize);

        for (self.solution.assignments.items) |a| {
            const pkg = a.term.package;
            if (pkg == root_package) continue;
            if (std.mem.indexOfScalar(PackageId, seen.items, pkg) != null) continue;
            try seen.append(self.arena, pkg);
            if (self.solution.hasDecision(pkg)) continue;

            const acc = (try self.solution.accumulated(pkg)) orelse continue;
            const allowed = try acc.allowed(self.arena);
            if (allowed.isEmpty()) continue;
            if (!acc.positive) continue; // only positively-required packages

            const versions = try self.provider.chooseVersions(self.arena, pkg, allowed);
            const count = versions.len;
            if (count < best_count) {
                best_count = count;
                best = pkg;
            }
        }
        return best;
    }

    /// Make a decision for `package`: choose the best allowed version, add its
    /// dependencies as incompatibilities, and record the decision. If no
    /// version is available, add a "no versions" incompatibility.
    fn decide(self: *Solver, package: PackageId) SolveError!void {
        const acc = (try self.solution.accumulated(package)).?;
        const allowed = try acc.allowed(self.arena);
        const versions = try self.provider.chooseVersions(self.arena, package, allowed);

        if (versions.len == 0) {
            // No version satisfies the current constraint: {package ∈ allowed}.
            const terms = try self.arena.alloc(Term, 1);
            terms[0] = Term.positiveTerm(package, allowed);
            _ = try self.addIncompatibility(.{ .terms = terms, .cause = .no_versions });
            return;
        }

        const chosen = versions[0];

        // Add dependency incompatibilities for the chosen version BEFORE the
        // decision, so propagation sees them: {package ∈ {chosen}, not dep}.
        const deps = try self.provider.getDependencies(self.arena, package, chosen);
        for (deps) |dep| {
            const terms = try self.arena.alloc(Term, 2);
            terms[0] = Term.positiveTerm(package, try VersionSet.singleton(self.arena, chosen));
            terms[1] = Term.negativeTerm(dep.package, dep.set);
            _ = try self.addIncompatibility(.{ .terms = terms, .cause = .dependency });
        }

        try self.solution.addDecision(Term.positiveTerm(package, try VersionSet.singleton(self.arena, chosen)));
    }

    fn extractSolution(self: *Solver) !Solution {
        var decisions: std.ArrayList(Solution.Decision) = .empty;
        for (self.solution.assignments.items) |a| {
            if (!a.is_decision) continue;
            if (a.term.package == root_package) continue;
            // The decision's set is a singleton; recover its version.
            if (singletonVersion(a.term.set)) |v| {
                try decisions.append(self.arena, .{ .package = a.term.package, .version = v });
            }
        }
        return .{ .decisions = try decisions.toOwnedSlice(self.arena) };
    }
};

/// If `s` is a point set [v,v], return v.
fn singletonVersion(s: VersionSet) ?Version {
    if (s.intervals.len != 1) return null;
    const iv = s.intervals[0];
    return switch (iv.lo) {
        .before => |v| v,
        else => null,
    };
}

//============================ in-memory provider + tests ============================

const testing = std.testing;

/// A simple in-memory registry for tests: a flat list of (package, version,
/// deps). Package ids are assigned by the test.
const MockRegistry = struct {
    arena: Allocator,
    entries: std.ArrayList(Entry),

    const Entry = struct {
        package: PackageId,
        version: Version,
        deps: []const Dependency,
    };

    fn init(arena: Allocator) MockRegistry {
        return .{ .arena = arena, .entries = .empty };
    }

    fn add(self: *MockRegistry, package: PackageId, ver: []const u8, deps: []const Dependency) !void {
        const v = try version.parse(self.arena, ver);
        try self.entries.append(self.arena, .{ .package = package, .version = v, .deps = deps });
    }

    fn provider(self: *MockRegistry) DependencyProvider {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: DependencyProvider.VTable = .{
        .choose_versions = chooseVersions,
        .get_dependencies = getDependencies,
    };

    fn chooseVersions(ctx: *anyopaque, arena: Allocator, package: PackageId, set: VersionSet) anyerror![]const Version {
        const self: *MockRegistry = @ptrCast(@alignCast(ctx));
        var matches: std.ArrayList(Version) = .empty;
        for (self.entries.items) |e| {
            if (e.package == package and set.contains(e.version)) {
                try matches.append(arena, e.version);
            }
        }
        // Sort newest-first.
        std.mem.sort(Version, matches.items, {}, struct {
            fn gt(_: void, a: Version, b: Version) bool {
                return a.order(b) == .gt;
            }
        }.gt);
        return matches.toOwnedSlice(arena);
    }

    fn getDependencies(ctx: *anyopaque, arena: Allocator, package: PackageId, v: Version) anyerror![]const Dependency {
        _ = arena;
        const self: *MockRegistry = @ptrCast(@alignCast(ctx));
        for (self.entries.items) |e| {
            if (e.package == package and e.version.order(v) == .eq) return e.deps;
        }
        return &.{};
    }
};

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

fn mkset(arena: Allocator, spec: []const u8) VersionSet {
    var arb: ?vset.Arbitrary = null;
    return vset.parse(arena, spec, &arb) catch unreachable;
}

// Package ids for tests.
const FOO: PackageId = 1;
const BAR: PackageId = 2;
const BAZ: PackageId = 3;

test "solve single package, no deps" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();

    var reg = MockRegistry.init(arena);
    try reg.add(FOO, "1.0.0", &.{});
    try reg.add(FOO, "2.0.0", &.{});

    var solver = Solver.init(arena, reg.provider());
    const root_deps = [_]Dependency{.{ .package = FOO, .set = try VersionSet.any(arena) }};
    const sol = try solver.solve(&root_deps);

    const v = sol.versionOf(FOO).?;
    // Latest version chosen.
    try testing.expectEqualSlices(u64, &.{ 2, 0, 0 }, v.release);
}

test "solve respects version constraint" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();

    var reg = MockRegistry.init(arena);
    try reg.add(FOO, "1.0.0", &.{});
    try reg.add(FOO, "2.0.0", &.{});

    var solver = Solver.init(arena, reg.provider());
    const root_deps = [_]Dependency{.{ .package = FOO, .set = mkset(arena, "<2.0.0") }};
    const sol = try solver.solve(&root_deps);
    const v = sol.versionOf(FOO).?;
    try testing.expectEqualSlices(u64, &.{ 1, 0, 0 }, v.release);
}

test "solve transitive dependency" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();

    var reg = MockRegistry.init(arena);
    // foo 1.0 depends on bar >=1.0
    const foo_deps = [_]Dependency{.{ .package = BAR, .set = mkset(arena, ">=1.0") }};
    try reg.add(FOO, "1.0.0", &foo_deps);
    try reg.add(BAR, "1.0.0", &.{});
    try reg.add(BAR, "1.5.0", &.{});

    var solver = Solver.init(arena, reg.provider());
    const root_deps = [_]Dependency{.{ .package = FOO, .set = try VersionSet.any(arena) }};
    const sol = try solver.solve(&root_deps);

    try testing.expect(sol.versionOf(FOO) != null);
    const bar = sol.versionOf(BAR).?;
    try testing.expectEqualSlices(u64, &.{ 1, 5, 0 }, bar.release);
}

test "solve fails when no version satisfies" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();

    var reg = MockRegistry.init(arena);
    try reg.add(FOO, "1.0.0", &.{});

    var solver = Solver.init(arena, reg.provider());
    const root_deps = [_]Dependency{.{ .package = FOO, .set = mkset(arena, ">=2.0.0") }};
    try testing.expectError(error.NoSolution, solver.solve(&root_deps));
}

test "solve backtracks on conflicting transitive constraints" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();

    var reg = MockRegistry.init(arena);
    // root depends on foo and bar.
    // foo 1.1 needs baz <2 ; foo 1.0 needs baz <2 too.
    // bar 1.1 needs baz >=2 ; bar 1.0 needs baz <2 (compatible).
    // Only baz 1.0 (<2) and baz 2.0 (>=2) exist.
    // Choosing foo 1.1 + bar 1.1 conflicts on baz; solver must backtrack bar to
    // 1.0 (which needs baz <2), selecting baz 1.0.
    const foo11 = [_]Dependency{.{ .package = BAZ, .set = mkset(arena, "<2.0") }};
    const foo10 = [_]Dependency{.{ .package = BAZ, .set = mkset(arena, "<2.0") }};
    try reg.add(FOO, "1.1.0", &foo11);
    try reg.add(FOO, "1.0.0", &foo10);

    const bar11 = [_]Dependency{.{ .package = BAZ, .set = mkset(arena, ">=2.0") }};
    const bar10 = [_]Dependency{.{ .package = BAZ, .set = mkset(arena, "<2.0") }};
    try reg.add(BAR, "1.1.0", &bar11);
    try reg.add(BAR, "1.0.0", &bar10);

    try reg.add(BAZ, "1.0.0", &.{});
    try reg.add(BAZ, "2.0.0", &.{});

    var solver = Solver.init(arena, reg.provider());
    const root_deps = [_]Dependency{
        .{ .package = FOO, .set = try VersionSet.any(arena) },
        .{ .package = BAR, .set = try VersionSet.any(arena) },
    };
    const sol = try solver.solve(&root_deps);

    const foo = sol.versionOf(FOO).?;
    const bar = sol.versionOf(BAR).?;
    const baz = sol.versionOf(BAZ).?;
    // foo stays at 1.1 (its dep is compatible), bar backtracks to 1.0, baz=1.0.
    try testing.expectEqualSlices(u64, &.{ 1, 1, 0 }, foo.release);
    try testing.expectEqualSlices(u64, &.{ 1, 0, 0 }, bar.release);
    try testing.expectEqualSlices(u64, &.{ 1, 0, 0 }, baz.release);
}

test "solve downgrades the FIRST package when only old versions are compatible" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();

    var reg = MockRegistry.init(arena);
    // foo 2.0 needs baz ==2 ; foo 1.0 needs baz ==1.
    // bar (only 1.0) needs baz ==1. Only baz 1.0 and 2.0 exist.
    // Picking foo 2.0 (newest) forces baz 2.0, which conflicts with bar's
    // baz==1. The solver must backtrack foo to 1.0 so baz==1 satisfies both.
    const foo2 = [_]Dependency{.{ .package = BAZ, .set = mkset(arena, "==2.0") }};
    const foo1 = [_]Dependency{.{ .package = BAZ, .set = mkset(arena, "==1.0") }};
    try reg.add(FOO, "2.0.0", &foo2);
    try reg.add(FOO, "1.0.0", &foo1);

    const bar1 = [_]Dependency{.{ .package = BAZ, .set = mkset(arena, "==1.0") }};
    try reg.add(BAR, "1.0.0", &bar1);

    try reg.add(BAZ, "1.0.0", &.{});
    try reg.add(BAZ, "2.0.0", &.{});

    var solver = Solver.init(arena, reg.provider());
    const root_deps = [_]Dependency{
        .{ .package = FOO, .set = try VersionSet.any(arena) },
        .{ .package = BAR, .set = try VersionSet.any(arena) },
    };
    const sol = try solver.solve(&root_deps);
    try testing.expectEqualSlices(u64, &.{ 1, 0, 0 }, sol.versionOf(FOO).?.release);
    try testing.expectEqualSlices(u64, &.{ 1, 0, 0 }, sol.versionOf(BAZ).?.release);
}

test "solve detects deep transitive no-solution without looping" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();

    var reg = MockRegistry.init(arena);
    // foo (only 1.0) needs bar ==1 ; bar 1.0 needs baz >=5 ; no baz >=5 exists.
    const foo1 = [_]Dependency{.{ .package = BAR, .set = mkset(arena, "==1.0") }};
    try reg.add(FOO, "1.0.0", &foo1);
    const bar1 = [_]Dependency{.{ .package = BAZ, .set = mkset(arena, ">=5.0") }};
    try reg.add(BAR, "1.0.0", &bar1);
    try reg.add(BAZ, "1.0.0", &.{});

    var solver = Solver.init(arena, reg.provider());
    const root_deps = [_]Dependency{.{ .package = FOO, .set = try VersionSet.any(arena) }};
    try testing.expectError(error.NoSolution, solver.solve(&root_deps));
}
