const std = @import("std");

const test_sources = [_][]const u8{
    "src/root.zig",
    "src/backend.zig",
    "src/buffer_pool.zig",
    "src/bounded_queue.zig",
    "src/runtime.zig",
    "src/io_runtime.zig",
    "src/scheduler.zig",
    "src/clock.zig",
    "src/tcp.zig",
    "src/timer_wheel.zig",
    "src/instance_id.zig",
    "src/udp.zig",
    "src/operation.zig",
    "src/backends/linux_tcp.zig",
    "src/native_linux.zig",
    "src/native_uring.zig",
    "src/native_bsd.zig",
    "src/native.zig",
    "src/windows_loop.zig",
    "src/backends/bsd_abi.zig",
    "src/backends/bsd_tcp.zig",
    "src/backends/epoll.zig",
    "src/backends/iocp.zig",
    "src/backends/kqueue.zig",
    "src/backends/linux_abi.zig",
    "src/backends/uring_abi.zig",
    "src/backends/io_uring.zig",
    "src/backends/windows_abi.zig",
    "src/backends/windows_tcp.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const uses_bsd_libc = switch (target.result.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos, .maccatalyst, .freebsd, .openbsd, .netbsd, .dragonfly => true,
        else => false,
    };

    const mox = b.addModule("mox", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = uses_bsd_libc,
    });

    const library = b.addLibrary(.{
        .name = "mox",
        .root_module = mox,
        .linkage = .static,
    });
    b.installArtifact(library);

    const test_step = b.step("test", "Run all unit tests");

    const test_compile_step = b.step(
        "test-compile",
        "Compile all unit tests without running them; suitable for cross targets",
    );
    for (test_sources, 0..) |source, index| {
        const test_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = target,
            .optimize = optimize,
            .link_libc = uses_bsd_libc,
        });
        const unit_tests = b.addTest(.{
            .name = b.fmt("mox-tests-{d}", .{index}),
            .root_module = test_module,
        });

        test_compile_step.dependOn(&unit_tests.step);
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
    const echo_module = b.createModule(.{
        .root_source_file = b.path("bench/echo.zig"),
        .target = target,
        .optimize = optimize,
    });
    echo_module.addImport("mox", mox);
    const echo_server = b.addExecutable(.{
        .name = "mox-echo",
        .root_module = echo_module,
    });
    const echo_step = b.step("echo-server", "Build the native TCP echo benchmark server");
    echo_step.dependOn(&echo_server.step);
}
