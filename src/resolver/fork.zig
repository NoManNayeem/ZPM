//! Universal (marker-aware) resolution via forking.
//!
//! A single-environment resolver picks one (python, platform) and bakes marker
//! booleans in. A UNIVERSAL resolver must produce a lock valid across many
//! environments. uv does this by "forking": where dependencies differ by an
//! environment marker, it splits resolution into branches, each constrained to
//! a region of environment space, and records `resolution-markers` so install
//! time can pick the right branch.
//!
//! This module implements forking over an explicit set of target environments
//! (the "fork space"). Each `ForkEnv` is a concrete marker assignment; the
//! resolver runs the PubGrub core once per fork (markers fully evaluate to
//! booleans within a fork, so the core stays single-environment), then MERGES
//! the per-fork results into a universal solution that annotates each package
//! with the markers under which it was selected.
//!
//! Why an explicit fork space rather than lazy marker-splitting: it is simpler,
//! deterministic, and covers the real cases (Linux/macOS/Windows ×
//! python_version) that make locks non-portable. Lazy splitting on arbitrary
//! marker variables is a future refinement; the merge/annotation machinery here
//! is the part that would be reused.

const std = @import("std");
const Allocator = std.mem.Allocator;
const marker = @import("marker.zig");
const version = @import("version.zig");
const Version = version.Version;

/// One concrete environment in the fork space, plus a human label used to build
/// resolution-markers in the lockfile.
pub const ForkEnv = struct {
    label: []const u8,
    env: marker.Env,
    /// The marker expression (as text) that selects this fork at install time,
    /// e.g. "sys_platform == 'linux' and python_version >= '3.11'".
    selector: []const u8,
};

/// The default fork space: the common platform × python-version matrix that
/// causes most real-world marker divergence. Callers may supply their own.
pub fn defaultForkSpace() []const ForkEnv {
    return &default_space;
}

const default_space = [_]ForkEnv{
    .{
        .label = "linux",
        .selector = "sys_platform == 'linux'",
        .env = .{
            .os_name = "posix",
            .sys_platform = "linux",
            .platform_system = "Linux",
            .platform_machine = "x86_64",
            .implementation_name = "cpython",
            .platform_python_implementation = "CPython",
        },
    },
    .{
        .label = "macos",
        .selector = "sys_platform == 'darwin'",
        .env = .{
            .os_name = "posix",
            .sys_platform = "darwin",
            .platform_system = "Darwin",
            .platform_machine = "arm64",
            .implementation_name = "cpython",
            .platform_python_implementation = "CPython",
        },
    },
    .{
        .label = "windows",
        .selector = "sys_platform == 'win32'",
        .env = .{
            .os_name = "nt",
            .sys_platform = "win32",
            .platform_system = "Windows",
            .platform_machine = "AMD64",
            .implementation_name = "cpython",
            .platform_python_implementation = "CPython",
        },
    },
};

/// A package selection together with the forks (by label) it applies to.
pub const UniversalEntry = struct {
    name: []const u8,
    extra: ?[]const u8,
    version: Version,
    /// Labels of the forks in which this (package, version) was selected.
    fork_labels: []const []const u8,
};

/// The merged result across all forks.
pub const UniversalSolution = struct {
    entries: []const UniversalEntry,
    /// The selectors of forks that actually contributed at least one package
    /// (used to emit `resolution-markers`).
    active_selectors: []const []const u8,
};

/// Group a list of (per-fork) selections into universal entries. `per_fork` is
/// indexed parallel to `forks`; each inner slice is that fork's chosen
/// packages. Entries that select the SAME (name, extra, version) across
/// multiple forks are merged, accumulating their fork labels — this is what
/// lets the lockfile store one row covering several platforms.
pub fn mergeForks(
    arena: Allocator,
    forks: []const ForkEnv,
    per_fork: []const []const Selection,
) !UniversalSolution {
    std.debug.assert(forks.len == per_fork.len);

    var entries: std.ArrayList(UniversalEntry) = .empty;
    var active: std.ArrayList([]const u8) = .empty;

    for (forks, per_fork) |fork, selections| {
        if (selections.len > 0) {
            if (!containsStr(active.items, fork.selector))
                try active.append(arena, fork.selector);
        }
        for (selections) |sel| {
            if (findEntry(entries.items, sel)) |idx| {
                // Append this fork's label to the existing entry.
                const e = &entries.items[idx];
                var labels: std.ArrayList([]const u8) = .empty;
                try labels.appendSlice(arena, e.fork_labels);
                try labels.append(arena, fork.label);
                e.fork_labels = try labels.toOwnedSlice(arena);
            } else {
                const labels = try arena.alloc([]const u8, 1);
                labels[0] = fork.label;
                try entries.append(arena, .{
                    .name = sel.name,
                    .extra = sel.extra,
                    .version = sel.version,
                    .fork_labels = labels,
                });
            }
        }
    }

    return .{
        .entries = try entries.toOwnedSlice(arena),
        .active_selectors = try active.toOwnedSlice(arena),
    };
}

/// A single per-fork package selection (the projection of a PubGrub Solution
/// back into human identity by the orchestration layer).
pub const Selection = struct {
    name: []const u8,
    extra: ?[]const u8 = null,
    version: Version,
};

fn findEntry(entries: []const UniversalEntry, sel: Selection) ?usize {
    for (entries, 0..) |e, i| {
        if (!std.mem.eql(u8, e.name, sel.name)) continue;
        if ((e.extra == null) != (sel.extra == null)) continue;
        if (e.extra != null and !std.mem.eql(u8, e.extra.?, sel.extra.?)) continue;
        if (e.version.order(sel.version) == .eq) return i;
    }
    return null;
}

fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, s)) return true;
    }
    return false;
}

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

fn v(arena: Allocator, s: []const u8) Version {
    return version.parse(arena, s) catch unreachable;
}

test "default fork space evaluates markers per platform" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const space = defaultForkSpace();
    try testing.expectEqual(@as(usize, 3), space.len);

    const m = try marker.parse(arena, "sys_platform == \"linux\"");
    // Only the linux fork should satisfy it.
    var linux_yes = false;
    for (space) |f| {
        const t = marker.eval(arena, m, f.env);
        if (std.mem.eql(u8, f.label, "linux")) {
            try testing.expectEqual(marker.Tri.yes, t);
            linux_yes = true;
        } else {
            try testing.expectEqual(marker.Tri.no, t);
        }
    }
    try testing.expect(linux_yes);
}

test "merge identical selection across forks into one entry" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const space = defaultForkSpace();

    // requests 2.32.3 selected in all three forks; pywin32 only on windows.
    const req = Selection{ .name = "requests", .version = v(arena, "2.32.3") };
    const win = Selection{ .name = "pywin32", .version = v(arena, "306") };

    const per_fork = [_][]const Selection{
        &.{req}, // linux
        &.{req}, // macos
        &.{ req, win }, // windows
    };

    const sol = try mergeForks(arena, space, &per_fork);

    // requests merged into one entry covering 3 forks; pywin32 separate (1).
    var requests_labels: usize = 0;
    var pywin_labels: usize = 0;
    for (sol.entries) |e| {
        if (std.mem.eql(u8, e.name, "requests")) requests_labels = e.fork_labels.len;
        if (std.mem.eql(u8, e.name, "pywin32")) pywin_labels = e.fork_labels.len;
    }
    try testing.expectEqual(@as(usize, 2), sol.entries.len);
    try testing.expectEqual(@as(usize, 3), requests_labels);
    try testing.expectEqual(@as(usize, 1), pywin_labels);
    try testing.expectEqual(@as(usize, 3), sol.active_selectors.len);
}

test "different versions across forks stay separate entries" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const space = defaultForkSpace();

    const old = Selection{ .name = "lib", .version = v(arena, "1.0") };
    const new = Selection{ .name = "lib", .version = v(arena, "2.0") };
    const per_fork = [_][]const Selection{ &.{old}, &.{new}, &.{new} };

    const sol = try mergeForks(arena, space, &per_fork);
    // Two distinct versions => two entries (one covering 1 fork, one covering 2).
    try testing.expectEqual(@as(usize, 2), sol.entries.len);
}
