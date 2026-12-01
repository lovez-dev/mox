//! Backend-pinned integration fixtures with bounded retirement and leak checking.

const std = @import("std");
const options = @import("io_test_options");

pub const io = @import("mox_io");
pub const backend: io.Backend = std.meta.stringToEnum(io.Backend, options.backend).?;
pub const timeout_ns: u64 = 5 * std.time.ns_per_s;

const AllocationError = error{ OutOfMemory, InvalidAlignment, SizeOverflow };

// Adapt the test allocator so Loop backing participates in the runner's leak checks.
fn allocate(_: ?*anyopaque, size: usize, alignment: usize) AllocationError!io.mem.Allocation {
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

/// Explicit backend selection must never fall back, including in optional test runs.
pub fn init(loop: *io.Loop, requested: io.Options) !void {
    if (!try io.probeBackend(backend)) {
        std.debug.print("\nI/O backend {s} unavailable; {s}\n", .{
            @tagName(backend),
            if (options.allow_unavailable) "explicitly skipping" else "strict run failed",
        });
        if (options.allow_unavailable) {
            return error.SkipZigTest;
        }
        return error.BackendUnavailable;
    }

    var config = requested;
    config.backend = backend;
    try loop.init(.{
        .context = null,
        .vtable = &.{ .allocate = allocate, .release = release },
    }, config);
    errdefer loop.deinit() catch @panic("failed to release initialized test Loop");

    const selected = try loop.backendInfo();
    try std.testing.expectEqual(backend, selected.selected);
    try std.testing.expectEqual(null, selected.fallback);
}

/// Caller buffers and producer contexts must outlive this owner-thread cleanup.
pub fn deinit(loop: *io.Loop) void {
    drain(loop) catch |err| {
        std.debug.panic("I/O backend {s} cleanup failed: {s}", .{
            @tagName(backend),
            @errorName(err),
        });
    };
}

fn drain(loop: *io.Loop) !void {
    try loop.shutdown();
    const deadline = loop.now() + timeout_ns;
    var results: [32]io.Completion = undefined;
    while (true) {
        const snapshot = loop.stats();
        if (snapshot.active_operations == 0 and snapshot.active_resources == 0 and
            snapshot.completions_queued == 0 and snapshot.inbox.queued == 0 and
            snapshot.inbox.active_producers == 0)
        {
            break;
        }
        if (loop.now() >= deadline) {
            return error.ShutdownTimeout;
        }
        _ = try loop.poll(&results, .{ .until = deadline });
    }

    try std.testing.expectEqual(@as(usize, 0), loop.stats().timers_active);
    try loop.deinit();
    const memory = loop.stats().memory;
    try std.testing.expectEqual(@as(usize, 0), memory.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), memory.live_reserved_bytes);
    try std.testing.expectEqual(memory.allocations, memory.releases);
}

/// Collect exactly output.len results without assuming a particular completion order.
pub fn gather(loop: *io.Loop, output: []io.Completion) !void {
    const deadline = loop.now() + timeout_ns;
    var count: usize = 0;
    while (count < output.len) {
        if (loop.now() >= deadline) {
            return error.CompletionTimeout;
        }
        count += try loop.poll(output[count..], .{ .until = deadline });
    }
}

pub fn one(loop: *io.Loop) !io.Completion {
    var output: [1]io.Completion = undefined;
    try gather(loop, &output);
    return output[0];
}
