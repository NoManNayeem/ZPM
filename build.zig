const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Optional features toggled at build time.
    const network_tests = b.option(
        bool,
        "network",
        "Enable tests that hit the real PyPI (default: false)",
    ) orelse false;

    const build_options = b.addOptions();
    build_options.addOption(bool, "network_tests", network_tests);

    // The whole CLI lives in a single module rooted at src/main.zig. Submodules
    // under src/ are pulled in via relative @import, so they share this module.
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addOptions("build_options", build_options);

    const exe = b.addExecutable(.{
        .name = "zpm",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    // `zig build run [-- args...]`
    const run_step = b.step("run", "Run zpm");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    run_step.dependOn(&run_cmd.step);

    // `zig build test` — runs every `test {}` block reachable from src/main.zig.
    const exe_tests = b.addTest(.{ .root_module = exe_mod });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);

    // `zig build bench` — a ReleaseFast build of the CLI for benchmarking vs uv/pip.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    bench_mod.addOptions("build_options", build_options);
    const bench_exe = b.addExecutable(.{ .name = "zpm-bench", .root_module = bench_mod });
    const bench_step = b.step("bench", "Build a ReleaseFast zpm for benchmarking");
    const install_bench = b.addInstallArtifact(bench_exe, .{});
    bench_step.dependOn(&install_bench.step);
}
