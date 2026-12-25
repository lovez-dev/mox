//! Mox is a cross-platform systems I/O library.

const buffer_pool = @import("buffer_pool.zig");
const bounded_queue = @import("bounded_queue.zig");
const timer_wheel = @import("timer_wheel.zig");
const runtime = @import("runtime.zig");
const udp = @import("udp.zig");
const tcp = @import("tcp.zig");
const backend_selection = @import("backend.zig");
pub const native = @import("native.zig");

/// Selects a native backend identity and reports its implemented capabilities.
pub const backend = backend_selection;

/// Platform-specific pollers, event buffers, registration options and errors.
/// Pollers do not own registered handles or the storage backing submitted operations.
pub const epoll = @import("backends/epoll.zig");
pub const iocp = @import("backends/iocp.zig");
pub const kqueue = @import("backends/kqueue.zig");
pub const EpollPoller = epoll.Poller;
pub const IocpPoller = iocp.Poller;
pub const KqueuePoller = kqueue.Poller;

/// Bounded native TCP loop using Linux io_uring, Windows IOCP or BSD kqueue.
pub const NativeLoop = native.Loop;

/// Fixed-capacity reusable byte storage for I/O operations.
pub const BufferPool = buffer_pool.BufferPool;

/// Explicit runtime capacity and lifecycle control plane.
pub const Runtime = runtime.Runtime;

/// Native TCP, per-operation deadlines and a bounded cooperative ready queue.
pub const IoRuntime = @import("io_runtime.zig").IoRuntime;

/// Standalone single-owner cooperative task queue; creates no worker threads.
pub const Scheduler = @import("scheduler.zig").Scheduler;

/// Explicit monotonic nanosecond clock, with injectable context for deterministic tests.
pub const Clock = @import("clock.zig").Clock;

/// Explicit TCP transport facade over a caller-owned `std.Io` provider.
pub const Address = tcp.Address;
pub const TcpListener = tcp.TcpListener;
pub const TcpStream = tcp.TcpStream;
pub const ListenOptions = tcp.ListenOptions;
pub const ConnectOptions = tcp.ConnectOptions;
pub const ShutdownHow = tcp.ShutdownHow;

/// Explicit UDP datagram facade over a caller-owned `std.Io` provider.
pub const UdpSocket = udp.UdpSocket;
pub const Datagram = udp.Datagram;
pub const UdpBindOptions = udp.BindOptions;
pub const parseUdpAddress = udp.parseAddress;

/// Construct a bounded, thread-safe multi-producer multi-consumer queue.
pub fn BoundedQueue(comptime T: type) type {
    return bounded_queue.BoundedQueue(T);
}

/// Event-loop-owned monotonic deadline scheduler.
pub const DeadlineQueue = timer_wheel.TimerWheel;

/// Stable identity for scheduling and cancelling one pending deadline.
pub const TimerId = timer_wheel.TimerId;

/// Completion record returned when one or more deadlines expire.
pub const Expiration = timer_wheel.Expiration;

test "public root exposes bounded resources and native poller selection" {
    try @import("std").testing.expect(@hasDecl(backend, "choose"));
    try @import("std").testing.expect(@hasDecl(@This(), "EpollPoller"));
    try @import("std").testing.expect(@hasDecl(@This(), "IocpPoller"));
    try @import("std").testing.expect(@hasDecl(@This(), "KqueuePoller"));
    try @import("std").testing.expect(@hasDecl(@This(), "NativeLoop"));
    try @import("std").testing.expect(@hasDecl(native, "Loop"));
}

test "public pollers accept caller-owned event buffers and report wakes" {
    const std = @import("std");
    const mox = @This();
    if (comptime mox.iocp.supported) {
        const options: mox.iocp.Options = .{};
        var poller = try mox.IocpPoller.init(options);
        defer poller.deinit();
        var events: [1]mox.iocp.Completion = undefined;
        try poller.postWake(42);
        try std.testing.expectEqual(1, try poller.poll(std.time.ns_per_s, &events));
        try std.testing.expect(events[0].isWake());
        try std.testing.expectEqual(42, events[0].key);
    } else if (comptime mox.epoll.is_supported) {
        var poller = try mox.EpollPoller.init(std.testing.allocator, 1);
        defer poller.deinit();
        var events: [1]mox.epoll.Event = undefined;
        try poller.wake();
        const ready = try poller.poll(std.time.ns_per_s, &events);
        try std.testing.expectEqual(1, ready.len);
        try std.testing.expect(ready[0].wakeup);
    } else if (comptime mox.kqueue.is_supported) {
        var poller = try mox.KqueuePoller.init(std.testing.allocator, 1);
        defer poller.deinit();
        var events: [1]mox.kqueue.Event = undefined;
        try poller.wake();
        try std.testing.expectEqual(1, try poller.poll(std.time.ns_per_s, &events));
        try std.testing.expect(events[0].wakeup);
    } else return error.SkipZigTest;
}

test "stopped runtime retains caller-owned sockets until explicit close" {
    const std = @import("std");
    if (!native.is_supported) return error.SkipZigTest;
    var owner = try IoRuntime.init(std.testing.allocator, .{
        .io = .{ .max_sockets = 2, .max_operations = 2, .event_batch = 128 },
        .ready_capacity = 1,
    });
    defer owner.deinit() catch unreachable;
    const address = try native.Address.parse("127.0.0.1", 0);
    {
        const listener = try owner.listen(address, .{});
        defer owner.close(listener) catch unreachable;
        try owner.beginShutdown();
        try std.testing.expectEqual(IoRuntime.State.stopped, owner.state());
        try std.testing.expectError(error.Closed, owner.listen(address, .{}));
        try std.testing.expectError(error.OpenSockets, owner.deinit());
        try std.testing.expectEqual(IoRuntime.State.stopped, owner.state());
        _ = try owner.localAddress(listener);
    }
    try owner.deinit();
    try std.testing.expectEqual(IoRuntime.State.deinitialized, owner.state());
}
