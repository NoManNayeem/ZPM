//! Mapping between human package identity and the integer `PackageId` the
//! PubGrub core uses. A package identity is a normalized name plus an optional
//! extra (for the virtual-package-per-extra modeling that universal resolution
//! needs). The root is always id 0.
//!
//! Virtual packages: a dependency `foo[bar]` is modeled as two ids — the base
//! `foo` and the extra `foo[bar]` — that the forking layer pins to the same
//! version. Here we just allocate and look up ids; the pinning logic lives in
//! fork.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const PackageId = @import("term.zig").PackageId;

pub const root_id: PackageId = 0;

pub const Key = struct {
    name: []const u8,
    extra: ?[]const u8 = null,

    fn eql(a: Key, b: Key) bool {
        if (!std.mem.eql(u8, a.name, b.name)) return false;
        if (a.extra == null and b.extra == null) return true;
        if (a.extra == null or b.extra == null) return false;
        return std.mem.eql(u8, a.extra.?, b.extra.?);
    }
};

pub const Registry = struct {
    arena: Allocator,
    keys: std.ArrayList(Key),

    pub fn init(arena: Allocator) Registry {
        var r: Registry = .{ .arena = arena, .keys = .empty };
        // Reserve id 0 for the synthetic root.
        r.keys.append(arena, .{ .name = "" }) catch unreachable;
        return r;
    }

    /// Get the id for a key, allocating a fresh one if unseen. Names/extras are
    /// duplicated into the arena so callers may pass transient slices.
    pub fn intern(self: *Registry, key: Key) !PackageId {
        for (self.keys.items, 0..) |k, i| {
            if (k.eql(key)) return @intCast(i);
        }
        const owned: Key = .{
            .name = try self.arena.dupe(u8, key.name),
            .extra = if (key.extra) |e| try self.arena.dupe(u8, e) else null,
        };
        const id: PackageId = @intCast(self.keys.items.len);
        try self.keys.append(self.arena, owned);
        return id;
    }

    pub fn keyOf(self: Registry, id: PackageId) Key {
        return self.keys.items[id];
    }

    /// The base id (no extra) for whatever package `id` refers to.
    pub fn baseOf(self: *Registry, id: PackageId) !PackageId {
        const k = self.keys.items[id];
        if (k.extra == null) return id;
        return self.intern(.{ .name = k.name });
    }

    pub fn count(self: Registry) usize {
        return self.keys.items.len;
    }
};

//============================ tests ============================

const testing = std.testing;

test "intern assigns stable ids and dedupes" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    var reg = Registry.init(ta.allocator());

    const foo = try reg.intern(.{ .name = "foo" });
    const foo2 = try reg.intern(.{ .name = "foo" });
    const bar = try reg.intern(.{ .name = "bar" });
    try testing.expectEqual(foo, foo2);
    try testing.expect(foo != bar);
    try testing.expect(foo != root_id);
}

test "extras get distinct ids but share a base" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    var reg = Registry.init(ta.allocator());

    const foo = try reg.intern(.{ .name = "foo" });
    const foo_sec = try reg.intern(.{ .name = "foo", .extra = "security" });
    try testing.expect(foo != foo_sec);
    try testing.expectEqual(foo, try reg.baseOf(foo_sec));
    try testing.expectEqualStrings("security", reg.keyOf(foo_sec).extra.?);
}
