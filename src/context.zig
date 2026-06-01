//! The `Context` carries everything threaded through ZPM: the `Io` instance,
//! allocators, the environment, resolved on-disk paths, the registry base URL
//! (injectable so tests can point at a local fixture index), and a `Ui` for
//! human-facing output. Commands receive `*Context` and never reach for global
//! state or stdlib IO directly.

const std = @import("std");
const Ui = @import("cli/ui.zig").Ui;

pub const default_registry_url = "https://pypi.org/simple";

pub const Context = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    /// Process-lifetime arena; freed wholesale at exit. Good for paths and
    /// other allocations that live as long as the command.
    arena: std.mem.Allocator,
    environ: std.process.Environ,
    ui: Ui,
    /// Base URL of the package index. Overridable via $ZPM_INDEX_URL and, in
    /// tests, by assigning directly so the registry client hits 127.0.0.1.
    registry_url: []const u8,

    pub const Options = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        environ: std.process.Environ,
    };

    pub fn init(opts: Options) Context {
        const registry_url = opts.environ.getPosix("ZPM_INDEX_URL") orelse default_registry_url;
        return .{
            .io = opts.io,
            .gpa = opts.gpa,
            .arena = opts.arena,
            .environ = opts.environ,
            .ui = Ui.init(opts.io),
            .registry_url = registry_url,
        };
    }

    pub fn deinit(self: *Context) void {
        self.ui.deinit();
    }
};

test "context initializes with default registry" {
    // Smoke test: a Context built with an empty environ falls back to PyPI.
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var ctx = Context.init(.{
        .io = io,
        .gpa = std.testing.allocator,
        .arena = std.testing.allocator,
        .environ = .empty,
    });
    defer ctx.deinit();
    try std.testing.expectEqualStrings(default_registry_url, ctx.registry_url);
}
