//! The pyproject.toml project model ([project] table, PEP 621) — the subset
//! ZPM reads and writes: name, version, requires-python, dependencies.
//!
//! ZPM owns a simple writer that regenerates the [project] table when `add`/
//! `remove` mutate dependencies. We deliberately do not preserve arbitrary
//! user formatting/comments in v0.1 (a round-tripping editor is a follow-up);
//! reads tolerate unknown tables, writes emit a clean canonical form.

const std = @import("std");
const Allocator = std.mem.Allocator;
const toml = @import("../toml/toml.zig");

pub const Project = struct {
    name: []const u8 = "",
    version: []const u8 = "0.1.0",
    requires_python: ?[]const u8 = null,
    /// PEP 508 dependency strings.
    dependencies: []const []const u8 = &.{},

    pub fn parse(arena: Allocator, source: []const u8) !Project {
        const root = try toml.parse(arena, source);
        var p: Project = .{};
        const proj = root.get("project") orelse return p;
        if (proj != .table) return p;
        const t = proj.table;
        if (t.getString("name")) |n| p.name = n;
        if (t.getString("version")) |v| p.version = v;
        p.requires_python = t.getString("requires-python");
        if (t.get("dependencies")) |d| {
            if (d == .array) {
                var deps: std.ArrayList([]const u8) = .empty;
                for (d.array) |item| {
                    if (item == .string) try deps.append(arena, item.string);
                }
                p.dependencies = try deps.toOwnedSlice(arena);
            }
        }
        return p;
    }

    pub fn write(self: Project, w: *std.Io.Writer) !void {
        try w.writeAll("[project]\n");
        try w.writeAll("name = ");
        try toml.writeString(w, self.name);
        try w.writeByte('\n');
        try w.writeAll("version = ");
        try toml.writeString(w, self.version);
        try w.writeByte('\n');
        if (self.requires_python) |rp| {
            try w.writeAll("requires-python = ");
            try toml.writeString(w, rp);
            try w.writeByte('\n');
        }
        try w.writeAll("dependencies = [");
        if (self.dependencies.len == 0) {
            try w.writeAll("]\n");
        } else {
            try w.writeByte('\n');
            for (self.dependencies) |dep| {
                try w.writeAll("    ");
                try toml.writeString(w, dep);
                try w.writeAll(",\n");
            }
            try w.writeAll("]\n");
        }
    }

    pub fn writeAlloc(self: Project, arena: Allocator) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        var aw = std.Io.Writer.Allocating.fromArrayList(arena, &buf);
        try self.write(&aw.writer);
        return aw.written();
    }

    /// Return a copy of `dependencies` with `dep_name`'s requirement added or
    /// replaced (matched by leading package name, case-insensitively).
    pub fn withDependency(self: Project, arena: Allocator, spec: []const u8) ![]const []const u8 {
        const new_name = leadingName(spec);
        var out: std.ArrayList([]const u8) = .empty;
        var replaced = false;
        for (self.dependencies) |existing| {
            if (std.ascii.eqlIgnoreCase(leadingName(existing), new_name)) {
                try out.append(arena, spec);
                replaced = true;
            } else {
                try out.append(arena, existing);
            }
        }
        if (!replaced) try out.append(arena, spec);
        return out.toOwnedSlice(arena);
    }

    /// Return a copy of `dependencies` without any entry whose leading name
    /// matches `name` (case-insensitive). `removed` reports whether anything
    /// was dropped.
    pub fn withoutDependency(self: Project, arena: Allocator, name: []const u8, removed: *bool) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        removed.* = false;
        for (self.dependencies) |existing| {
            if (std.ascii.eqlIgnoreCase(leadingName(existing), name)) {
                removed.* = true;
            } else {
                try out.append(arena, existing);
            }
        }
        return out.toOwnedSlice(arena);
    }
};

/// The package name at the start of a PEP 508 spec (up to a version/marker/extra
/// delimiter or whitespace).
fn leadingName(spec: []const u8) []const u8 {
    var i: usize = 0;
    while (i < spec.len) : (i += 1) {
        const c = spec[i];
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) break;
    }
    return spec[0..i];
}

//============================ tests ============================

const testing = std.testing;

test "parse pyproject project table" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();
    const src =
        \\[project]
        \\name = "myapp"
        \\version = "1.2.0"
        \\requires-python = ">=3.10"
        \\dependencies = ["requests>=2.0", "flask"]
        \\
        \\[tool.other]
        \\ignored = true
    ;
    const p = try Project.parse(arena, src);
    try testing.expectEqualStrings("myapp", p.name);
    try testing.expectEqualStrings("1.2.0", p.version);
    try testing.expectEqualStrings(">=3.10", p.requires_python.?);
    try testing.expectEqual(@as(usize, 2), p.dependencies.len);
}

test "write then parse round-trips" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();
    const p: Project = .{
        .name = "demo",
        .version = "0.1.0",
        .requires_python = ">=3.9",
        .dependencies = &.{ "requests", "rich>=13" },
    };
    const text = try p.writeAlloc(arena);
    const back = try Project.parse(arena, text);
    try testing.expectEqualStrings("demo", back.name);
    try testing.expectEqual(@as(usize, 2), back.dependencies.len);
    try testing.expectEqualStrings("requests", back.dependencies[0]);
}

test "add and remove dependency by name" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();
    const p: Project = .{ .dependencies = &.{ "requests>=2.0", "flask" } };

    // Replace existing requests with a new spec.
    const added = try p.withDependency(arena, "requests==2.32.3");
    try testing.expectEqual(@as(usize, 2), added.len);
    try testing.expectEqualStrings("requests==2.32.3", added[0]);

    // Add a brand new one.
    const p2: Project = .{ .dependencies = added };
    const added2 = try p2.withDependency(arena, "rich");
    try testing.expectEqual(@as(usize, 3), added2.len);

    // Remove flask.
    var removed = false;
    const p3: Project = .{ .dependencies = added2 };
    const after = try p3.withoutDependency(arena, "flask", &removed);
    try testing.expect(removed);
    try testing.expectEqual(@as(usize, 2), after.len);
}
