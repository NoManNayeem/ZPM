//! Live network smoke tests, gated behind `-Dnetwork=true`. These hit the real
//! PyPI to catch index-format drift and to validate the 0.16 std.http.Client /
//! TLS path on each target OS. They are skipped by default.

const std = @import("std");
const build_options = @import("build_options");
const Client = @import("client.zig").Client;

test "live: fetch requests project from PyPI" {
    if (!build_options.network_tests) return error.SkipZigTest;

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var client = Client.init(std.testing.allocator, io);
    defer client.deinit();

    const pf = try client.fetchProject(arena.allocator(), "https://pypi.org/simple", "requests");
    try std.testing.expectEqualStrings("requests", pf.name);
    try std.testing.expect(pf.files.len > 0);

    // There must be at least one pure-python wheel for requests.
    var found_wheel = false;
    for (pf.files) |f| {
        if (f.kind() == .wheel and f.hashes.sha256 != null) found_wheel = true;
    }
    try std.testing.expect(found_wheel);
}
