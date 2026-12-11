//! Runtime admission exercised against a real backend during native startup.

const std = @import("std");
const io = @import("mox_io");
const options = @import("io_test_options");
const support = @import("support.zig");

const AllocationError = error{ OutOfMemory, InvalidAlignment, SizeOverflow };

const Fixture = struct {
    runtime: *io.Runtime,
    pause_next: std.atomic.Value(bool) = .init(false),
    initializing: std.Thread.ResetEvent = .{},
    shutdown_returned: std.Thread.ResetEvent = .{},

    fn allocate(
        context: ?*anyopaque,
        size: usize,
        alignment: usize,
    ) AllocationError!io.mem.Allocation {
        const self: *Fixture = @ptrCast(@alignCast(context.?));
        if (self.pause_next.swap(false, .acq_rel)) {
            // Hold the worker before native initialization until shutdown returns.
            self.initializing.set();
            self.shutdown_returned.timedWait(support.timeout_ns) catch return error.OutOfMemory;
        }

        const bytes = std.testing.allocator.rawAlloc(
            size,
            std.mem.Alignment.fromByteUnits(alignment),
            @returnAddress(),
        ) orelse return error.OutOfMemory;
        return .{ .bytes = bytes[0..size], .requested = size, .alignment = alignment };
    }

    fn release(_: ?*anyopaque, allocation: io.mem.Allocation) void {
        std.testing.allocator.rawFree(
            allocation.bytes,
            std.mem.Alignment.fromByteUnits(allocation.alignment),
            @returnAddress(),
        );
    }

    fn shutdownDuringStart(self: *Fixture) void {
        self.initializing.timedWait(support.timeout_ns) catch return;
        self.runtime.shutdown();
        self.shutdown_returned.set();
    }

    fn ignoreTask(_: ?*anyopaque, _: *io.Runtime.Worker) void {}

    fn complete(_: ?*anyopaque, _: *io.Runtime.Worker, _: []const io.Completion) void {}
};

test "runtime rejects posts when shutdown returns during native startup" {
    if (!try io.probeBackend(support.backend)) {
        return if (options.allow_unavailable) error.SkipZigTest else error.BackendUnavailable;
    }

    var runtime: io.Runtime = undefined;
    var fixture: Fixture = .{ .runtime = &runtime };
    const allocator: io.mem.Allocator = .{
        .context = &fixture,
        .vtable = &.{ .allocate = Fixture.allocate, .release = Fixture.release },
    };
    try runtime.init(allocator, .{
        .threads = 1,
        .loop = .{ .backend = support.backend, .operations = 8, .resources = 2 },
    });
    defer runtime.deinit() catch @panic("failed to release test Runtime");

    fixture.pause_next.store(true, .release);
    const shutdown = try std.Thread.spawn(.{}, Fixture.shutdownDuringStart, .{&fixture});
    const started = runtime.start(.{ .complete = Fixture.complete });
    shutdown.join();
    try started;

    const task: io.Runtime.Task = .{ .run = Fixture.ignoreTask };
    const posted = runtime.post(task);
    const posted_to = runtime.postTo(0, task);
    // Keep cleanup possible even if startup reopened admission.
    runtime.shutdown();
    try runtime.join();

    try std.testing.expect(fixture.shutdown_returned.isSet());
    try std.testing.expectError(error.Closing, posted);
    try std.testing.expectError(error.Closing, posted_to);
}
