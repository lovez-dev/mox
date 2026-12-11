//! Linux edge-triggered readiness polling without socket or runtime policy.
//!
//! One owner serializes all methods except wake(), which is safe from other threads.
//! Join every wake caller before deinit(). A live poller owns its epoll/eventfd handles
//! and event allocation; never copy it. Registered descriptors remain caller-owned.
//! Unregister before closing/reusing a descriptor, including duplicated descriptors
//! sharing an open file description. No registration changes O_NONBLOCK for the user.
//!
//! Use nonblocking descriptors and drain every reported direction until WouldBlock,
//! EOF, or an error. Readiness is advisory. If a fairness budget stops draining early,
//! retain local runnable state: another edge is not guaranteed. Enable writable
//! interest only while output is pending. HUP/RDHUP can accompany unread data;
//! inspect the actual I/O result, and query SO_ERROR for socket error details.
//!
//! Tokens are opaque u64 values, never dereferenced. Include a generation when
//! recycling application state: unregister/modify cannot retract returned events.
//! maxInt(u64) is reserved for the internal wake source. Wake notifications coalesce;
//! they signal that the caller should check its own synchronized command queue.
//!
//! Initialization allocates a fixed event batch; all subsequent methods allocate no
//! user-space memory. Capacity limits a poll batch, not the kernel registration count.
//! The kernel may allocate when registering descriptors. OS calls use linux_abi.zig.

const std = @import("std");
const builtin = @import("builtin");

pub const is_supported = builtin.os.tag == .linux;
pub const wake_token = std.math.maxInt(u64);

pub const Interest = struct {
    readable: bool = false,
    writable: bool = false,
    priority: bool = false,
    edge_triggered: bool = true,
};

pub const Event = struct {
    token: u64,
    readable: bool = false,
    writable: bool = false,
    priority: bool = false,
    /// EPOLLERR; obtain the actual error from the descriptor-specific API.
    failed: bool = false,
    /// EPOLLHUP; does not imply that all buffered input has been consumed.
    hangup: bool = false,
    /// EPOLLRDHUP; the peer closed its sending half of a stream.
    read_closed: bool = false,
    /// Internal wake event. Its token is wake_token, not an application token.
    wakeup: bool = false,
};

pub const Error = error{
    Unsupported,
    InvalidCapacity,
    InvalidDescriptor,
    InvalidInterest,
    InvalidArgument,
    ReservedToken,
    AlreadyRegistered,
    NotRegistered,
    EmptyOutput,
    AccessDenied,
    ResourceLimit,
    SystemResources,
    ClockUnavailable,
    Closed,
    Unexpected,
};

pub const InitError = Error || std.mem.Allocator.Error;
pub const Poller = if (is_supported) NativePoller else Unsupported;
pub const Epoll = Poller;

/// The same API remains available without evaluating any Linux declarations.
pub const Unsupported = struct {
    pub fn init(_: std.mem.Allocator, _: usize) InitError!Unsupported {
        return error.Unsupported;
    }

    pub fn deinit(_: *Unsupported) void {}

    pub fn register(_: *Unsupported, _: i32, _: u64, _: Interest) Error!void {
        return error.Unsupported;
    }

    pub fn modify(_: *Unsupported, _: i32, _: u64, _: Interest) Error!void {
        return error.Unsupported;
    }

    pub fn unregister(_: *Unsupported, _: i32) Error!void {
        return error.Unsupported;
    }

    pub fn wake(_: *const Unsupported) Error!void {
        return error.Unsupported;
    }

    pub fn poll(_: *Unsupported, _: ?u64, _: []Event) Error![]Event {
        return error.Unsupported;
    }
};

// The whole native type is conditional, including its imports and field types.
const NativePoller = if (is_supported) struct {
    const Self = @This();
    const abi = @import("linux_abi.zig");

    allocator: std.mem.Allocator,
    events: abi.PollBatch,
    epoll_fd: i32,
    wake_fd: i32,

    /// Capacity is 1..maxInt(i32) events. Failure releases all acquired resources.
    pub fn init(allocator: std.mem.Allocator, capacity: usize) InitError!Self {
        if (capacity == 0 or capacity > std.math.maxInt(i32)) {
            return error.InvalidCapacity;
        }
        var events = try abi.PollBatch.init(allocator, capacity);
        errdefer events.deinit(allocator);

        const epoll_fd = try createEpoll();
        errdefer closeOwned(epoll_fd);
        const wake_fd = try createEventFd();
        errdefer closeOwned(wake_fd);

        try control(epoll_fd, .add, wake_fd, wake_token, .{ .readable = true });

        return .{
            .allocator = allocator,
            .events = events,
            .epoll_fd = epoll_fd,
            .wake_fd = wake_fd,
        };
    }

    /// Idempotent. Does not close registered user descriptors. No concurrent calls.
    pub fn deinit(self: *Self) void {
        if (self.epoll_fd == -1) {
            return;
        }
        closeOwned(self.epoll_fd);
        closeOwned(self.wake_fd);
        self.events.deinit(self.allocator);
        self.epoll_fd = -1;
        self.wake_fd = -1;
    }

    /// Borrows fd until unregister or deinit. fd must already be nonblocking.
    /// ERR/HUP/RDHUP are observed in addition to the requested directions.
    pub fn register(self: *Self, fd: i32, token: u64, interest: Interest) Error!void {
        try self.update(.add, fd, token, interest);
    }

    /// Replaces token and interests atomically in the kernel; no one-shot rearming.
    pub fn modify(self: *Self, fd: i32, token: u64, interest: Interest) Error!void {
        try self.update(.modify, fd, token, interest);
    }

    /// Missing registrations return NotRegistered. Returned events remain valid.
    pub fn unregister(self: *Self, fd: i32) Error!void {
        try self.validateFd(fd);
        try control(self.epoll_fd, .delete, fd, 0, .{});
    }

    /// Thread-safe while the instance remains alive. Queue commands before waking.
    /// eventfd counts coalesce; saturation is already readable and counts as success.
    /// This wake call alone does not synchronize access to an application command queue.
    pub fn wake(self: *const Self) Error!void {
        if (self.epoll_fd == -1) {
            return error.Closed;
        }
        const increment: u64 = 1;
        while (true) {
            const result = abi.writeFd(self.wake_fd, std.mem.asBytes(&increment)) catch |err| {
                switch (err) {
                    error.Interrupted => continue,
                    error.WouldBlock => return,
                    else => return mapError(err),
                }
            };
            if (result != @sizeOf(u64)) {
                return error.Unexpected;
            }
            return;
        }
    }

    /// null waits indefinitely; zero probes without blocking; other values are ns.
    /// Positive waits round upward to milliseconds. EINTR retries preserve the
    /// monotonic deadline; very long waits are split into maxInt(i32)-ms waits.
    /// Scheduling can delay return past the deadline. Returns an initialized prefix
    /// of output, bounded by both output.len and capacity; no events are discarded
    /// for a smaller output. Empty output is invalid. The output belongs to the
    /// caller and survives subsequent polls. Output is unspecified on error.
    /// A wake produces a normal Event with wakeup=true and is consumed internally.
    pub fn poll(self: *Self, timeout_ns: ?u64, output: []Event) Error![]Event {
        if (self.epoll_fd == -1) {
            return error.Closed;
        }
        if (output.len == 0) {
            return error.EmptyOutput;
        }
        const limit = @min(self.events.capacity(), output.len);
        const deadline: ?u128 = if (timeout_ns) |duration|
            if (duration == 0) null else try monotonicNs() + duration
        else
            null;

        while (true) {
            const timeout_ms: i32 = if (deadline) |end|
                remainingMillis(end, try monotonicNs())
            else if (timeout_ns != null)
                0
            else
                -1;
            const result = self.events.wait(self.epoll_fd, limit, timeout_ms) catch |err| {
                if (err == error.Interrupted) {
                    if (deadline) |end| {
                        if (try monotonicNs() >= end) {
                            return output[0..0];
                        }
                    }
                    continue;
                }
                return mapError(err);
            };
            // A clamped wait may finish before a very distant deadline.
            if (result == 0) {
                if (deadline) |end| {
                    if (try monotonicNs() < end) {
                        continue;
                    }
                }
                return output[0..0];
            }

            for (output[0..result], 0..) |*event, index| {
                const native = self.events.event(index);
                event.* = .{
                    .token = native.token,
                    .readable = native.readable,
                    .writable = native.writable,
                    .priority = native.priority,
                    .failed = native.failed,
                    .hangup = native.hangup,
                    .read_closed = native.read_closed,
                    .wakeup = native.token == wake_token,
                };
                if (event.wakeup) {
                    try self.consumeWake();
                }
            }
            return output[0..result];
        }
    }

    fn validateFd(self: *const Self, fd: i32) Error!void {
        if (self.epoll_fd == -1) {
            return error.Closed;
        }
        if (fd < 0 or fd == self.epoll_fd or fd == self.wake_fd) {
            return error.InvalidDescriptor;
        }
    }

    fn update(self: *Self, op: abi.Control, fd: i32, token: u64, interest: Interest) Error!void {
        try self.validateFd(fd);
        if (token == wake_token) {
            return error.ReservedToken;
        }
        if (!interest.readable and !interest.writable and !interest.priority) {
            return error.InvalidInterest;
        }
        try control(self.epoll_fd, op, fd, token, interest);
    }

    fn consumeWake(self: *Self) Error!void {
        var count: u64 = undefined;
        while (true) {
            const result = abi.readFd(self.wake_fd, std.mem.asBytes(&count)) catch |err| {
                switch (err) {
                    error.Interrupted => continue,
                    error.WouldBlock => return,
                    else => return mapError(err),
                }
            };
            if (result != @sizeOf(u64)) {
                return error.Unexpected;
            }
            // One non-semaphore read clears the count. Concurrent producers must not
            // keep this loop busy and starve other descriptors.
            return;
        }
    }

    fn createEpoll() Error!i32 {
        while (true) {
            return abi.createEpoll() catch |err| {
                if (err == error.Interrupted) {
                    continue;
                }
                return mapError(err);
            };
        }
    }

    fn createEventFd() Error!i32 {
        while (true) {
            return abi.createEventFd() catch |err| {
                if (err == error.Interrupted) {
                    continue;
                }
                return mapError(err);
            };
        }
    }

    fn control(epoll_fd: i32, op: abi.Control, fd: i32, token: u64, interest: Interest) Error!void {
        while (true) {
            abi.controlEpoll(epoll_fd, op, fd, token, .{
                .readable = interest.readable,
                .writable = interest.writable,
                .priority = interest.priority,
                .edge_triggered = interest.edge_triggered,
            }) catch |err| {
                if (err == error.Interrupted) {
                    continue;
                }
                return mapError(err);
            };
            return;
        }
    }

    fn closeOwned(fd: i32) void {
        // Linux releases the descriptor even on EINTR; retry could close a reused fd.
        abi.closeDiscard(fd);
    }

    fn monotonicNs() Error!u128 {
        while (true) {
            return abi.monotonicNs() catch |err| {
                if (err == error.Interrupted) {
                    continue;
                }
                return error.ClockUnavailable;
            };
        }
    }

    fn remainingMillis(deadline_ns: u128, now_ns: u128) i32 {
        const remaining_ns = deadline_ns -| now_ns;
        const milliseconds = (remaining_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        return @intCast(@min(milliseconds, std.math.maxInt(i32)));
    }

    fn mapError(err: abi.PollError) Error {
        // EINTR is retried at each call site; EAGAIN is success only for wake I/O.
        return switch (err) {
            error.Interrupted, error.WouldBlock => error.Unexpected,
            else => |other| other,
        };
    }
} else Unsupported;

test "unsupported targets expose every poller operation without Linux types" {
    if (comptime is_supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectError(error.Unsupported, Poller.init(std.testing.allocator, 1));

    var poller: Poller = .{};
    defer poller.deinit();
    var output: [1]Event = undefined;
    try std.testing.expectError(error.Unsupported, poller.register(1, 0, .{ .readable = true }));
    try std.testing.expectError(error.Unsupported, poller.modify(1, 0, .{ .writable = true }));
    try std.testing.expectError(error.Unsupported, poller.unregister(1));
    try std.testing.expectError(error.Unsupported, poller.wake());
    try std.testing.expectError(error.Unsupported, poller.poll(0, &output));
}

test "Linux validates capacity and allocation failure without leaking" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectError(error.InvalidCapacity, Poller.init(std.testing.allocator, 0));
    try std.testing.expectError(
        error.InvalidCapacity,
        Poller.init(std.testing.allocator, @as(usize, std.math.maxInt(i32)) + 1),
    );
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, Poller.init(failing.allocator(), 1));
}

test "Linux validates registrations and closed state" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 2);
    defer poller.deinit();
    const fd = try NativePoller.createEventFd();
    defer NativePoller.closeOwned(fd);
    const readable: Interest = .{ .readable = true };

    try std.testing.expectError(error.InvalidDescriptor, poller.register(-1, 1, readable));
    try std.testing.expectError(error.ReservedToken, poller.register(fd, wake_token, readable));
    try std.testing.expectError(error.InvalidInterest, poller.register(fd, 1, .{}));
    try std.testing.expectError(error.NotRegistered, poller.modify(fd, 1, readable));
    try poller.register(fd, 1, readable);
    try std.testing.expectError(error.AlreadyRegistered, poller.register(fd, 1, readable));
    try poller.unregister(fd);
    try std.testing.expectError(error.NotRegistered, poller.unregister(fd));
    try std.testing.expectError(error.EmptyOutput, poller.poll(0, &.{}));

    poller.deinit();
    var output: [1]Event = undefined;
    try std.testing.expectError(error.Closed, poller.poll(0, &output));
    try std.testing.expectError(error.Closed, poller.register(fd, 1, readable));
    try std.testing.expectError(error.Closed, poller.modify(fd, 1, readable));
    try std.testing.expectError(error.Closed, poller.unregister(fd));
    try std.testing.expectError(error.Closed, poller.wake());
}

test "Linux wake notifications coalesce and are consumed once" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    var output: [1]Event = undefined;

    try poller.wake();
    try poller.wake();
    const events = try poller.poll(null, &output);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expect(events[0].wakeup);
    try std.testing.expectEqual(wake_token, events[0].token);
    try std.testing.expectEqual(@as(usize, 0), (try poller.poll(0, &output)).len);

    try poller.wake();
    try std.testing.expectEqual(@as(usize, 1), (try poller.poll(1_000_000, &output)).len);
}

test "Linux modify replaces the token and observes a new writable interest" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 2);
    defer poller.deinit();
    const fd = try NativePoller.createEventFd();
    defer NativePoller.closeOwned(fd);
    var output: [2]Event = undefined;

    try poller.register(fd, 11, .{ .readable = true });
    try std.testing.expectEqual(@as(usize, 0), (try poller.poll(0, &output)).len);
    try poller.modify(fd, 12, .{ .writable = true });
    const events = try poller.poll(1_000_000, &output);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(@as(u64, 12), events[0].token);
    try std.testing.expect(events[0].writable);
    try std.testing.expect(!events[0].readable);
    try poller.unregister(fd);
}

test "Linux small output preserves other ready descriptors" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 2);
    defer poller.deinit();
    const first_fd = try NativePoller.createEventFd();
    defer NativePoller.closeOwned(first_fd);
    const second_fd = try NativePoller.createEventFd();
    defer NativePoller.closeOwned(second_fd);
    try poller.register(first_fd, 1, .{ .writable = true });
    try poller.register(second_fd, 2, .{ .writable = true });
    var output: [1]Event = undefined;

    const first = (try poller.poll(1_000_000, &output))[0].token;
    const second = (try poller.poll(1_000_000, &output))[0].token;
    try std.testing.expect(first != second);
    try std.testing.expectEqual(@as(u64, 3), first + second);
    try std.testing.expectEqual(@as(usize, 0), (try poller.poll(0, &output)).len);
    try poller.unregister(first_fd);
    try poller.unregister(second_fd);
}

test "Linux deadline conversion rounds up and clamps without overflow" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectEqual(@as(i32, 0), NativePoller.remainingMillis(9, 10));
    try std.testing.expectEqual(@as(i32, 1), NativePoller.remainingMillis(11, 10));
    try std.testing.expectEqual(@as(i32, 2), NativePoller.remainingMillis(1_000_011, 10));
    try std.testing.expectEqual(
        std.math.maxInt(i32),
        NativePoller.remainingMillis(std.math.maxInt(u64), 0),
    );
}

test "Linux edge readiness returns after drain and a new write" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const abi = @import("linux_abi.zig");
    var poller = try Poller.init(std.testing.allocator, 2);
    defer poller.deinit();
    const descriptors = try abi.createPipe();
    defer NativePoller.closeOwned(descriptors[0]);
    defer NativePoller.closeOwned(descriptors[1]);
    try poller.register(descriptors[0], 37, .{ .readable = true });
    var output: [2]Event = undefined;
    const bytes = "ab";
    var input: [2]u8 = undefined;

    try std.testing.expectEqual(@as(usize, 2), try abi.writeFd(descriptors[1], bytes));
    const first = try poller.poll(1_000_000_000, &output);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqual(@as(u64, 37), first[0].token);
    try std.testing.expect(first[0].readable);
    try std.testing.expectEqual(@as(usize, 0), (try poller.poll(0, &output)).len);
    try std.testing.expectEqual(@as(usize, 2), try abi.readFd(descriptors[0], &input));
    try std.testing.expectError(error.WouldBlock, abi.readFd(descriptors[0], &input));

    try std.testing.expectEqual(@as(usize, 2), try abi.writeFd(descriptors[1], bytes));
    const second = try poller.poll(1_000_000_000, &output);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expect(second[0].readable);
    try poller.unregister(descriptors[0]);
}

test "Linux hangup is returned even with buffered readable bytes" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const abi = @import("linux_abi.zig");
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    const descriptors = try abi.createPipe();
    defer NativePoller.closeOwned(descriptors[0]);
    try poller.register(descriptors[0], 42, .{ .readable = true });
    const byte = "x";
    const write_result = try abi.writeFd(descriptors[1], byte);
    NativePoller.closeOwned(descriptors[1]);
    try std.testing.expectEqual(@as(usize, 1), write_result);
    var output: [1]Event = undefined;

    const events = try poller.poll(1_000_000_000, &output);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expect(events[0].readable);
    try std.testing.expect(events[0].hangup);
    var buffer: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try abi.readFd(descriptors[0], &buffer));
    try std.testing.expectEqual(@as(u8, 'x'), buffer[0]);
    try std.testing.expectEqual(@as(usize, 0), try abi.readFd(descriptors[0], &buffer));
    try poller.unregister(descriptors[0]);
}
