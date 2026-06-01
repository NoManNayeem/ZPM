//! Wheel installation into a venv's site-packages.
//!
//! For the MVP we install pure-python wheels (Root-Is-Purelib: true), the
//! common case for `py3-none-any` distributions. The procedure:
//!   1. Extract the whole .whl (a zip) into site-packages.
//!   2. Read {dist}-{ver}.dist-info/WHEEL; warn on major-version mismatch.
//!   3. Spread {dist}-{ver}.data/<scheme>/ subtrees to their venv scheme dirs
//!      (scripts -> bin, data/headers -> prefix/include). purelib/platlib stay
//!      in site-packages.
//!   4. Generate console-script shims from entry_points.txt [console_scripts].
//!   5. Write an INSTALLER file naming us ("zpm").
//!
//! Integrity: ZPM verifies the wheel's SHA-256 against the index hash BEFORE
//! this step (cache layer). Per-member RECORD verification is a follow-up; the
//! 0.16 zip extractor cannot verify CRC (it panics), so the content hash is the
//! guarantee.
//!
//! `std.zip` extracts with backslashes disabled and verify_checksums=false
//! (the latter is mandatory: true hits an @panic in 0.16).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const filename = @import("filename.zig");

pub const Error = error{
    DistInfoNotFound,
    UnsupportedWheelVersion,
    OutOfMemory,
} || anyerror;

pub const InstallResult = struct {
    dist_info_dir: []const u8,
    /// Names of console scripts generated (in the venv bin dir).
    scripts: []const []const u8,
};

pub const Paths = struct {
    /// Where importable modules go (purelib), e.g. <venv>/lib/python3.X/site-packages
    site_packages: []const u8,
    /// Where console scripts go, e.g. <venv>/bin (or Scripts on Windows)
    bin: []const u8,
    /// Absolute path to the venv's python interpreter, for script shebangs.
    python: []const u8,
};

/// Install a wheel located at `wheel_path` into the given venv `paths`.
pub fn install(
    io: Io,
    arena: Allocator,
    wheel_path: []const u8,
    wheel_filename: []const u8,
    paths: Paths,
) Error!InstallResult {
    const cwd = Io.Dir.cwd();
    const wn = try filename.parse(wheel_filename);

    // Ensure site-packages exists, then extract the whole wheel into it.
    try createDirPathIgnoreExisting(cwd, io, paths.site_packages);
    var site_dir = try cwd.openDir(io, paths.site_packages, .{});
    defer site_dir.close(io);

    {
        var wheel_file = try cwd.openFile(io, wheel_path, .{});
        defer wheel_file.close(io);
        var rbuf: [64 * 1024]u8 = undefined;
        var reader = wheel_file.reader(io, &rbuf);
        try std.zip.extract(site_dir, &reader, .{ .verify_checksums = false });
    }

    // Locate the .dist-info directory: "{normalized_dist}-{version}.dist-info".
    const dist_info_name = try std.fmt.allocPrint(
        arena,
        "{s}-{s}.dist-info",
        .{ wn.distribution, wn.version },
    );
    const dist_info_path = try std.fs.path.join(arena, &.{ paths.site_packages, dist_info_name });

    // Validate WHEEL version (best-effort) and write INSTALLER.
    try checkWheelVersion(io, arena, dist_info_path);
    try writeInstaller(io, arena, dist_info_path);

    // Spread the .data scheme directory if present.
    try spreadDataScheme(io, arena, paths, wn);

    // Generate console scripts from entry_points.txt.
    const scripts = generateConsoleScripts(io, arena, dist_info_path, paths) catch &.{};

    return .{ .dist_info_dir = dist_info_path, .scripts = scripts };
}

fn checkWheelVersion(io: Io, arena: Allocator, dist_info_path: []const u8) !void {
    const wheel_meta_path = try std.fs.path.join(arena, &.{ dist_info_path, "WHEEL" });
    const content = Io.Dir.cwd().readFileAlloc(io, wheel_meta_path, arena, .unlimited) catch
        return; // tolerate missing WHEEL for now
    // Find "Wheel-Version: X.Y"; abort if major > 1.
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (std.mem.startsWith(u8, trimmed, "Wheel-Version:")) {
            const v = std.mem.trim(u8, trimmed["Wheel-Version:".len..], " \t");
            const dot = std.mem.indexOfScalar(u8, v, '.') orelse v.len;
            const major = std.fmt.parseInt(u32, v[0..dot], 10) catch 1;
            if (major > 1) return error.UnsupportedWheelVersion;
        }
    }
}

fn writeInstaller(io: Io, arena: Allocator, dist_info_path: []const u8) !void {
    const installer_path = try std.fs.path.join(arena, &.{ dist_info_path, "INSTALLER" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = installer_path, .data = "zpm\n" });
}

/// Move {dist}.data/<scheme>/ subtrees into their venv locations. scripts ->
/// bin; data/headers -> placed under the venv prefix (parent of bin). For the
/// MVP we handle 'scripts' (the common case); other schemes are extracted in
/// place and left under site-packages if absent here.
fn spreadDataScheme(io: Io, arena: Allocator, paths: Paths, wn: filename.WheelName) !void {
    const data_name = try std.fmt.allocPrint(arena, "{s}-{s}.data", .{ wn.distribution, wn.version });
    const data_path = try std.fs.path.join(arena, &.{ paths.site_packages, data_name });

    const cwd = Io.Dir.cwd();
    var data_dir = cwd.openDir(io, data_path, .{ .iterate = true }) catch return; // no .data, fine
    defer data_dir.close(io);

    const scripts_src = try std.fs.path.join(arena, &.{ data_path, "scripts" });
    if (dirExists(io, scripts_src)) {
        try createDirPathIgnoreExisting(cwd, io, paths.bin);
        try moveDirContents(io, arena, scripts_src, paths.bin);
    }
}

/// Parse entry_points.txt [console_scripts] and write a POSIX shim per entry.
fn generateConsoleScripts(io: Io, arena: Allocator, dist_info_path: []const u8, paths: Paths) ![]const []const u8 {
    const ep_path = try std.fs.path.join(arena, &.{ dist_info_path, "entry_points.txt" });
    const content = Io.Dir.cwd().readFileAlloc(io, ep_path, arena, .unlimited) catch
        return &.{};

    var scripts: std.ArrayList([]const u8) = .empty;
    var in_console = false;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_console = std.mem.eql(u8, line, "[console_scripts]");
            continue;
        }
        if (!in_console) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const name = std.mem.trim(u8, line[0..eq], " \t");
        const target = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (name.len == 0 or target.len == 0) continue;
        try writeConsoleScript(io, arena, paths, name, target);
        try scripts.append(arena, try arena.dupe(u8, name));
    }
    return scripts.toOwnedSlice(arena);
}

/// A console-script target is "module" or "module:object.attr". Write a POSIX
/// python shim that imports and calls it.
fn writeConsoleScript(io: Io, arena: Allocator, paths: Paths, name: []const u8, target: []const u8) !void {
    // Strip any "[extras]" suffix.
    var t = target;
    if (std.mem.indexOfScalar(u8, t, '[')) |b| t = std.mem.trim(u8, t[0..b], " \t");

    const colon = std.mem.indexOfScalar(u8, t, ':');
    const module = if (colon) |c| t[0..c] else t;
    const attr = if (colon) |c| t[c + 1 ..] else "main";
    // The callable's top-level name (before any dotted attribute access).
    const top = blk: {
        const dot = std.mem.indexOfScalar(u8, attr, '.') orelse attr.len;
        break :blk attr[0..dot];
    };

    const body = try std.fmt.allocPrint(arena,
        \\#!{s}
        \\# -*- coding: utf-8 -*-
        \\import sys
        \\from {s} import {s}
        \\if __name__ == "__main__":
        \\    sys.exit({s}())
        \\
    , .{ paths.python, module, top, attr });

    try createDirPathIgnoreExisting(Io.Dir.cwd(), io, paths.bin);
    const script_path = try std.fs.path.join(arena, &.{ paths.bin, name });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = body });
    // Make it executable (best-effort; POSIX only).
    setExecutable(io, script_path);
}

fn setExecutable(io: Io, path: []const u8) void {
    const file = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch return;
    defer file.close(io);
    file.setPermissions(io, Io.File.Permissions.fromMode(0o755)) catch {};
}

//============================ fs helpers ============================

fn createDirPathIgnoreExisting(dir: Io.Dir, io: Io, sub_path: []const u8) !void {
    dir.createDirPath(io, sub_path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

fn dirExists(io: Io, path: []const u8) bool {
    var d = Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

/// Move every entry from `src_dir` into `dst_dir` (rename within the same
/// filesystem; falls back to copy on cross-device).
fn moveDirContents(io: Io, arena: Allocator, src_dir: []const u8, dst_dir: []const u8) !void {
    const cwd = Io.Dir.cwd();
    var src = try cwd.openDir(io, src_dir, .{ .iterate = true });
    defer src.close(io);
    var it = src.iterate();
    while (try it.next(io)) |entry| {
        const from = try std.fs.path.join(arena, &.{ src_dir, entry.name });
        const to = try std.fs.path.join(arena, &.{ dst_dir, entry.name });
        cwd.rename(from, cwd, to, io) catch {
            // Cross-device or exists: copy bytes instead.
            const bytes = cwd.readFileAlloc(io, from, arena, .unlimited) catch continue;
            cwd.writeFile(io, .{ .sub_path = to, .data = bytes }) catch {};
        };
    }
}

//============================ tests ============================

const testing = std.testing;

test "console script target parsing helpers" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const root = "/tmp/zpm-script-test";
    Io.Dir.cwd().deleteTree(io, root) catch {};
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const bin = try std.fs.path.join(arena, &.{ root, "bin" });

    const paths: Paths = .{
        .site_packages = root,
        .bin = bin,
        .python = "/venv/bin/python",
    };
    try writeConsoleScript(io, arena, paths, "flask", "flask.cli:main");

    const script = try std.fs.path.join(arena, &.{ bin, "flask" });
    const content = try Io.Dir.cwd().readFileAlloc(io, script, arena, .unlimited);
    try testing.expect(std.mem.indexOf(u8, content, "#!/venv/bin/python") != null);
    try testing.expect(std.mem.indexOf(u8, content, "from flask.cli import main") != null);
    try testing.expect(std.mem.indexOf(u8, content, "sys.exit(main())") != null);
}
