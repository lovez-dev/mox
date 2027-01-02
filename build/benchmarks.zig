//! Benchmarks share the mox module and the selected target and optimization mode.

const std = @import("std");
const Build = std.Build;

pub fn addSteps(
    b: *Build,
    mox: *Build.Module,
    target: Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    const load = program(b, mox, target, optimize, "mox-load", "load.zig", null);
    const run_load = b.addRunArtifact(load);
    run_load.has_side_effects = true;
    run_load.addPassthruArgs();
    const load_step = b.step("bench-load", "Run the loopback HTTP load benchmark");
    load_step.dependOn(&run_load.step);

    const check = b.step("bench-check", "Compile all benchmark programs");
    const install = b.step("bench-build", "Install the microbenchmark runner for the target");
    const all = b.step("bench-all", "Run all benchmarks in sequence");
    const bench = b.step("bench", "Run zlap microbenchmarks");
    const alias = b.step("bench-micro", "Alias for bench");
    alias.dependOn(bench);
    check.dependOn(&load.step);

    const load_tests = b.addTest(.{ .name = "mox-load-tests", .root_module = load.root_module });
    const run_load_tests = b.addRunArtifact(load_tests);
    run_load_tests.has_side_effects = true;
    const test_load = b.step("bench-test", "Test load benchmark parsing, deadlines and measurements");
    test_load.dependOn(&run_load_tests.step);
    check.dependOn(&load_tests.step);

    // The package build creates these aggregate steps before adding benchmark steps.
    for ([_][]const u8{ "check", "test-compile" }) |name| {
        b.top_level_steps.get(name).?.step.dependOn(&load_tests.step);
    }
    b.top_level_steps.get("test").?.step.dependOn(test_load);

    if (!(b.option(bool, "bench", "Enable zlap microbenchmarks") orelse false)) {
        const disabled = b.addFail("Enable microbenchmarks with -Dbench=true");
        for ([_]*Build.Step{ bench, install, all }) |step| step.dependOn(&disabled.step);
        return;
    }

    const zlap = b.dependency("zlap", .{
        .target = target,
        .optimize = optimize,
    });
    const micro = program(b, mox, target, optimize, "mox-bench", "main.zig", zlap.module("zlap"));
    check.dependOn(&micro.step);
    install.dependOn(&b.addInstallArtifact(micro, .{}).step);

    const run_micro = b.addRunArtifact(micro);
    run_micro.addPassthruArgs();
    run_micro.has_side_effects = true;
    bench.dependOn(&run_micro.step);
    // Run the suites in sequence so the loopback load does not skew the microbenchmarks.
    const run_after = b.addRunArtifact(load);
    run_after.has_side_effects = true;
    run_after.step.dependOn(&run_micro.step);
    all.dependOn(&run_after.step);
}

fn program(
    b: *Build,
    mox: *Build.Module,
    target: Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    path: []const u8,
    zlap: ?*Build.Module,
) *Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("benchmarks/{s}", .{path})),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("mox", mox);
    if (zlap) |import| module.addImport("zlap", import);
    return b.addExecutable(.{ .name = name, .root_module = module });
}
