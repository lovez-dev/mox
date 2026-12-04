//! Bounded macOS/BSD readiness polling, independent of sockets and the runtime.
//!
//! One owner serializes every method except wake(), which may run on other threads.
//! Stop and join all wake callers before deinit(). The poller borrows descriptors;
//! unregister them before closing or reusing them. Moving a live poller is permitted
//! only while no method is running. Copying one does not duplicate ownership.
//!
//! READ and WRITE use persistent EV_CLEAR registrations, not EV_ONESHOT. Readiness
//! is advisory: use nonblocking descriptors and drain each reported direction until
//! WouldBlock, EOF, or an error. A handler stopping early for fairness must retain
//! its own runnable state; another edge is not guaranteed. EOF may accompany unread
//! bytes. Enable WRITE only while output is pending to avoid needless notifications.
//!
//! Tokens are opaque pointer-sized integers, never dereferenced here. Include a
//! generation when recycling application state: unregister/modify cannot invalidate
//! events already copied into a caller's output. Read and write events are separate
//! records and need not be adjacent. Wake events have no descriptor or user token.
//!
//! Initialization preallocates user-space event and registration storage. Subsequent
//! methods do not allocate; the kernel may still allocate when adding filters.
//! Supported targets require libc. Other targets expose the same unsupported API.
//! NetBSD returns Unsupported because the bundled POSIX kevent ABI is outdated.
//! This toolchain has no @cImport support to generate the missing boundary binding.

const std = @import("std");
const builtin = @import("builtin");

/// NetBSD is excluded because this toolchain lacks a current kevent ABI binding.
pub const is_supported = switch (builtin.os.tag) {
    .macos,
    .ios,
    .tvos,
    .watchos,
    .visionos,
    .maccatalyst,
    .driverkit,
    => @sizeOf(usize) == 8,
    .freebsd, .openbsd, .dragonfly => true,
    else => false,
};

pub const Interest = struct {
    readable: bool = false,
    writable: bool = false,
};

pub const Event = struct {
    token: usize = 0,
    fd: ?i32 = null,
    readable: bool = false,
    writable: bool = false,
    eof: bool = false,
    wakeup: bool = false,
    /// Native errno from EV_ERROR, or a socket error reported with EV_EOF.
    os_error: ?u32 = null,
    /// Filter-specific kernel hint, not a promised successful transfer length.
    data: i64 = 0,
};

pub const Error = error{
    Unsupported,
    InvalidCapacity,
    InvalidDescriptor,
    InvalidArgument,
    AlreadyRegistered,
    NotRegistered,
    CapacityExceeded,
    EmptyOutput,
    AccessDenied,
    SystemResources,
    ClockUnavailable,
    Unexpected,
    Poisoned,
};

pub const InitError = Error || std.mem.Allocator.Error;
pub const Poller = if (is_supported) NativePoller else UnsupportedPoller;
pub const Kqueue = Poller;

// Keep all POSIX-only declarations unevaluated on unsupported targets.
const platform = if (is_supported) struct {
    const posix = std.posix;
    const system = posix.system;
    const NativeEvent = posix.Kevent;
    const Filter = @FieldType(NativeEvent, "filter");
    const Flags = @FieldType(NativeEvent, "flags");

    fn call(
        queue_fd: i32,
        changes: []const NativeEvent,
        events: []NativeEvent,
        timeout: ?*const posix.timespec,
    ) c_int {
        return system.kevent(
            queue_fd,
            changes.ptr,
            @intCast(changes.len),
            events.ptr,
            @intCast(events.len),
            timeout,
        );
    }

    fn event(ident: usize, filter: Filter, flags: Flags, token: usize) NativeEvent {
        var result = std.mem.zeroes(NativeEvent);
        result.ident = ident;
        result.filter = filter;
        result.flags = flags;
        result.udata = token;
        return result;
    }

    fn tokenOf(value: NativeEvent) usize {
        return value.udata;
    }

    fn mapError(code: posix.E) Error {
        return switch (code) {
            .ACCES, .PERM => error.AccessDenied,
            .BADF => error.InvalidDescriptor,
            .INVAL => error.InvalidArgument,
            .NOENT => error.NotRegistered,
            .MFILE, .NFILE, .NOMEM, .NOBUFS => error.SystemResources,
            .NOSYS => error.Unsupported,
            else => error.Unexpected,
        };
    }

    fn monotonicNow() Error!i128 {
        var time: posix.timespec = undefined;
        if (system.clock_gettime(.MONOTONIC, &time) != 0) {
            return error.ClockUnavailable;
        }
        return @as(i128, time.sec) * std.time.ns_per_s + time.nsec;
    }

    fn relativeTimeout(duration_ns: u64) posix.timespec {
        const max_seconds = std.math.maxInt(@FieldType(posix.timespec, "sec"));
        const seconds = duration_ns / std.time.ns_per_s;
        if (seconds > max_seconds) {
            return .{ .sec = max_seconds, .nsec = std.time.ns_per_s - 1 };
        }
        return .{
            .sec = @intCast(seconds),
            .nsec = @intCast(duration_ns % std.time.ns_per_s),
        };
    }
} else struct {};

const NativePoller = struct {
    allocator: std.mem.Allocator,
    queue_fd: i32,
    native_events: []platform.NativeEvent,
    registrations: std.AutoHashMapUnmanaged(i32, Registration),
    capacity: usize,
    poisoned: bool = false,

    const Registration = struct { token: usize, interest: Interest };

    /// Capacity bounds both registered descriptors and one poll batch; it must be
    /// positive. The private wake filter does not consume registration capacity.
    pub fn init(allocator: std.mem.Allocator, capacity: usize) InitError!NativePoller {
        if (capacity == 0 or capacity > std.math.maxInt(u32) / 4) {
            return error.InvalidCapacity;
        }

        const events = try allocator.alloc(platform.NativeEvent, capacity);
        errdefer allocator.free(events);
        var registrations: std.AutoHashMapUnmanaged(i32, Registration) = .empty;
        errdefer registrations.deinit(allocator);
        try registrations.ensureTotalCapacity(allocator, @intCast(capacity));

        const queue_fd = platform.system.kqueue();
        if (queue_fd < 0) {
            return platform.mapError(platform.posix.errno(queue_fd));
        }
        errdefer std.Io.Threaded.closeFd(queue_fd);
        while (true) {
            const result = platform.system.fcntl(
                queue_fd,
                platform.posix.F.SETFD,
                @as(c_int, platform.posix.FD_CLOEXEC),
            );
            if (result >= 0) {
                break;
            }
            const code = platform.posix.errno(result);
            if (code != .INTR) {
                return platform.mapError(code);
            }
        }

        var self = NativePoller{
            .allocator = allocator,
            .queue_fd = queue_fd,
            .native_events = events,
            .registrations = registrations,
            .capacity = capacity,
        };
        const wake_event = platform.event(
            0,
            platform.system.EVFILT.USER,
            platform.system.EV.ADD | platform.system.EV.CLEAR | platform.system.EV.RECEIPT,
            0,
        );
        try self.control(&.{wake_event});
        return self;
    }

    /// Releases registrations and owned storage, never the borrowed descriptors.
    /// No method, including wake(), may overlap this call. Invalidates this value.
    pub fn deinit(self: *NativePoller) void {
        std.Io.Threaded.closeFd(self.queue_fd);
        self.registrations.deinit(self.allocator);
        self.allocator.free(self.native_events);
        self.* = undefined;
    }

    /// Registers a previously unregistered descriptor. Empty interest pauses it.
    /// An unsuccessful register leaves it unregistered unless Poisoned is returned.
    pub fn register(self: *NativePoller, fd: i32, token: usize, interest: Interest) Error!void {
        try self.checkUsable(fd);
        if (self.registrations.contains(fd)) {
            return error.AlreadyRegistered;
        }
        if (self.registrations.count() == self.capacity) {
            return error.CapacityExceeded;
        }
        self.setFilters(fd, token, interest) catch |err| {
            self.setFilters(fd, 0, .{}) catch {
                self.poisoned = true;
                return error.Poisoned;
            };
            return err;
        };
        self.registrations.putAssumeCapacityNoClobber(fd, .{
            .token = token,
            .interest = interest,
        });
    }

    /// Replaces both token and interest. Re-adding an interested filter may report
    /// readiness again, so duplicate notifications must be harmless. On failure,
    /// restores the old registration; a failed restoration poisons this poller.
    pub fn modify(self: *NativePoller, fd: i32, token: usize, interest: Interest) Error!void {
        try self.checkUsable(fd);
        const previous = self.registrations.get(fd) orelse return error.NotRegistered;
        self.setFilters(fd, token, interest) catch |err| {
            self.setFilters(fd, previous.token, previous.interest) catch {
                self.poisoned = true;
                return error.Poisoned;
            };
            return err;
        };
        self.registrations.getPtr(fd).?.* = .{ .token = token, .interest = interest };
    }

    /// Deletes both filters, tolerating filters already removed by the kernel.
    /// A missing user registration is NotRegistered. Previously returned events
    /// remain the caller's responsibility. On failure restores the registration.
    pub fn unregister(self: *NativePoller, fd: i32) Error!void {
        try self.checkUsable(fd);
        const previous = self.registrations.get(fd) orelse return error.NotRegistered;
        self.setFilters(fd, 0, .{}) catch |err| {
            self.setFilters(fd, previous.token, previous.interest) catch {
                self.poisoned = true;
                return error.Poisoned;
            };
            return err;
        };
        _ = self.registrations.remove(fd);
    }

    /// Thread-safe with other wake calls and the owner's poll/control methods.
    /// Wakes coalesce: this signals "check the command queue", not a message count.
    /// It does not publish application data; synchronize that queue separately.
    /// EINTR is retried. The immutable queue descriptor remains live until deinit.
    pub fn wake(self: *const NativePoller) Error!void {
        var change = platform.event(0, platform.system.EVFILT.USER, 0, 0);
        change.fflags = platform.system.NOTE.TRIGGER;
        const changes = [_]platform.NativeEvent{change};
        var unused: [0]platform.NativeEvent = .{};
        while (true) {
            const result = platform.call(self.queue_fd, &changes, &unused, null);
            if (result >= 0) {
                return;
            }
            const code = platform.posix.errno(result);
            if (code != .INTR) {
                return platform.mapError(code);
            }
        }
    }

    /// Returns the initialized prefix length of caller-owned output. An empty
    /// output is rejected without consuming events. At most capacity records are
    /// returned; excess kernel events remain queued. Output is untouched on error.
    ///
    /// timeout_ns is relative: null waits indefinitely, zero never waits. EINTR
    /// retries use one monotonic deadline, never a fresh timeout. A timeout returns
    /// zero. Scheduling/kernel timer granularity can delay return past the deadline.
    /// After Poisoned, only wake() and deinit() are permitted.
    pub fn poll(self: *NativePoller, timeout_ns: ?u64, output: []Event) Error!usize {
        if (self.poisoned) {
            return error.Poisoned;
        }
        if (output.len == 0) {
            return error.EmptyOutput;
        }
        const limit = @min(output.len, self.native_events.len);
        const deadline: ?i128 = if (timeout_ns) |duration|
            if (duration == 0) null else (try platform.monotonicNow()) + duration
        else
            null;

        while (true) {
            var timeout: platform.posix.timespec = .{ .sec = 0, .nsec = 0 };
            if (deadline) |end| {
                const remaining = end - try platform.monotonicNow();
                timeout = platform.relativeTimeout(@intCast(@max(0, remaining)));
            }
            const result = platform.call(
                self.queue_fd,
                &.{},
                self.native_events[0..limit],
                if (timeout_ns != null) &timeout else null,
            );
            if (result >= 0) {
                const count: usize = @intCast(result);
                if (count == 0) {
                    if (deadline) |end| {
                        if (try platform.monotonicNow() < end) {
                            continue;
                        }
                    }
                }
                for (self.native_events[0..count], output[0..count]) |event, *destination| {
                    const is_wake = event.filter == platform.system.EVFILT.USER;
                    const is_error = event.flags & platform.system.EV.ERROR != 0;
                    const is_eof = event.flags & platform.system.EV.EOF != 0;
                    destination.* = .{
                        .token = if (is_wake) 0 else platform.tokenOf(event),
                        .fd = if (is_wake) null else @intCast(event.ident),
                        .readable = event.filter == platform.system.EVFILT.READ,
                        .writable = event.filter == platform.system.EVFILT.WRITE,
                        .eof = is_eof,
                        .wakeup = is_wake,
                        .os_error = if (is_error and event.data != 0)
                            std.math.cast(u32, event.data) orelse std.math.maxInt(u32)
                        else if (is_eof and event.fflags != 0)
                            event.fflags
                        else
                            null,
                        .data = event.data,
                    };
                }
                return count;
            }
            const code = platform.posix.errno(result);
            if (code != .INTR) {
                return platform.mapError(code);
            }
            if (timeout_ns) |duration| {
                if (duration == 0 or try platform.monotonicNow() >= deadline.?) {
                    return 0;
                }
            }
        }
    }

    fn checkUsable(self: *const NativePoller, fd: i32) Error!void {
        if (self.poisoned) {
            return error.Poisoned;
        }
        if (fd < 0) {
            return error.InvalidDescriptor;
        }
    }

    fn setFilters(self: *NativePoller, fd: i32, token: usize, interest: Interest) Error!void {
        const flags: platform.Flags = platform.system.EV.ADD | platform.system.EV.CLEAR;
        const receipt = platform.system.EV.RECEIPT;
        const changes = [_]platform.NativeEvent{
            platform.event(
                @intCast(fd),
                platform.system.EVFILT.READ,
                receipt | (if (interest.readable) flags else platform.system.EV.DELETE),
                token,
            ),
            platform.event(
                @intCast(fd),
                platform.system.EVFILT.WRITE,
                receipt | (if (interest.writable) flags else platform.system.EV.DELETE),
                token,
            ),
        };
        try self.control(&changes);
    }

    // Receipts isolate registration results from queued readiness. Every change
    // has a receipt slot, so no readiness event can be consumed and discarded.
    // Replaying ADD/DELETE after EINTR is idempotent; absent DELETE is success.
    fn control(self: *NativePoller, changes: []const platform.NativeEvent) Error!void {
        var receipts: [2]platform.NativeEvent = undefined;
        const timeout: platform.posix.timespec = .{ .sec = 0, .nsec = 0 };
        while (true) {
            const result = platform.call(
                self.queue_fd,
                changes,
                receipts[0..changes.len],
                &timeout,
            );
            if (result < 0) {
                const code = platform.posix.errno(result);
                if (code == .INTR) {
                    continue;
                }
                return platform.mapError(code);
            }
            if (result != changes.len) {
                return error.Unexpected;
            }
            for (receipts[0..changes.len], changes) |receipt, change| {
                if (receipt.flags & platform.system.EV.ERROR == 0) {
                    return error.Unexpected;
                }
                if (receipt.data == 0) {
                    continue;
                }
                const code = std.enums.fromInt(platform.posix.E, receipt.data) orelse {
                    return error.Unexpected;
                };
                const is_delete = change.flags & platform.system.EV.DELETE != 0;
                if (is_delete and (code == .NOENT or code == .BADF)) {
                    continue;
                }
                return platform.mapError(code);
            }
            return;
        }
    }
};

const UnsupportedPoller = struct {
    pub fn init(_: std.mem.Allocator, _: usize) InitError!UnsupportedPoller {
        return error.Unsupported;
    }

    pub fn deinit(_: *UnsupportedPoller) void {}

    pub fn register(_: *UnsupportedPoller, _: i32, _: usize, _: Interest) Error!void {
        return error.Unsupported;
    }

    pub fn modify(_: *UnsupportedPoller, _: i32, _: usize, _: Interest) Error!void {
        return error.Unsupported;
    }

    pub fn unregister(_: *UnsupportedPoller, _: i32) Error!void {
        return error.Unsupported;
    }

    pub fn wake(_: *const UnsupportedPoller) Error!void {
        return error.Unsupported;
    }

    pub fn poll(_: *UnsupportedPoller, _: ?u64, _: []Event) Error!usize {
        return error.Unsupported;
    }
};

test "unsupported targets expose every operation without platform declarations" {
    if (comptime is_supported) {
        return error.SkipZigTest;
    }
    const testing = std.testing;
    try testing.expectError(error.Unsupported, Poller.init(testing.allocator, 16));
    var poller: Poller = .{};
    defer poller.deinit();
    var output: [1]Event = .{.{ .token = 99 }};

    try testing.expectError(error.Unsupported, poller.register(0, 1, .{ .readable = true }));
    try testing.expectError(error.Unsupported, poller.modify(0, 2, .{ .writable = true }));
    try testing.expectError(error.Unsupported, poller.unregister(0));
    try testing.expectError(error.Unsupported, poller.wake());
    try testing.expectError(error.Unsupported, poller.poll(null, &output));
    try testing.expectEqual(@as(usize, 99), output[0].token);
}

test "wake coalesces without consuming registration capacity" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    var output: [2]Event = .{ .{}, .{ .token = 99 } };

    try poller.wake();
    try poller.wake();
    const count = try poller.poll(std.time.ns_per_s, &output);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(output[0].wakeup);
    try std.testing.expectEqual(@as(?i32, null), output[0].fd);
    try std.testing.expectEqual(@as(usize, 99), output[1].token);
    try std.testing.expectEqual(@as(usize, 0), try poller.poll(0, &output));
    try std.testing.expectError(error.EmptyOutput, poller.poll(0, &.{}));
}

test "registration validates capacity duplicates and missing descriptors" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectError(error.InvalidCapacity, Poller.init(std.testing.allocator, 0));
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), platform.system.pipe(&fds));
    defer std.Io.Threaded.closeFd(fds[0]);
    defer std.Io.Threaded.closeFd(fds[1]);

    try std.testing.expectError(error.InvalidDescriptor, poller.register(-1, 0, .{}));
    try std.testing.expectError(error.NotRegistered, poller.modify(fds[0], 0, .{}));
    try std.testing.expectError(error.NotRegistered, poller.unregister(fds[0]));
    try poller.register(fds[0], 1, .{ .readable = true });
    defer poller.unregister(fds[0]) catch unreachable;
    try std.testing.expectError(error.AlreadyRegistered, poller.register(fds[0], 2, .{}));
    try std.testing.expectError(error.CapacityExceeded, poller.register(fds[1], 2, .{}));
}

test "EV_CLEAR read drains and interest changes preserve tokens" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), platform.system.pipe(&fds));
    defer std.Io.Threaded.closeFd(fds[0]);
    defer std.Io.Threaded.closeFd(fds[1]);
    const open_flags = platform.system.fcntl(fds[0], platform.posix.F.GETFL);
    try std.testing.expect(open_flags >= 0);
    var nonblocking: platform.posix.O = @bitCast(@as(u32, @intCast(open_flags)));
    nonblocking.NONBLOCK = true;
    try std.testing.expectEqual(@as(c_int, 0), platform.system.fcntl(
        fds[0],
        platform.posix.F.SETFL,
        @as(c_int, @bitCast(nonblocking)),
    ));
    try poller.register(fds[0], std.math.maxInt(usize), .{ .readable = true });
    defer poller.unregister(fds[0]) catch unreachable;
    var output: [1]Event = undefined;
    var bytes: [2]u8 = undefined;

    try std.testing.expectEqual(@as(isize, 2), platform.system.write(fds[1], "ab", 2));
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(std.time.ns_per_s, &output));
    try std.testing.expect(output[0].readable);
    try std.testing.expectEqual(std.math.maxInt(usize), output[0].token);
    try std.testing.expectEqual(@as(isize, 2), platform.system.read(fds[0], &bytes, bytes.len));
    try std.testing.expectEqualStrings("ab", &bytes);
    try std.testing.expectEqual(@as(isize, -1), platform.system.read(fds[0], &bytes, bytes.len));
    try std.testing.expectEqual(platform.posix.E.AGAIN, platform.posix.errno(-1));
    try std.testing.expectEqual(@as(usize, 0), try poller.poll(0, &output));

    try poller.modify(fds[0], 22, .{});
    try std.testing.expectEqual(@as(isize, 1), platform.system.write(fds[1], "z", 1));
    try std.testing.expectEqual(@as(usize, 0), try poller.poll(0, &output));
    try poller.modify(fds[0], 33, .{ .readable = true });
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(std.time.ns_per_s, &output));
    try std.testing.expectEqual(@as(usize, 33), output[0].token);
    try std.testing.expectEqual(@as(?i32, fds[0]), output[0].fd);
}

test "write readiness can be deleted without consuming queued wake" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), platform.system.pipe(&fds));
    defer std.Io.Threaded.closeFd(fds[0]);
    defer std.Io.Threaded.closeFd(fds[1]);
    try poller.register(fds[1], 7, .{ .writable = true });
    var output: [1]Event = undefined;

    try std.testing.expectEqual(@as(usize, 1), try poller.poll(std.time.ns_per_s, &output));
    try std.testing.expect(output[0].writable);
    try std.testing.expectEqual(@as(usize, 7), output[0].token);
    try poller.wake();
    try poller.unregister(fds[1]);
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(0, &output));
    try std.testing.expect(output[0].wakeup);
    try std.testing.expectEqual(@as(usize, 0), try poller.poll(0, &output));
}

fn wakeFromThread(poller: *const Poller) void {
    poller.wake() catch @panic("cross-thread wake failed");
}

test "another thread can wake a polling owner" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    const thread = try std.Thread.spawn(.{}, wakeFromThread, .{&poller});
    defer thread.join();
    var output: [1]Event = undefined;

    try std.testing.expectEqual(@as(usize, 1), try poller.poll(std.time.ns_per_s, &output));
    try std.testing.expect(output[0].wakeup);
}

test "bounded output retains pending kernel events" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), platform.system.pipe(&fds));
    defer std.Io.Threaded.closeFd(fds[0]);
    defer std.Io.Threaded.closeFd(fds[1]);
    try poller.register(fds[0], 8, .{ .readable = true });
    defer poller.unregister(fds[0]) catch unreachable;
    var output: [1]Event = undefined;

    try std.testing.expectEqual(@as(isize, 1), platform.system.write(fds[1], "a", 1));
    try poller.wake();
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(0, &output));
    const first_is_wake = output[0].wakeup;
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(0, &output));
    try std.testing.expect(first_is_wake != output[0].wakeup);
    try std.testing.expect(output[0].wakeup or output[0].readable);
}

test "EOF readiness preserves bytes written before the peer closes" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), platform.system.pipe(&fds));
    defer std.Io.Threaded.closeFd(fds[0]);
    try poller.register(fds[0], 9, .{ .readable = true });
    defer poller.unregister(fds[0]) catch unreachable;
    // Closing here is the condition under test; never defer a second close.
    const written = platform.system.write(fds[1], "x", 1);
    std.Io.Threaded.closeFd(fds[1]);
    var output: [1]Event = undefined;
    var bytes: [1]u8 = undefined;

    try std.testing.expectEqual(@as(isize, 1), written);
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(std.time.ns_per_s, &output));
    try std.testing.expect(output[0].readable);
    try std.testing.expect(output[0].eof);
    try std.testing.expectEqual(@as(isize, 1), platform.system.read(fds[0], &bytes, 1));
    try std.testing.expectEqual(@as(u8, 'x'), bytes[0]);
    try std.testing.expectEqual(@as(isize, 0), platform.system.read(fds[0], &bytes, 1));
}

test "failed registration does not consume capacity or poison the poller" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(std.testing.allocator, 1);
    defer poller.deinit();
    var output: [1]Event = undefined;

    try std.testing.expectError(error.InvalidDescriptor, poller.register(
        std.math.maxInt(i32),
        10,
        .{ .readable = true },
    ));
    try std.testing.expectEqual(@as(usize, 0), try poller.poll(1, &output));
    try poller.wake();
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(0, &output));
    try std.testing.expect(output[0].wakeup);
}

fn exerciseInit(allocator: std.mem.Allocator) !void {
    var poller = try Poller.init(allocator, 4);
    defer poller.deinit();
    try poller.wake();
    var output: [1]Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(0, &output));
}

test "initialization releases every allocation on failure" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseInit, .{});
}
