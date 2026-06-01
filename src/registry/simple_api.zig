//! PEP 691 JSON Simple API parsing.
//!
//! Request: GET <index>/<normalized-name>/ with
//!   Accept: application/vnd.pypi.simple.v1+json
//! Response shape:
//!   { "meta": {"api-version": "1.x"},
//!     "name": "<normalized>",
//!     "versions": ["1.0", ...],          (optional)
//!     "files": [ {
//!        "filename": "...", "url": "...",
//!        "hashes": {"sha256": "<hex>"},
//!        "requires-python": "...",        (optional)
//!        "yanked": false | "reason",      (optional)
//!        "size": 12345,                   (optional)
//!        "core-metadata": false | {"sha256": "<hex>"}   (optional)
//!     }, ... ] }
//!
//! Several fields are polymorphic (yanked: bool|string, core-metadata:
//! bool|object), so we parse the dynamic `std.json.Value` tree and project it
//! into our typed models. The major api-version must be 1; a higher major is a
//! hard error (we don't understand the format).
//!
//! All strings in the result are duplicated into `arena`, so the parsed JSON
//! tree can be freed immediately after.

const std = @import("std");
const Allocator = std.mem.Allocator;
const models = @import("models.zig");

pub const accept_header = "application/vnd.pypi.simple.v1+json";

pub const Error = error{
    InvalidJson,
    MissingFiles,
    UnsupportedApiVersion,
    OutOfMemory,
};

pub fn parse(arena: Allocator, body: []const u8) Error!models.ProjectFiles {
    var parsed = std.json.parseFromSlice(std.json.Value, arena, body, .{}) catch
        return error.InvalidJson;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidJson;
    const obj = root.object;

    // Validate meta.api-version major == 1 (default 1.0 when absent).
    if (obj.get("meta")) |meta| {
        if (meta == .object) {
            if (meta.object.get("api-version")) |av| {
                if (av == .string) {
                    const major = majorOf(av.string);
                    if (major != 1) return error.UnsupportedApiVersion;
                }
            }
        }
    }

    const name = try dupStr(arena, getString(obj, "name") orelse "");

    var versions: std.ArrayList([]const u8) = .empty;
    if (obj.get("versions")) |v| {
        if (v == .array) {
            for (v.array.items) |item| {
                if (item == .string) try versions.append(arena, try dupStr(arena, item.string));
            }
        }
    }

    const files_val = obj.get("files") orelse return error.MissingFiles;
    if (files_val != .array) return error.MissingFiles;

    var files: std.ArrayList(models.FileEntry) = .empty;
    for (files_val.array.items) |fv| {
        if (fv != .object) continue;
        const fo = fv.object;
        const filename = getString(fo, "filename") orelse continue;
        const url = getString(fo, "url") orelse continue;

        var entry: models.FileEntry = .{
            .filename = try dupStr(arena, filename),
            .url = try dupStr(arena, url),
        };

        if (fo.get("hashes")) |h| {
            if (h == .object) {
                if (getString(h.object, "sha256")) |s|
                    entry.hashes.sha256 = try dupStr(arena, s);
            }
        }
        if (getString(fo, "requires-python")) |rp|
            entry.requires_python = try dupStr(arena, rp);
        if (fo.get("size")) |sz| {
            if (sz == .integer and sz.integer >= 0) entry.size = @intCast(sz.integer);
        }
        // yanked: bool | string(reason). Presence of a string also means yanked.
        if (fo.get("yanked")) |y| {
            entry.yanked = switch (y) {
                .bool => |b| b,
                .string => true,
                else => false,
            };
        }
        // core-metadata: bool | object{hashes}. PEP 714 key; legacy aliases
        // dist-info-metadata / data-dist-info-metadata also accepted.
        const cm = fo.get("core-metadata") orelse
            fo.get("dist-info-metadata") orelse
            fo.get("data-dist-info-metadata");
        if (cm) |c| {
            switch (c) {
                .bool => |b| entry.core_metadata.available = b,
                .object => |o| {
                    entry.core_metadata.available = true;
                    if (getString(o, "sha256")) |s|
                        entry.core_metadata.sha256 = try dupStr(arena, s);
                },
                else => {},
            }
        }

        try files.append(arena, entry);
    }

    return .{
        .name = name,
        .versions = try versions.toOwnedSlice(arena),
        .files = try files.toOwnedSlice(arena),
    };
}

fn majorOf(api_version: []const u8) u32 {
    const dot = std.mem.indexOfScalar(u8, api_version, '.') orelse api_version.len;
    return std.fmt.parseInt(u32, api_version[0..dot], 10) catch 1;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn dupStr(arena: Allocator, s: []const u8) ![]const u8 {
    return arena.dupe(u8, s);
}

//============================ tests ============================

const testing = std.testing;

const sample =
    \\{
    \\  "meta": {"api-version": "1.1"},
    \\  "name": "requests",
    \\  "versions": ["2.31.0", "2.32.3"],
    \\  "files": [
    \\    {
    \\      "filename": "requests-2.32.3-py3-none-any.whl",
    \\      "url": "https://files.pythonhosted.org/packages/.../requests-2.32.3-py3-none-any.whl",
    \\      "hashes": {"sha256": "70761cfe03c773ceb22aa2f671b4757976145175cdfca038c02654d061d6dcc6"},
    \\      "requires-python": ">=3.8",
    \\      "size": 64928,
    \\      "yanked": false,
    \\      "core-metadata": {"sha256": "deadbeef"}
    \\    },
    \\    {
    \\      "filename": "requests-2.32.3.tar.gz",
    \\      "url": "https://files.pythonhosted.org/packages/.../requests-2.32.3.tar.gz",
    \\      "hashes": {"sha256": "55365417734eb18255590a9ff9eb97e9e1da868d4ccd6402399eaf68af20a760"},
    \\      "yanked": "broken sdist"
    \\    }
    \\  ]
    \\}
;

test "parse PEP 691 sample" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();

    const pf = try parse(arena, sample);
    try testing.expectEqualStrings("requests", pf.name);
    try testing.expectEqual(@as(usize, 2), pf.versions.len);
    try testing.expectEqualStrings("2.32.3", pf.versions[1]);
    try testing.expectEqual(@as(usize, 2), pf.files.len);

    const whl = pf.files[0];
    try testing.expectEqual(models.FileKind.wheel, whl.kind());
    try testing.expectEqualStrings(">=3.8", whl.requires_python.?);
    try testing.expectEqual(@as(u64, 64928), whl.size.?);
    try testing.expect(!whl.yanked);
    try testing.expect(whl.core_metadata.available);
    try testing.expectEqualStrings("deadbeef", whl.core_metadata.sha256.?);
    try testing.expectEqualStrings(
        "70761cfe03c773ceb22aa2f671b4757976145175cdfca038c02654d061d6dcc6",
        whl.hashes.sha256.?,
    );

    const sd = pf.files[1];
    try testing.expectEqual(models.FileKind.sdist, sd.kind());
    try testing.expect(sd.yanked); // string reason => yanked

    const meta_url = try whl.metadataUrl(arena);
    try testing.expect(std.mem.endsWith(u8, meta_url, ".whl.metadata"));
}

test "only wheels filter" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const arena = ta.allocator();
    const pf = try parse(arena, sample);
    const whls = try pf.wheels(arena);
    try testing.expectEqual(@as(usize, 1), whls.len);
}

test "reject unsupported api version" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const body =
        \\{"meta": {"api-version": "2.0"}, "name": "x", "files": []}
    ;
    try testing.expectError(error.UnsupportedApiVersion, parse(ta.allocator(), body));
}

test "missing files is an error" {
    var ta = std.heap.ArenaAllocator.init(testing.allocator);
    defer ta.deinit();
    const body =
        \\{"meta": {"api-version": "1.0"}, "name": "x"}
    ;
    try testing.expectError(error.MissingFiles, parse(ta.allocator(), body));
}
