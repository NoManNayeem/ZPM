//! HTTP client wrapper around `std.http.Client` (Zig 0.16, Io-based).
//!
//! Provides the two operations ZPM needs against a package index:
//!   - `fetchProject`: GET the PEP 691 JSON Simple API page for a project.
//!   - `download`: stream a file (wheel/sdist/metadata) into memory.
//!
//! A single `std.http.Client` is shared (connection pool + keep-alive). TLS and
//! OS root-CA validation come from the stdlib — nothing vendored. Retry/backoff
//! and conditional GETs are layered here (stdlib provides neither); for the MVP
//! we implement a simple bounded retry and leave ETag caching to the cache
//! layer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const simple_api = @import("simple_api.zig");
const models = @import("models.zig");

pub const Error = error{
    HttpRequestFailed,
    HttpStatusError,
    BodyTooLarge,
    OutOfMemory,
} || simple_api.Error;

/// Default cap on an in-memory download (project pages and metadata are small;
/// wheels are streamed to disk by the cache layer, not through here).
pub const default_max_body = 64 * 1024 * 1024;

pub const Client = struct {
    gpa: Allocator,
    io: std.Io,
    http: std.http.Client,
    max_retries: u8 = 3,

    pub fn init(gpa: Allocator, io: std.Io) Client {
        return .{
            .gpa = gpa,
            .io = io,
            .http = .{ .allocator = gpa, .io = io },
        };
    }

    pub fn deinit(self: *Client) void {
        self.http.deinit();
    }

    /// GET `url` into a freshly-allocated buffer (owned by `arena`). Extra
    /// request headers may be supplied (e.g. the PEP 691 Accept header).
    pub fn get(
        self: *Client,
        arena: Allocator,
        url: []const u8,
        extra_headers: []const std.http.Header,
        max_body: usize,
    ) Error![]u8 {
        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            const result = self.getOnce(arena, url, extra_headers, max_body);
            if (result) |bytes| {
                return bytes;
            } else |err| {
                // Retry only transient transport failures, not status/parse.
                if (err == error.HttpRequestFailed and attempt + 1 < self.max_retries) continue;
                return err;
            }
        }
    }

    fn getOnce(
        self: *Client,
        arena: Allocator,
        url: []const u8,
        extra_headers: []const std.http.Header,
        max_body: usize,
    ) Error![]u8 {
        var body: std.Io.Writer.Allocating = .init(arena);
        // Cap the body by checking length after the fact; the Allocating writer
        // grows as needed. (A hard streaming cap can be added later.)
        const res = self.http.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .extra_headers = extra_headers,
            .response_writer = &body.writer,
            .keep_alive = true,
        }) catch {
            return error.HttpRequestFailed;
        };

        if (@intFromEnum(res.status) < 200 or @intFromEnum(res.status) >= 300) {
            return error.HttpStatusError;
        }
        const written = body.written();
        if (written.len > max_body) return error.BodyTooLarge;
        return written;
    }

    /// Fetch + parse a project's PEP 691 JSON page. `index_url` is the base
    /// (e.g. https://pypi.org/simple); `name` must already be PEP 503
    /// normalized.
    pub fn fetchProject(
        self: *Client,
        arena: Allocator,
        index_url: []const u8,
        name: []const u8,
    ) Error!models.ProjectFiles {
        const url = try std.fmt.allocPrint(arena, "{s}/{s}/", .{ index_url, name });
        const headers = [_]std.http.Header{
            .{ .name = "Accept", .value = simple_api.accept_header },
        };
        const body = try self.get(arena, url, &headers, default_max_body);
        return simple_api.parse(arena, body);
    }
};
