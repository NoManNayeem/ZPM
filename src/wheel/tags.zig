//! PEP 425 / PEP 600 compatibility tags: compute the ordered set of tags the
//! target interpreter+platform supports, and select the best-matching wheel.
//!
//! A wheel is installable iff any of its (dot-expanded) tags is in the
//! supported set; among installable wheels, the one whose tag has the LOWEST
//! index in the ordered supported list wins (most specific first). Pure-python
//! `py3-none-any` sits last as the broadest fallback.
//!
//! Scope for v0.1: CPython on the host, covering:
//!   - abi3 stable-ABI wheels (cp3X-abi3-<plat> for X<=current)
//!   - version-specific cp wheels (cpXY-cpXY-<plat>)
//!   - manylinux (PEP 600 perennial + legacy aliases) and musllinux on Linux
//!   - macOS (arch + a range of macosx_* deployment targets, incl. universal2)
//!   - windows (win_amd64 / win32)
//!   - pure-python (pyN-none-any, pyN.M-none-any)
//! This is the host-tag computation; cross-platform/universal tag sets layer on
//! top using the fork environments.

const std = @import("std");
const Allocator = std.mem.Allocator;
const filename = @import("filename.zig");

pub const Target = struct {
    /// CPython major.minor, e.g. {3, 12}.
    py_major: u8,
    py_minor: u8,
    os: enum { linux, macos, windows },
    /// Normalized machine, e.g. "x86_64", "aarch64", "arm64", "amd64".
    machine: []const u8,
    /// For manylinux: glibc major.minor (e.g. {2, 17}). Linux only.
    glibc: ?struct { major: u8, minor: u8 } = null,
    /// For musllinux: musl major.minor. Linux only.
    musl: ?struct { major: u8, minor: u8 } = null,
    /// For macOS: deployment target major.minor (e.g. {11, 0}).
    macos_version: ?struct { major: u8, minor: u8 } = null,
};

/// Compute the ordered supported tag list (most specific first). Allocated in
/// `arena`. Each entry is "py-abi-plat".
pub fn supportedTags(arena: Allocator, t: Target) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;

    const cp = try std.fmt.allocPrint(arena, "cp{d}{d}", .{ t.py_major, t.py_minor });
    const platforms = try platformTags(arena, t);

    // 1. cpXY-cpXY-<plat> (most specific: version-specific ABI)
    for (platforms) |plat| {
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}-{s}-{s}", .{ cp, cp, plat }));
    }
    // 2. cpXY-abi3-<plat> and cpXZ-abi3-<plat> for Z from current down to 2
    //    (stable ABI is forward-compatible: a cp32 abi3 wheel runs on cp3Y).
    var minor: i32 = t.py_minor;
    while (minor >= 2) : (minor -= 1) {
        const abi3_py = try std.fmt.allocPrint(arena, "cp{d}{d}", .{ t.py_major, minor });
        for (platforms) |plat| {
            try out.append(arena, try std.fmt.allocPrint(arena, "{s}-abi3-{s}", .{ abi3_py, plat }));
        }
    }
    // 3. cpXY-none-<plat>
    for (platforms) |plat| {
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}-none-{s}", .{ cp, plat }));
    }
    // 4. pure-python on this platform then any: pyXY-none-<plat>, pyX-none-<plat>
    for (platforms) |plat| {
        try out.append(arena, try std.fmt.allocPrint(arena, "py{d}{d}-none-{s}", .{ t.py_major, t.py_minor, plat }));
        try out.append(arena, try std.fmt.allocPrint(arena, "py{d}-none-{s}", .{ t.py_major, plat }));
    }
    // 5. pure-python any (broadest fallback)
    try out.append(arena, try std.fmt.allocPrint(arena, "cp{d}{d}-none-any", .{ t.py_major, t.py_minor }));
    try out.append(arena, try std.fmt.allocPrint(arena, "py{d}{d}-none-any", .{ t.py_major, t.py_minor }));
    try out.append(arena, try std.fmt.allocPrint(arena, "py{d}-none-any", .{t.py_major}));

    return out.toOwnedSlice(arena);
}

/// Platform tags for the target, most specific first.
fn platformTags(arena: Allocator, t: Target) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    switch (t.os) {
        .linux => {
            // manylinux (PEP 600): manylinux_<glibcmaj>_<glibcmin>_<arch> for
            // every minor from the target down to 0, plus legacy aliases.
            if (t.glibc) |g| {
                var m: i32 = g.minor;
                while (m >= 0) : (m -= 1) {
                    try out.append(arena, try std.fmt.allocPrint(arena, "manylinux_{d}_{d}_{s}", .{ g.major, m, t.machine }));
                    // Legacy aliases mapping to specific glibc versions.
                    if (g.major == 2 and m == 5) try out.append(arena, try std.fmt.allocPrint(arena, "manylinux1_{s}", .{t.machine}));
                    if (g.major == 2 and m == 12) try out.append(arena, try std.fmt.allocPrint(arena, "manylinux2010_{s}", .{t.machine}));
                    if (g.major == 2 and m == 17) try out.append(arena, try std.fmt.allocPrint(arena, "manylinux2014_{s}", .{t.machine}));
                }
            }
            if (t.musl) |mu| {
                var m: i32 = mu.minor;
                while (m >= 0) : (m -= 1) {
                    try out.append(arena, try std.fmt.allocPrint(arena, "musllinux_{d}_{d}_{s}", .{ mu.major, m, t.machine }));
                }
            }
            try out.append(arena, try std.fmt.allocPrint(arena, "linux_{s}", .{t.machine}));
        },
        .macos => {
            const mv_major: u8 = if (t.macos_version) |mv| mv.major else 11;
            // From the deployment target down to 10.0, emit arch + universal2.
            // For major >= 11, the minor is conventionally 0.
            var major: i32 = mv_major;
            while (major >= 10) : (major -= 1) {
                const minor_hi: i32 = if (major == 10) 15 else 0;
                var minor: i32 = minor_hi;
                while (minor >= 0) : (minor -= 1) {
                    try out.append(arena, try std.fmt.allocPrint(arena, "macosx_{d}_{d}_{s}", .{ major, minor, t.machine }));
                    try out.append(arena, try std.fmt.allocPrint(arena, "macosx_{d}_{d}_universal2", .{ major, minor }));
                    if (major != 10) break; // majors >= 11 only use minor 0
                }
            }
        },
        .windows => {
            try out.append(arena, try arena.dupe(u8, t.machine)); // win_amd64 / win32 passed in
        },
    }
    return out.toOwnedSlice(arena);
}

/// Index of the best-matching supported tag for a wheel, or null if none match.
/// Lower index = more specific = preferred.
pub fn matchRank(arena: Allocator, supported: []const []const u8, wn: filename.WheelName) !?usize {
    const wheel_tags = try wn.expandTags(arena);
    var best: ?usize = null;
    for (wheel_tags) |wt| {
        for (supported, 0..) |st, i| {
            if (std.mem.eql(u8, wt, st)) {
                if (best == null or i < best.?) best = i;
            }
        }
    }
    return best;
}

/// Build a host Target from the build target + interpreter version.
pub fn hostTarget(py_major: u8, py_minor: u8, machine: []const u8) Target {
    const builtin = @import("builtin");
    return switch (builtin.os.tag) {
        .linux => .{
            .py_major = py_major,
            .py_minor = py_minor,
            .os = .linux,
            .machine = machine,
            // Assume a broadly-compatible manylinux baseline; refined detection
            // (reading the host glibc) is a follow-up.
            .glibc = .{ .major = 2, .minor = 17 },
        },
        .macos => .{
            .py_major = py_major,
            .py_minor = py_minor,
            .os = .macos,
            .machine = machine,
            .macos_version = .{ .major = 11, .minor = 0 },
        },
        .windows => .{
            .py_major = py_major,
            .py_minor = py_minor,
            .os = .windows,
            .machine = machine,
        },
        else => .{ .py_major = py_major, .py_minor = py_minor, .os = .linux, .machine = machine, .glibc = .{ .major = 2, .minor = 17 } },
    };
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

test "pure-python wheel matches with low priority" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const t: Target = .{ .py_major = 3, .py_minor = 12, .os = .macos, .machine = "arm64", .macos_version = .{ .major = 14, .minor = 0 } };
    const supported = try supportedTags(arena, t);

    const wn = try filename.parse("requests-2.32.3-py3-none-any.whl");
    const rank = (try matchRank(arena, supported, wn)).?;
    // py3-none-any is the very last tag.
    try testing.expectEqual(supported.len - 1, rank);
}

test "version-specific cp wheel preferred over pure-python" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const t: Target = .{ .py_major = 3, .py_minor = 12, .os = .linux, .machine = "x86_64", .glibc = .{ .major = 2, .minor = 17 } };
    const supported = try supportedTags(arena, t);

    const compiled = try filename.parse("numpy-2.3.2-cp312-cp312-manylinux_2_17_x86_64.whl");
    const pure = try filename.parse("numpy-2.3.2-py3-none-any.whl");
    const r_compiled = (try matchRank(arena, supported, compiled)).?;
    const r_pure = (try matchRank(arena, supported, pure)).?;
    try testing.expect(r_compiled < r_pure); // compiled wheel wins
}

test "incompatible wheel does not match" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const t: Target = .{ .py_major = 3, .py_minor = 12, .os = .macos, .machine = "arm64", .macos_version = .{ .major = 14, .minor = 0 } };
    const supported = try supportedTags(arena, t);

    // A Windows wheel on macOS: no match.
    const win = try filename.parse("foo-1.0-cp312-cp312-win_amd64.whl");
    try testing.expect((try matchRank(arena, supported, win)) == null);
}

test "manylinux2014 alias matches glibc 2.17" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const t: Target = .{ .py_major = 3, .py_minor = 11, .os = .linux, .machine = "x86_64", .glibc = .{ .major = 2, .minor = 17 } };
    const supported = try supportedTags(arena, t);

    const legacy = try filename.parse("lxml-5.0-cp311-cp311-manylinux2014_x86_64.whl");
    try testing.expect((try matchRank(arena, supported, legacy)) != null);
}

test "abi3 wheel for older minor matches current interpreter" {
    var ta = TArena.init();
    defer ta.deinit();
    const arena = ta.alloc();
    const t: Target = .{ .py_major = 3, .py_minor = 12, .os = .macos, .machine = "arm64", .macos_version = .{ .major = 14, .minor = 0 } };
    const supported = try supportedTags(arena, t);

    // cp39-abi3 wheel should be usable on cp312 (stable ABI forward-compat).
    const abi3 = try filename.parse("cryptography-42.0-cp39-abi3-macosx_11_0_arm64.whl");
    try testing.expect((try matchRank(arena, supported, abi3)) != null);
}
