//! `zpm add <pkg>...` — for now this resolves nothing; it fetches each named
//! project's PEP 691 page and reports the available wheels. This is the
//! end-to-end network spike (HTTP + TLS + JSON) that later grows into real
//! resolve + lock + sync.

const std = @import("std");
const Context = @import("../context.zig").Context;
const Client = @import("../registry/client.zig").Client;
const requirement = @import("../resolver/requirement.zig");

pub fn run(ctx: *Context, args: []const []const u8) !u8 {
    if (args.len == 0) {
        ctx.ui.fatal("zpm add: expected at least one package name", .{});
        return 2;
    }

    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var client = Client.init(ctx.gpa, ctx.io);
    defer client.deinit();

    for (args) |spec| {
        const req = requirement.parse(arena, spec) catch |err| {
            ctx.ui.fatal("zpm add: invalid requirement '{s}': {s}", .{ spec, @errorName(err) });
            return 2;
        };

        ctx.ui.info("Fetching {s} from {s}", .{ req.name, ctx.registry_url });
        const pf = client.fetchProject(arena, ctx.registry_url, req.name) catch |err| {
            ctx.ui.fatal("zpm add: failed to fetch '{s}': {s}", .{ req.name, @errorName(err) });
            return 1;
        };

        var wheel_count: usize = 0;
        var sdist_count: usize = 0;
        for (pf.files) |f| {
            switch (f.kind()) {
                .wheel => wheel_count += 1,
                .sdist => sdist_count += 1,
                .other => {},
            }
        }

        if (ctx.ui.json) {
            try ctx.ui.print(
                "{{\"name\":\"{s}\",\"versions\":{d},\"wheels\":{d},\"sdists\":{d}}}\n",
                .{ pf.name, pf.versions.len, wheel_count, sdist_count },
            );
        } else {
            ctx.ui.info(
                "  {s}: {d} version(s), {d} wheel(s), {d} sdist(s)",
                .{ pf.name, pf.versions.len, wheel_count, sdist_count },
            );
        }
    }

    return 0;
}
