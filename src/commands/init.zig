//! `zpm init` — scaffold pyproject.toml, an empty zpm.lock, and a .gitignore.

const std = @import("std");
const Context = @import("../context.zig").Context;
const common = @import("common.zig");
const Project = @import("../project/project.zig").Project;
const lockfile = @import("../lockfile/lockfile.zig");

pub fn run(ctx: *Context, args: []const []const u8) !u8 {
    _ = args;
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cwd = std.Io.Dir.cwd();

    // Don't clobber an existing pyproject.toml.
    if (fileExists(ctx, common.pyproject_name)) {
        ctx.ui.fatal("zpm init: {s} already exists", .{common.pyproject_name});
        return 1;
    }

    const project: Project = .{
        .name = "app",
        .version = "0.1.0",
        .requires_python = ">=3.9",
        .dependencies = &.{},
    };
    try common.writeProject(ctx, arena, project);

    const empty_lock: lockfile.Lock = .{ .packages = &.{} };
    try common.writeLock(ctx, arena, empty_lock);

    // A minimal .gitignore (don't overwrite an existing one).
    if (!fileExists(ctx, ".gitignore")) {
        try cwd.writeFile(ctx.io, .{ .sub_path = ".gitignore", .data = ".venv/\n__pycache__/\n" });
    }

    ctx.ui.info("Initialized project: {s} {s}", .{ project.name, project.version });
    ctx.ui.info("  created {s}, {s}, .gitignore", .{ common.pyproject_name, common.lock_name });
    return 0;
}

fn fileExists(ctx: *Context, path: []const u8) bool {
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch return false;
    return true;
}
