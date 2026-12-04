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
//! The kernel may allocate when registering descriptors. No libc dependency is needed.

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
    const linux = std.os.linux;

    allocator: std.mem.Allocator,
    events: []linux.epoll_event,
    epoll_fd: i32,
    wake_fd: i32,

    /// Capacity is 1..maxInt(i32) events. Failure releases all acquired resources.
    pub fn init(allocator: std.mem.Allocator, capacity: usize) InitError!Self {
        if (capacity == 0 or capacity > std.math.maxInt(i32)) {
            return error.InvalidCapacity;
        }
        const events = try allocator.alloc(linux.epoll_event, capacity);
        errdefer allocator.free(events);

        const epoll_fd = try createEpoll();
        errdefer closeOwned(epoll_fd);
        const wake_fd = try createEventFd();
        errdefer closeOwned(wake_fd);

        var wake_event: linux.epoll_event = .{
            .events = linux.EPOLL.IN | linux.EPOLL.ET,
            .data = .{ .u64 = wake_token },
        };
        try control(epoll_fd, linux.EPOLL.CTL_ADD, wake_fd, &wake_event);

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
        self.allocator.free(self.events);
        self.events = &.{};
        self.epoll_fd = -1;
        self.wake_fd = -1;
    }

    /// Borrows fd until unregister or deinit. fd must already be nonblocking.
    /// ERR/HUP/RDHUP are observed in addition to the requested directions.
    pub fn register(self: *Self, fd: i32, token: u64, interest: Interest) Error!void {
        try self.update(linux.EPOLL.CTL_ADD, fd, token, interest);
    }

    /// Replaces token and interests atomically in the kernel; no one-shot rearming.
    pub fn modify(self: *Self, fd: i32, token: u64, interest: Interest) Error!void {
        try self.update(linux.EPOLL.CTL_MOD, fd, token, interest);
    }

    /// Missing registrations return NotRegistered. Returned events remain valid.
    pub fn unregister(self: *Self, fd: i32) Error!void {
        try self.validateFd(fd);
        try control(self.epoll_fd, linux.EPOLL.CTL_DEL, fd, null);
    }

    /// Thread-safe while the instance remains alive. Queue commands before waking.
    /// eventfd counts coalesce; saturation is already readable and counts as success.
    /// This syscall alone does not synchronize access to an application command queue.
    pub fn wake(self: *const Self) Error!void {
        if (self.epoll_fd == -1) {
            return error.Closed;
        }
        const increment: u64 = 1;
        while (true) {
            const result = linux.write(
                self.wake_fd,
                std.mem.asBytes(&increment).ptr,
                @sizeOf(u64),
            );
            switch (linux.errno(result)) {
                .SUCCESS => {
                    if (result != @sizeOf(u64)) {
                        return error.Unexpected;
                    }
                    return;
                },
                .INTR => continue,
                .AGAIN => return,
                else => |code| return mapError(code),
            }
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
        const limit: u32 = @intCast(@min(self.events.len, output.len));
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
            const result = linux.epoll_wait(self.epoll_fd, self.events.ptr, limit, timeout_ms);
            switch (linux.errno(result)) {
                .SUCCESS => {},
                .INTR => {
                    if (deadline) |end| {
                        if (try monotonicNs() >= end) {
                            return output[0..0];
                        }
                    }
                    continue;
                },
                else => |code| return mapError(code),
            }
            // A clamped wait may finish before a very distant deadline.
            if (result == 0) {
                if (deadline) |end| {
                    if (try monotonicNs() < end) {
                        continue;
                    }
                }
                return output[0..0];
            }

            for (self.events[0..result], output[0..result]) |native, *event| {
                const flags = native.events;
                event.* = .{
                    .token = native.data.u64,
                    .readable = flags & linux.EPOLL.IN != 0,
                    .writable = flags & linux.EPOLL.OUT != 0,
                    .priority = flags & linux.EPOLL.PRI != 0,
                    .failed = flags & linux.EPOLL.ERR != 0,
                    .hangup = flags & linux.EPOLL.HUP != 0,
                    .read_closed = flags & linux.EPOLL.RDHUP != 0,
                    .wakeup = native.data.u64 == wake_token,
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

    fn update(self: *Self, op: u32, fd: i32, token: u64, interest: Interest) Error!void {
        try self.validateFd(fd);
        if (token == wake_token) {
            return error.ReservedToken;
        }
        if (!interest.readable and !interest.writable and !interest.priority) {
            return error.InvalidInterest;
        }
        var event_flags: u32 = linux.EPOLL.RDHUP;
        if (interest.edge_triggered) {
            event_flags |= linux.EPOLL.ET;
        }
        var event: linux.epoll_event = .{
            .events = event_flags,
            .data = .{ .u64 = token },
        };
        if (interest.readable) {
            event.events |= linux.EPOLL.IN;
        }
        if (interest.writable) {
            event.events |= linux.EPOLL.OUT;
        }
        if (interest.priority) {
            event.events |= linux.EPOLL.PRI;
        }
        try control(self.epoll_fd, op, fd, &event);
    }

    fn consumeWake(self: *Self) Error!void {
        var count: u64 = undefined;
        while (true) {
            const result = linux.read(self.wake_fd, std.mem.asBytes(&count).ptr, @sizeOf(u64));
            switch (linux.errno(result)) {
                .SUCCESS => {
                    if (result != @sizeOf(u64)) {
                        return error.Unexpected;
                    }
                    // A single non-semaphore read clears the entire accumulated count.
                    // Do not loop on concurrent producers and starve other descriptors.
                    return;
                },
                .INTR => continue,
                .AGAIN => return,
                else => |code| return mapError(code),
            }
        }
    }

    fn createEpoll() Error!i32 {
        while (true) {
            const result = linux.epoll_create1(linux.EPOLL.CLOEXEC);
            switch (linux.errno(result)) {
                .SUCCESS => return @intCast(result),
                .INTR => continue,
                else => |code| return mapError(code),
            }
        }
    }

    fn createEventFd() Error!i32 {
        while (true) {
            const result = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
            switch (linux.errno(result)) {
                .SUCCESS => return @intCast(result),
                .INTR => continue,
                else => |code| return mapError(code),
            }
        }
    }

    fn control(epoll_fd: i32, op: u32, fd: i32, event: ?*linux.epoll_event) Error!void {
        while (true) {
            const result = linux.epoll_ctl(epoll_fd, op, fd, event);
            switch (linux.errno(result)) {
                .SUCCESS => return,
                .INTR => continue,
                else => |code| return mapError(code),
            }
        }
    }

    fn closeOwned(fd: i32) void {
        // Linux releases the descriptor even on EINTR; retry could close a reused fd.
        _ = linux.close(fd);
    }

    fn monotonicNs() Error!u128 {
        var time: linux.timespec = undefined;
        while (true) {
            switch (linux.errno(linux.clock_gettime(.MONOTONIC, &time))) {
                .SUCCESS => break,
                .INTR => continue,
                else => return error.ClockUnavailable,
            }
        }
        if (time.sec < 0 or time.nsec < 0 or time.nsec >= std.time.ns_per_s) {
            return error.ClockUnavailable;
        }
        return @as(u128, @intCast(time.sec)) * std.time.ns_per_s + @as(u128, @intCast(time.nsec));
    }

    fn remainingMillis(deadline_ns: u128, now_ns: u128) i32 {
        const remaining_ns = deadline_ns -| now_ns;
        const milliseconds = (remaining_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        return @intCast(@min(milliseconds, std.math.maxInt(i32)));
    }

    fn mapError(code: linux.E) Error {
        return switch (code) {
            .BADF => error.InvalidDescriptor,
            .EXIST => error.AlreadyRegistered,
            .NOENT => error.NotRegistered,
            .INVAL => error.InvalidArgument,
            .PERM, .ACCES => error.AccessDenied,
            .MFILE, .NFILE => error.ResourceLimit,
            .NOMEM, .NOSPC => error.SystemResources,
            .NOSYS => error.Unsupported,
            else => error.Unexpected,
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
    const linux = std.os.linux;
    var poller = try Poller.init(std.testing.allocator, 2);
    defer poller.deinit();
    var descriptors: [2]i32 = undefined;
    const pipe_result = linux.pipe2(&descriptors, .{ .NONBLOCK = true, .CLOEXEC = true });
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(pipe_result));
    defer NativePoller.closeOwned(descriptors[0]);
    defer NativePoller.closeOwned(descriptors[1]);
    try poller.register(descriptors[0], 37, .{ .readable = true });
    var output: [2]Event = undefined;
    const bytes = "ab";
    var input: [2]u8 = undefined;

    try std.testing.expectEqual(@as(usize, 2), linux.write(descriptors[1], bytes.ptr, bytes.len));
    const first = try poller.poll(1_000_000_000, &output);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqual(@as(u64, 37), first[0].token);
    try std.testing.expect(first[0].readable);
    try std.testing.expectEqual(@as(usize, 0), (try poller.poll(0, &output)).len);
    try std.testing.expectEqual(@as(usize, 2), linux.read(descriptors[0], &input, input.len));
    try std.testing.expectEqual(linux.E.AGAIN, linux.errno(linux.read(descriptors[0], &input, 2)));

    try std.testing.expectEqual(@as(usize, 2), linux.write(descriptors[1], bytes.ptr, bytes.len));
    const second = try poller.poll(1_000_000_000, &output);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expect(second[0].readable);
    try poller.unregister(descriptors[0]);
}

test "Linux hangup is returned even with buffered readable bytes" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const linux = std.os.linux;
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    var descriptors: [2]i32 = undefined;
    const pipe_result = linux.pipe2(&descriptors, .{ .NONBLOCK = true, .CLOEXEC = true });
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(pipe_result));
    defer NativePoller.closeOwned(descriptors[0]);
    try poller.register(descriptors[0], 42, .{ .readable = true });
    const byte = "x";
    const write_result = linux.write(descriptors[1], byte.ptr, byte.len);
    NativePoller.closeOwned(descriptors[1]);
    try std.testing.expectEqual(@as(usize, 1), write_result);
    var output: [1]Event = undefined;

    const events = try poller.poll(1_000_000_000, &output);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expect(events[0].readable);
    try std.testing.expect(events[0].hangup);
    var buffer: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), linux.read(descriptors[0], &buffer, 1));
    try std.testing.expectEqual(@as(u8, 'x'), buffer[0]);
    try std.testing.expectEqual(@as(usize, 0), linux.read(descriptors[0], &buffer, 1));
    try poller.unregister(descriptors[0]);
}
