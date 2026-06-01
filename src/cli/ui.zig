//! User-facing output. stdout is reserved for machine-consumable data (and is
//! the only thing emitted in `--json` mode); human progress, status, and
//! errors go to stderr. This mirrors uv's split and keeps `zpm lock --json`
//! pipeable.
//!
//! Note: `Io.File.Writer` holds a pointer into the buffer it was initialized
//! with. Because `Ui` (and the `Context` that owns it) are returned/moved by
//! value during construction, the writers are initialized lazily on first use
//! — at which point `*Ui` has a stable address and `&self.out_buf` is valid.

const std = @import("std");
const Io = std.Io;

pub const Ui = struct {
    io: Io,
    json: bool = false,
    verbosity: Verbosity = .normal,

    out_file: Io.File.Writer = undefined,
    err_file: Io.File.Writer = undefined,
    out_buf: [4096]u8 = undefined,
    err_buf: [4096]u8 = undefined,
    ready: bool = false,

    pub const Verbosity = enum { quiet, normal, verbose, debug };

    pub fn init(io: Io) Ui {
        return .{ .io = io };
    }

    pub fn deinit(self: *Ui) void {
        if (!self.ready) return;
        self.out().flush() catch {};
        self.err().flush() catch {};
    }

    /// Initialize the file writers against the now-stable inline buffers.
    fn ensureReady(self: *Ui) void {
        if (self.ready) return;
        // stdout/stderr are never seekable for a CLI; streaming mode avoids a
        // failed positional (pwrite) syscall and the offset-0 overwrite bug.
        self.out_file = .initStreaming(.stdout(), self.io, &self.out_buf);
        self.err_file = .initStreaming(.stderr(), self.io, &self.err_buf);
        self.ready = true;
    }

    pub fn out(self: *Ui) *Io.Writer {
        self.ensureReady();
        return &self.out_file.interface;
    }

    pub fn err(self: *Ui) *Io.Writer {
        self.ensureReady();
        return &self.err_file.interface;
    }

    /// Human-facing status line on stderr (suppressed by --quiet and in JSON
    /// mode). Best-effort: output errors are swallowed.
    pub fn info(self: *Ui, comptime fmt: []const u8, args: anytype) void {
        if (self.json or self.verbosity == .quiet) return;
        const w = self.err();
        w.print(fmt ++ "\n", args) catch return;
        w.flush() catch {};
    }

    /// Error line on stderr. Always shown.
    pub fn fatal(self: *Ui, comptime fmt: []const u8, args: anytype) void {
        const w = self.err();
        w.print(fmt ++ "\n", args) catch return;
        w.flush() catch {};
    }

    /// Machine output on stdout (data the user may pipe). Flushed on deinit.
    pub fn print(self: *Ui, comptime fmt: []const u8, args: anytype) !void {
        const w = self.out();
        try w.print(fmt, args);
    }
};

test "ui writes status without crashing" {
    var threaded = std.Io.Threaded.init_single_threaded;
    var ui = Ui.init(threaded.io());
    defer ui.deinit();
    ui.info("hello {s}", .{"world"});
}
