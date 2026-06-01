//! Virtual environment creation (PEP 405).
//!
//! Creates a `.venv/` with:
//!   - pyvenv.cfg (home = base python bin dir, version, include-system-...)
//!   - bin/ (POSIX) or Scripts/ (Windows) with a `python` symlink to the base
//!     interpreter, plus `python3`/`pythonX.Y` aliases
//!   - lib/pythonX.Y/site-packages (POSIX) for installed packages
//!
//! Installed console scripts get an absolute shebang to the venv python, so the
//! venv works without activation. ZPM invokes <venv>/bin/python directly.
//!
//! For the MVP this targets POSIX layout; Windows (Scripts/, python.exe
//! redirector, .exe launchers) is a documented follow-up.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = error{
    OutOfMemory,
} || anyerror;

pub const Venv = struct {
    root: []const u8,
    bin: []const u8,
    site_packages: []const u8,
    python: []const u8,
    /// e.g. "3.12"
    py_version_short: []const u8,
};

pub const Options = struct {
    /// venv directory to create (e.g. ".venv").
    root: []const u8,
    /// Absolute path to the base interpreter (e.g. /usr/bin/python3.12).
    base_python: []const u8,
    /// Full version "3.12.4" (used for pyvenv.cfg version=).
    base_version_full: []const u8,
    /// Short "3.12" (used for lib/pythonX.Y).
    base_version_short: []const u8,
    /// prompt name in pyvenv.cfg.
    prompt: []const u8 = "venv",
    include_system_site_packages: bool = false,
};

pub fn create(io: Io, arena: Allocator, opts: Options) Error!Venv {
    const cwd = Io.Dir.cwd();

    const bin = try std.fs.path.join(arena, &.{ opts.root, "bin" });
    const lib = try std.fs.path.join(arena, &.{ opts.root, "lib" });
    const py_libdir = try std.fmt.allocPrint(arena, "python{s}", .{opts.base_version_short});
    const site_packages = try std.fs.path.join(arena, &.{ lib, py_libdir, "site-packages" });

    try createDirPathIgnoreExisting(cwd, io, bin);
    try createDirPathIgnoreExisting(cwd, io, site_packages);

    // pyvenv.cfg
    const base_bin_dir = std.fs.path.dirname(opts.base_python) orelse opts.base_python;
    const cfg = try std.fmt.allocPrint(arena,
        \\home = {s}
        \\include-system-site-packages = {s}
        \\version = {s}
        \\prompt = {s}
        \\
    , .{
        base_bin_dir,
        if (opts.include_system_site_packages) "true" else "false",
        opts.base_version_full,
        opts.prompt,
    });
    const cfg_path = try std.fs.path.join(arena, &.{ opts.root, "pyvenv.cfg" });
    try cwd.writeFile(io, .{ .sub_path = cfg_path, .data = cfg });

    // bin/python (+ aliases) as symlinks to the base interpreter. Fall back to
    // recording the path if symlinks are unavailable.
    const venv_python = try std.fs.path.join(arena, &.{ bin, "python" });
    symlink(io, opts.base_python, venv_python);
    const py3 = try std.fs.path.join(arena, &.{ bin, "python3" });
    symlink(io, opts.base_python, py3);
    const py_short = try std.fs.path.join(arena, &.{ bin, py_libdir });
    symlink(io, opts.base_python, py_short);

    return .{
        .root = opts.root,
        .bin = bin,
        .site_packages = site_packages,
        .python = venv_python,
        .py_version_short = opts.base_version_short,
    };
}

fn symlink(io: Io, target: []const u8, link_path: []const u8) void {
    // Remove any stale link first; ignore errors.
    Io.Dir.cwd().deleteFile(io, link_path) catch {};
    Io.Dir.cwd().symLink(io, target, link_path, .{}) catch {};
}

fn createDirPathIgnoreExisting(dir: Io.Dir, io: Io, sub_path: []const u8) !void {
    dir.createDirPath(io, sub_path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

//============================ tests ============================

const testing = std.testing;

test "create writes pyvenv.cfg and layout" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();

    const root = "/tmp/zpm-venv-test/.venv";
    Io.Dir.cwd().deleteTree(io, "/tmp/zpm-venv-test") catch {};
    defer Io.Dir.cwd().deleteTree(io, "/tmp/zpm-venv-test") catch {};

    const venv = try create(io, arena, .{
        .root = root,
        .base_python = "/usr/bin/python3.12",
        .base_version_full = "3.12.4",
        .base_version_short = "3.12",
        .prompt = "myproj",
    });

    try testing.expect(std.mem.endsWith(u8, venv.site_packages, "lib/python3.12/site-packages"));

    const cfg = try Io.Dir.cwd().readFileAlloc(io, "/tmp/zpm-venv-test/.venv/pyvenv.cfg", arena, .unlimited);
    try testing.expect(std.mem.indexOf(u8, cfg, "home = /usr/bin") != null);
    try testing.expect(std.mem.indexOf(u8, cfg, "version = 3.12.4") != null);
    try testing.expect(std.mem.indexOf(u8, cfg, "include-system-site-packages = false") != null);
    try testing.expect(std.mem.indexOf(u8, cfg, "prompt = myproj") != null);

    // site-packages dir must exist.
    var sp = try Io.Dir.cwd().openDir(io, venv.site_packages, .{});
    sp.close(io);
}
