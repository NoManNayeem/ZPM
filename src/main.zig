//! ZPM — Zig Python Manager. Entry point.
//!
//! Zig 0.16 hands `main` a `std.process.Init` containing the process-wide
//! `Io` instance (an `Io.Threaded` set up by the runtime), a GPA, an arena,
//! and the parsed environment. We bundle those into a `Context` and dispatch
//! to a command. The `Io`-passing convention is core: every function that
//! touches the network, filesystem, or threads receives `io` via `Context`.

const std = @import("std");
const Context = @import("context.zig").Context;
const dispatch = @import("cli/dispatch.zig");

pub const version = "0.1.0";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var ctx = Context.init(.{
        .io = init.io,
        .gpa = init.gpa,
        .arena = init.arena.allocator(),
        .environ = init.minimal.environ,
    });
    defer ctx.deinit();

    return dispatch.run(&ctx, args);
}

test {
    // Pull every module into the test binary so `zig build test` covers them.
    _ = @import("context.zig");
    _ = @import("cli/args.zig");
    _ = @import("cli/dispatch.zig");
    _ = @import("cli/ui.zig");
    _ = @import("resolver/version.zig");
    _ = @import("resolver/version_set.zig");
    _ = @import("resolver/marker.zig");
    _ = @import("resolver/requirement.zig");
    _ = @import("registry/models.zig");
    _ = @import("registry/simple_api.zig");
    _ = @import("registry/client.zig");
    _ = @import("resolver/term.zig");
    _ = @import("resolver/pubgrub.zig");
    _ = @import("resolver/registry_ids.zig");
    _ = @import("resolver/fork.zig");
    _ = @import("util/paths.zig");
    _ = @import("cache/hash.zig");
    _ = @import("cache/manager.zig");
    _ = @import("wheel/filename.zig");
    _ = @import("wheel/tags.zig");
    _ = @import("wheel/install.zig");
    _ = @import("venv/create.zig");
    _ = @import("sdist/build.zig");
    _ = @import("python/discover.zig");
    _ = @import("wheel/metadata.zig");
    _ = @import("resolver/provider.zig");
    _ = @import("toml/toml.zig");
    _ = @import("lockfile/lockfile.zig");
    _ = @import("project/project.zig");
    _ = @import("commands/common.zig");
    _ = @import("commands/add.zig");
    _ = @import("commands/init.zig");
    _ = @import("commands/lock.zig");
    _ = @import("commands/sync.zig");
    _ = @import("commands/remove.zig");
}
