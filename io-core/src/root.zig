//! Mox is a cross-platform systems I/O library.

const buffer_pool = @import("buffer_pool.zig");
const bounded_queue = @import("bounded_queue.zig");
const timer_wheel = @import("timer_wheel.zig");
const runtime = @import("runtime.zig");
const udp = @import("udp.zig");
const tcp = @import("tcp.zig");
const backend_selection = @import("backend.zig");
const iocp = @import("backends/iocp.zig");
const kqueue = @import("backends/kqueue.zig");
const epoll = @import("backends/epoll.zig");
pub const native = @import("native.zig");

/// Selects a native backend identity and reports its implemented capabilities.
pub const backend = backend_selection;

/// Native poller primitives; raw OS handles and operation lifetimes remain caller-owned.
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
