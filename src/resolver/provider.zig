//! Registry-backed DependencyProvider bridging the PubGrub core to live PyPI.
//!
//! Responsibilities:
//!   - map PackageId <-> normalized name via registry_ids.Registry
//!   - fetch + cache each project's PEP 691 page; derive candidate versions
//!     from wheel filenames that match the target (pure-python first for MVP)
//!   - fetch a version's METADATA (PEP 658 .metadata file) to read
//!     Requires-Dist, evaluate each requirement's marker against the current
//!     fork environment, and hand dependency terms back to the solver
//!
//! This provider resolves for ONE fork environment at a time; the forking layer
//! invokes it per fork. Markers therefore evaluate to a hard boolean here.
//!
//! Caching: project pages and parsed metadata are memoized per provider so the
//! solver's repeated queries don't refetch. Network errors surface as solver
//! errors (the solve aborts).

const std = @import("std");
const Allocator = std.mem.Allocator;
const pubgrub = @import("pubgrub.zig");
const term = @import("term.zig");
const PackageId = term.PackageId;
const Dependency = pubgrub.Dependency;
const version = @import("version.zig");
const Version = version.Version;
const vset = @import("version_set.zig");
const VersionSet = vset.VersionSet;
const requirement = @import("requirement.zig");
const marker = @import("marker.zig");
const ids = @import("registry_ids.zig");
const wheel_filename = @import("../wheel/filename.zig");
const wheel_tags = @import("../wheel/tags.zig");
const client_mod = @import("../registry/client.zig");
const Client = client_mod.Client;
const models = @import("../registry/models.zig");

pub const Provider = struct {
    arena: Allocator,
    client: *Client,
    registry: *ids.Registry,
    index_url: []const u8,
    env: marker.Env,
    /// Ordered list of compatibility tags supported by the target (most
    /// specific first). A wheel is installable iff one of its tags appears here.
    supported_tags: []const []const u8,
    /// When true, also offer versions that have only an sdist (no compatible
    /// wheel) so they can be built. Off by default (wheel-only).
    allow_sdist: bool = false,

    /// Memoized project pages, keyed by package id.
    page_cache: std.AutoHashMapUnmanaged(PackageId, models.ProjectFiles) = .empty,
    /// Memoized per-(id,version-string) dependency lists.
    dep_cache: std.StringHashMapUnmanaged([]const Dependency) = .empty,

    pub fn init(
        arena: Allocator,
        client: *Client,
        registry: *ids.Registry,
        index_url: []const u8,
        env: marker.Env,
        supported_tags: []const []const u8,
        allow_sdist: bool,
    ) Provider {
        return .{
            .arena = arena,
            .client = client,
            .registry = registry,
            .index_url = index_url,
            .env = env,
            .supported_tags = supported_tags,
            .allow_sdist = allow_sdist,
        };
    }

    pub fn dependencyProvider(self: *Provider) pubgrub.DependencyProvider {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: pubgrub.DependencyProvider.VTable = .{
        .choose_versions = chooseVersionsThunk,
        .get_dependencies = getDependenciesThunk,
    };

    pub fn page(self: *Provider, package: PackageId) !models.ProjectFiles {
        if (self.page_cache.get(package)) |p| return p;
        const key = self.registry.keyOf(package);
        const pf = try self.client.fetchProject(self.arena, self.index_url, key.name);
        try self.page_cache.put(self.arena, package, pf);
        return pf;
    }

    /// Versions of `package` that have an installable (pure-python, for MVP)
    /// wheel and fall within `set`, ordered newest-first.
    fn chooseVersions(self: *Provider, arena: Allocator, package: PackageId, set: VersionSet) ![]const Version {
        const pf = try self.page(package);

        var seen: std.ArrayList(Version) = .empty;
        for (pf.files) |f| {
            if (f.yanked) continue;
            var ver_text: []const u8 = undefined;
            switch (f.kind()) {
                .wheel => {
                    const wn = wheel_filename.parse(f.filename) catch continue;
                    // Accept any wheel whose tag the target supports.
                    if ((try wheel_tags.matchRank(arena, self.supported_tags, wn)) == null) continue;
                    ver_text = wn.version;
                },
                .sdist => {
                    if (!self.allow_sdist) continue;
                    ver_text = sdistVersion(f.filename) orelse continue;
                },
                .other => continue,
            }
            const v = version.parse(arena, ver_text) catch continue;
            if (v.isPreRelease()) continue; // PEP 440: exclude pre-releases by default
            if (!set.contains(v)) continue;
            if (!containsVersion(seen.items, v)) try seen.append(arena, v);
        }
        std.mem.sort(Version, seen.items, {}, struct {
            fn gt(_: void, a: Version, b: Version) bool {
                return a.order(b) == .gt;
            }
        }.gt);
        return seen.toOwnedSlice(arena);
    }

    fn getDependencies(self: *Provider, arena: Allocator, package: PackageId, v: Version) ![]const Dependency {
        const key = self.registry.keyOf(package);
        const ver_str = try printVersion(arena, v);
        const cache_key = try std.fmt.allocPrint(arena, "{s}@{s}", .{ key.name, ver_str });
        if (self.dep_cache.get(cache_key)) |d| return d;

        // Find a wheel file for this version and fetch its METADATA.
        const pf = try self.page(package);
        const md = (try self.fetchMetadataFor(arena, pf, ver_str)) orelse {
            try self.dep_cache.put(self.arena, cache_key, &.{});
            return &.{};
        };

        var deps: std.ArrayList(Dependency) = .empty;
        for (md.requires_dist) |req_str| {
            const req = requirement.parse(arena, req_str) catch continue;
            // Evaluate the marker against this fork's environment; drop if false
            // or unknown (a single-fork environment fully determines markers).
            if (req.marker) |m| {
                if (marker.eval(arena, m, self.env) != .yes) continue;
            }
            const dep_id = try self.registry.intern(.{ .name = req.name });
            try deps.append(arena, .{ .package = dep_id, .set = req.version_set });
        }

        const owned = try deps.toOwnedSlice(arena);
        try self.dep_cache.put(self.arena, cache_key, owned);
        return owned;
    }

    /// Fetch METADATA for a specific version by locating its wheel and using the
    /// PEP 658 `.metadata` sidecar (falling back to none if unavailable).
    fn fetchMetadataFor(self: *Provider, arena: Allocator, pf: models.ProjectFiles, ver_str: []const u8) !?@import("../wheel/metadata.zig").Metadata {
        const meta_mod = @import("../wheel/metadata.zig");
        // Prefer the best-ranked installable wheel for this version that
        // advertises a PEP 658 .metadata sidecar.
        var best_rank: ?usize = null;
        var best_url: ?[]const u8 = null;
        for (pf.files) |f| {
            if (f.kind() != .wheel) continue;
            const wn = wheel_filename.parse(f.filename) catch continue;
            if (!std.mem.eql(u8, wn.version, ver_str)) continue;
            if (!f.core_metadata.available) continue;
            const rank = (try wheel_tags.matchRank(arena, self.supported_tags, wn)) orelse continue;
            if (best_rank == null or rank < best_rank.?) {
                best_rank = rank;
                best_url = try f.metadataUrl(arena);
            }
        }
        if (best_url) |url| {
            const body = self.client.get(arena, url, &.{}, client_mod.default_max_body) catch return null;
            return try meta_mod.parse(arena, body);
        }
        return null;
    }

    fn chooseVersionsThunk(ctx: *anyopaque, arena: Allocator, package: PackageId, set: VersionSet) anyerror![]const Version {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        return self.chooseVersions(arena, package, set);
    }
    fn getDependenciesThunk(ctx: *anyopaque, arena: Allocator, package: PackageId, v: Version) anyerror![]const Dependency {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        return self.getDependencies(arena, package, v);
    }
};

fn isPurePython(wn: wheel_filename.WheelName) bool {
    // py3-none-any / py2.py3-none-any etc.: abi 'none' and platform 'any'.
    return std.mem.eql(u8, wn.abi_tag, "none") and std.mem.eql(u8, wn.platform_tag, "any");
}

/// Extract the version from an sdist filename: `name-version.tar.gz` or
/// `name-version.zip`. The version is the text between the last '-' and the
/// extension.
pub fn sdistVersion(fname: []const u8) ?[]const u8 {
    const stem = if (std.mem.endsWith(u8, fname, ".tar.gz"))
        fname[0 .. fname.len - 7]
    else if (std.mem.endsWith(u8, fname, ".zip"))
        fname[0 .. fname.len - 4]
    else
        return null;
    const dash = std.mem.lastIndexOfScalar(u8, stem, '-') orelse return null;
    if (dash + 1 >= stem.len) return null;
    return stem[dash + 1 ..];
}

fn containsVersion(list: []const Version, v: Version) bool {
    for (list) |x| {
        if (x.order(v) == .eq) return true;
    }
    return false;
}

/// Render a Version's release tuple back to a dotted string (epoch/pre/etc.
/// omitted; sufficient as a cache key and to match wheel filename versions for
/// the common case).
fn printVersion(arena: Allocator, v: Version) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (v.release, 0..) |n, i| {
        if (i != 0) try buf.append(arena, '.');
        try buf.print(arena, "{d}", .{n});
    }
    return buf.toOwnedSlice(arena);
}

//============================ tests ============================

const testing = std.testing;

test "isPurePython recognizes none/any wheels" {
    const pure = try wheel_filename.parse("requests-2.32.3-py3-none-any.whl");
    try testing.expect(isPurePython(pure));
    const compiled = try wheel_filename.parse("numpy-2.3.2-cp313-cp313-manylinux_2_17_x86_64.whl");
    try testing.expect(!isPurePython(compiled));
}

test "printVersion renders release tuple" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();
    const v = try version.parse(arena, "2.32.3");
    try testing.expectEqualStrings("2.32.3", try printVersion(arena, v));
}
