const std = @import("std");

const test_sources = [_][]const u8{
    "src/root.zig",
    "src/backend.zig",
    "src/buffer_pool.zig",
    "src/bounded_queue.zig",
    "src/runtime.zig",
    "src/tcp.zig",
    "src/timer_wheel.zig",
    "src/instance_id.zig",
    "src/udp.zig",
    "src/operation.zig",
    "src/backends/linux_tcp.zig",
    "src/native.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mox = b.addModule("mox", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const library = b.addLibrary(.{
        .name = "mox",
        .root_module = mox,
        .linkage = .static,
    });
    b.installArtifact(library);

    const test_step = b.step("test", "Run all unit tests");
    for (test_sources, 0..) |source, index| {
        const test_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = target,
            .optimize = optimize,
        });
        const unit_tests = b.addTest(.{
            .name = b.fmt("mox-tests-{d}", .{index}),
            .root_module = test_module,
        });
        const run_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_tests.step);
    }
    const benchmark_module = b.createModule(.{
        .root_source_file = b.path("bench/core.zig"),
        .target = target,
        .optimize = optimize,
    });
    benchmark_module.addImport("mox", mox);
    const benchmark = b.addExecutable(.{
        .name = "mox-core-bench",
        .root_module = benchmark_module,
    });
    const run_benchmark = b.addRunArtifact(benchmark);
    const benchmark_step = b.step("bench", "Run bounded core microbenchmarks");
    benchmark_step.dependOn(&run_benchmark.step);
}
