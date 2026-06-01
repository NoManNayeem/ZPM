//! Data model for the package index. Mirrors the PEP 691 JSON Simple API
//! response shape, narrowed to the fields ZPM needs. Parsed values are owned by
//! the arena passed to the parser.

const std = @import("std");

pub const Hashes = struct {
    /// Hex-encoded sha256 digest from the index (NOT the base64 RECORD form).
    sha256: ?[]const u8 = null,
};

/// "core-metadata" advertisement (PEP 658/714). Either a bool, or an object of
/// hashes; we collapse to "is it available?" plus an optional sha256.
pub const CoreMetadata = struct {
    available: bool = false,
    sha256: ?[]const u8 = null,
};

pub const FileKind = enum { wheel, sdist, other };

/// One distribution file for a project (a wheel or an sdist).
pub const FileEntry = struct {
    filename: []const u8,
    url: []const u8,
    hashes: Hashes = .{},
    requires_python: ?[]const u8 = null,
    yanked: bool = false,
    size: ?u64 = null,
    core_metadata: CoreMetadata = .{},

    pub fn kind(self: FileEntry) FileKind {
        if (std.mem.endsWith(u8, self.filename, ".whl")) return .wheel;
        if (std.mem.endsWith(u8, self.filename, ".tar.gz") or
            std.mem.endsWith(u8, self.filename, ".zip")) return .sdist;
        return .other;
    }

    /// URL of the standalone METADATA file (PEP 658), i.e. `<url>.metadata`.
    /// Allocated in `arena`.
    pub fn metadataUrl(self: FileEntry, arena: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}.metadata", .{self.url});
    }
};

/// The parsed per-project index response.
pub const ProjectFiles = struct {
    name: []const u8,
    /// Version strings as advertised by the index (may be empty if the index
    /// omits the "versions" key; ZPM derives versions from filenames then).
    versions: []const []const u8 = &.{},
    files: []const FileEntry,

    /// Iterate only the wheel files.
    pub fn wheels(self: ProjectFiles, arena: std.mem.Allocator) ![]const FileEntry {
        var out: std.ArrayList(FileEntry) = .empty;
        for (self.files) |f| {
            if (f.kind() == .wheel) try out.append(arena, f);
        }
        return out.toOwnedSlice(arena);
    }
};
