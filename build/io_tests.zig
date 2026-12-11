//! Explicit native backend integration tests shared by local and CI entry points.

const std = @import("std");

const Backend = enum { epoll, uring, iocp, kqueue };

pub fn add(
    b: *std.Build,
    io: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    check: *std.Build.Step,
    test_step: *std.Build.Step,
) void {
    const selected = b.option(
        Backend,
        "io-backend",
        "Native backend for I/O integration tests",
    ) orelse
        switch (target.result.os.tag) {
            .windows => Backend.iocp,
            .macos, .freebsd => Backend.kqueue,
            else => Backend.epoll,
        };
    const allow_unavailable = b.option(
        bool,
        "io-allow-unavailable",
        "Explicitly skip unavailable I/O backends instead of failing (default: false)",
    ) orelse false;
    const filter = b.option([]const u8, "io-test-filter", "Run I/O tests matching this substring");
    const options = b.addOptions();
    options.addOption([]const u8, "backend", @tagName(selected));
    options.addOption(bool, "allow_unavailable", allow_unavailable);

    const module = b.createModule(.{
        .root_source_file = b.path("tests/io/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "mox_io", .module = io }},
    });
    module.addOptions("io_test_options", options);
    const filters: []const []const u8 = if (filter) |value| &.{value} else &.{};
    const name = b.fmt("mox-io-contracts-{s}", .{@tagName(selected)});
    const tests = b.addTest(.{ .name = name, .root_module = module, .filters = filters });
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;

    test_step.dependOn(&run.step);
    b.step("test-io", "Run real I/O contracts with an explicit native backend").dependOn(&run.step);
    check.dependOn(&b.addTest(.{
        .name = b.fmt("check-{s}", .{name}),
        .root_module = module,
    }).step);
}
