//! Bounded single-owner native TCP runtime with deadlines and cooperative tasks.
//!
//! The runtime owns its native loop, deadline heap and ready queue. It creates no
//! threads. Serialize all calls, and do not copy an initialized runtime. Task
//! callbacks may submit work, but must not recursively drive or destroy the runtime.
//! Buffers remain borrowed until completion release, including after a deadline.
//! Shutdown cancels operations and freezes admission; the owner must still close
//! sockets, drive native cancellation, consume completions and release their IDs.

const std = @import("std");
const native_backend = @import("native.zig");
const native = native_backend;
const clock_module = @import("clock.zig");
const timers = @import("timer_wheel.zig");
const scheduler_module = @import("scheduler.zig");

pub const IoRuntime = RuntimeWithNative(native_backend);

// Exercise timeout policy with the actual io_uring owner and an injected CQE queue.
fn RuntimeWithNative(comptime backend: type) type {
    return struct {
        const Self = @This();

        pub const Options = struct {
            io: backend.Options = .{},
            ready_capacity: usize = 1024,
            /// Maximum task callbacks executed by one runOnce call; must be positive.
            task_budget: usize = 64,
            clock: clock_module.Clock = .{},
        };

        pub const OperationOptions = struct {
            user_data: usize = 0,
            /// Absolute monotonic nanoseconds, in this runtime's clock epoch.
            /// Use deadlineAfter for checked conversion from a relative timeout.
            deadline_ns: ?u64 = null,
        };

        pub const State = enum {
            running,
            draining,
            /// Tasks and operations are drained. Caller-owned sockets can still be open.
            stopped,
            /// deinit succeeded and released the runtime's storage.
            deinitialized,
        };
        pub const Task = scheduler_module.Scheduler.Task;
        pub const Completion = backend.Completion;
        pub const Error = backend.Error || clock_module.Error || error{
            Reentrant,
            DeadlineOverflow,
            OutstandingTasks,
        };
        pub const InitError = Error || backend.InitError || timers.TimerWheel.InitError ||
            scheduler_module.Scheduler.InitError;

        const Meta = struct {
            id: ?backend.OperationId = null,
            timer: ?timers.TimerId = null,
            delivered: bool = false,
            cancellation_due: bool = false,
            timed_out: bool = false,
        };

        allocator: std.mem.Allocator,
        loop: backend.Loop,
        deadlines: timers.TimerWheel,
        ready: scheduler_module.Scheduler,
        metadata: []Meta,
        deadline_owners: []?backend.OperationId,
        clock: clock_module.Clock,
        last_now_ns: u64,
        task_budget: usize,
        active_operations: usize = 0,
        cancellations_due: usize = 0,
        lifecycle: State = .running,
        driving: bool = false,

        /// Allocates all storage up front. Failure releases partially initialized
        /// resources. The allocator and custom clock context must outlive the runtime.
        pub fn init(allocator: std.mem.Allocator, options: Options) InitError!Self {
            if (options.task_budget == 0) return error.InvalidOptions;
            const initial_now = try options.clock.now();
            var loop = try backend.Loop.init(allocator, options.io);
            errdefer loop.deinit() catch unreachable;
            var deadlines = try timers.TimerWheel.init(allocator, options.io.max_operations);
            errdefer deadlines.deinit();
            var ready = try scheduler_module.Scheduler.init(allocator, .{
                .capacity = options.ready_capacity,
            });
            errdefer ready.deinit() catch unreachable;
            const metadata = try allocator.alloc(Meta, options.io.max_operations);
            errdefer allocator.free(metadata);
            @memset(metadata, .{});
            const deadline_owners = try allocator.alloc(?backend.OperationId, options.io.max_operations);
            @memset(deadline_owners, null);
            return .{
                .allocator = allocator,
                .loop = loop,
                .deadlines = deadlines,
                .ready = ready,
                .metadata = metadata,
                .deadline_owners = deadline_owners,
                .clock = options.clock,
                .last_now_ns = initial_now,
                .task_budget = options.task_budget,
            };
        }

        /// Refuses destruction with open sockets, operations, queued tasks or an active
        /// callback. Failure preserves the runtime so the owner can finish cleanup.
        pub fn deinit(self: *Self) Error!void {
            if (self.lifecycle == .deinitialized) return;
            if (self.driving) return error.Reentrant;
            if (self.active_operations != 0) return error.OutstandingOperations;
            if (self.ready.pendingCount() != 0) return error.OutstandingTasks;
            try self.loop.deinit();
            self.ready.deinit() catch unreachable;
            self.deadlines.deinit();
            self.allocator.free(self.deadline_owners);
            self.allocator.free(self.metadata);
            self.metadata = &.{};
            self.deadline_owners = &.{};
            self.lifecycle = .deinitialized;
        }

        pub fn state(self: *const Self) State {
            return self.lifecycle;
        }

        /// Reads and validates monotonic time without silently accepting clock regressions.
        pub fn now(self: *Self) Error!u64 {
            if (self.lifecycle == .deinitialized) return error.Closed;
            const value = try self.clock.now();
            if (value < self.last_now_ns) return error.ClockRegression;
            self.last_now_ns = value;
            return value;
        }

        pub fn deadlineAfter(self: *Self, duration_ns: u64) Error!u64 {
            return std.math.add(u64, try self.now(), duration_ns) catch error.DeadlineOverflow;
        }

        pub fn listen(
            self: *Self,
            address: backend.Address,
            options: backend.ListenOptions,
        ) Error!backend.Listener {
            try self.checkAdmission();
            return self.loop.listen(address, options);
        }

        pub fn localAddress(self: *Self, socket: backend.Socket) Error!backend.Address {
            if (self.lifecycle == .deinitialized) return error.Closed;
            return self.loop.localAddress(socket);
        }

        pub fn submitAccept(
            self: *Self,
            listener: backend.Listener,
            options: OperationOptions,
        ) Error!backend.OperationId {
            try self.checkAdmission();
            const timer = try self.reserveDeadline(options);
            errdefer self.discardTimer(timer);
            const id = try self.loop.submitAccept(listener, options.user_data);
            self.track(id, timer);
            return id;
        }

        /// Successful connected completions transfer a new stream to the caller.
        /// A failed or cancelled connection leaves no socket for the caller to close.
        pub fn submitConnect(
            self: *Self,
            address: backend.Address,
            options: OperationOptions,
        ) Error!backend.OperationId {
            try self.checkAdmission();
            const timer = try self.reserveDeadline(options);
            errdefer self.discardTimer(timer);
            const id = try self.loop.submitConnect(address, options.user_data);
            self.track(id, timer);
            return id;
        }

        pub fn submitRead(
            self: *Self,
            stream: backend.Stream,
            buffer: []u8,
            options: OperationOptions,
        ) Error!backend.OperationId {
            try self.checkAdmission();
            const timer = try self.reserveDeadline(options);
            errdefer self.discardTimer(timer);
            const id = try self.loop.submitRead(stream, buffer, options.user_data);
            self.track(id, timer);
            return id;
        }

        pub fn submitWrite(
            self: *Self,
            stream: backend.Stream,
            bytes: []const u8,
            options: OperationOptions,
        ) Error!backend.OperationId {
            try self.checkAdmission();
            const timer = try self.reserveDeadline(options);
            errdefer self.discardTimer(timer);
            const id = try self.loop.submitWrite(stream, bytes, options.user_data);
            self.track(id, timer);
            return id;
        }

        /// Requests cancellation without shortening the operation's buffer lifetime.
        /// Once accepted, the native backend retains asynchronous cancellation retries.
        /// Explicit cancellation clears a deadline only after the backend accepts it.
        pub fn cancel(self: *Self, id: backend.OperationId) Error!void {
            const meta = try self.metaFor(id);
            if (meta.delivered) return error.InvalidHandle;
            try self.loop.cancel(id);
            self.discardTimer(meta.timer);
            meta.timer = null;
            if (meta.cancellation_due) self.cancellations_due -= 1;
            meta.cancellation_due = false;
        }

        /// Close a listener or stream, including after shutdown reaches .stopped.
        pub fn close(self: *Self, socket: backend.Socket) Error!void {
            if (self.lifecycle == .deinitialized) return error.Closed;
            return self.loop.close(socket);
        }

        /// Queues an owner-thread callback. Context stays borrowed through its return.
        /// Callback execution is FIFO and bounded by task_budget per runOnce call.
        pub fn enqueue(self: *Self, task: Task) Error!void {
            try self.checkAdmission();
            return self.ready.enqueue(task);
        }

        /// Drives a bounded task batch and backend I/O. The poll wait is capped by the
        /// nearest deadline. Tasks executed during this call force a nonblocking poll,
        /// so a finite ready batch never leads to an unexpected indefinite wait.
        ///
        /// Expiry requests backend cancellation. A resulting cancelled completion is
        /// reported as failure(TimedOut), after backend retirement. A racing success or
        /// other terminal failure wins and is preserved. Deadlines are not hard realtime.
        pub fn runOnce(self: *Self, timeout_ns: ?u64) Error!void {
            try self.runOnceWithDeadline(timeout_ns, null);
        }

        /// Drives the runtime with an absolute upper bound on the backend wait.
        /// The deadline uses this runtime's monotonic clock epoch. Ready tasks run
        /// before the fresh clock snapshot used for both deadline calculations.
        pub fn runOnceUntil(self: *Self, deadline_ns: u64, max_wait_ns: u64) Error!void {
            try self.runOnceWithDeadline(max_wait_ns, deadline_ns);
        }

        fn runOnceWithDeadline(
            self: *Self,
            timeout_ns: ?u64,
            wait_deadline_ns: ?u64,
        ) Error!void {
            if (self.lifecycle == .deinitialized) return error.Closed;
            if (self.driving) return error.Reentrant;
            self.driving = true;
            defer self.driving = false;

            const tasks_run = self.ready.runReady(self.task_budget) catch |err| switch (err) {
                error.Closed => 0,
                error.Reentrant => return error.Reentrant,
            };
            // Task callbacks have returned before this snapshot, so newly admitted
            // operation deadlines and the caller's absolute wait bound use fresh time.
            const before = if (self.deadlines.nextDeadline() != null or wait_deadline_ns != null)
                try self.now()
            else
                self.last_now_ns;
            try self.expireDeadlines(before);

            var wait = timeout_ns;
            if (wait_deadline_ns) |deadline| {
                const remaining = deadline -| before;
                wait = if (wait) |duration| @min(duration, remaining) else remaining;
            }
            if (tasks_run != 0 or self.ready.pendingCount() != 0 or self.lifecycle == .stopped) {
                wait = 0;
            }
            if (self.deadlines.nextDeadline()) |deadline| {
                const remaining = deadline -| before;
                wait = if (wait) |duration| @min(duration, remaining) else remaining;
            }
            _ = try self.loop.runOnce(wait);

            // Polling may have blocked. Never reuse the pre-poll time for a deadline;
            // cancellation retries alone do not depend on a new clock reading.
            const after = if (self.deadlines.nextDeadline() != null)
                try self.now()
            else
                self.last_now_ns;
            try self.expireDeadlines(after);
            self.finishShutdown();
        }

        /// Delivers exactly one backend completion. Timeout never synthesizes an early
        /// completion: borrowed buffers are safe to reuse only after release(id).
        pub fn takeCompleted(self: *Self) Error!?Completion {
            if (self.lifecycle == .deinitialized) return error.Closed;
            var completion = (try self.loop.takeCompleted()) orelse return null;
            const meta = try self.metaFor(completion.id);
            self.discardTimer(meta.timer);
            meta.timer = null;
            meta.delivered = true;
            if (meta.cancellation_due) self.cancellations_due -= 1;
            meta.cancellation_due = false;
            if (meta.timed_out and completion.result == .cancelled) {
                completion.result = .{ .failure = error.TimedOut };
            }
            return completion;
        }

        pub fn release(self: *Self, id: backend.OperationId) Error!void {
            const meta = try self.metaFor(id);
            if (!meta.delivered) return error.InvalidHandle;
            try self.loop.release(id);
            meta.* = .{};
            self.active_operations -= 1;
            self.finishShutdown();
        }

        /// Freezes admission and requests cancellation of every undelivered operation.
        /// Drive queued tasks and release each completion until .stopped. Shutdown does
        /// not close sockets: close them before deinit, including any newly delivered
        /// accepted or connected streams. OpenSockets leaves the runtime usable for cleanup.
        /// Repeated calls retry cancellations that previously failed.
        pub fn beginShutdown(self: *Self) Error!void {
            if (self.lifecycle == .deinitialized) return error.Closed;
            if (self.lifecycle == .running) {
                self.lifecycle = .draining;
                self.ready.beginShutdown();
            }
            var first_error: ?Error = null;
            for (self.metadata) |*meta| {
                const id = meta.id orelse continue;
                if (meta.delivered) continue;
                self.loop.cancel(id) catch |err| {
                    // A terminal completion may already be queued on either backend.
                    if (!isTerminalCancellation(err)) {
                        first_error = first_error orelse err;
                        continue;
                    }
                };
                self.discardTimer(meta.timer);
                meta.timer = null;
                if (meta.cancellation_due) self.cancellations_due -= 1;
                meta.cancellation_due = false;
            }
            self.finishShutdown();
            if (first_error) |err| return err;
        }

        fn checkAdmission(self: *const Self) Error!void {
            if (self.lifecycle != .running) return error.Closed;
        }

        fn reserveDeadline(self: *Self, options: OperationOptions) Error!?timers.TimerId {
            const deadline = options.deadline_ns orelse return null;
            return try self.deadlines.schedule(deadline, 0);
        }

        fn discardTimer(self: *Self, timer: ?timers.TimerId) void {
            if (timer) |id| {
                _ = self.deadlines.cancel(id);
                self.deadline_owners[id.index] = null;
            }
        }

        fn track(self: *Self, id: backend.OperationId, timer: ?timers.TimerId) void {
            std.debug.assert(id.slot < self.metadata.len and self.metadata[id.slot].id == null);
            self.metadata[id.slot] = .{ .id = id, .timer = timer };
            if (timer) |value| self.deadline_owners[value.index] = id;
            self.active_operations += 1;
        }

        fn metaFor(self: *Self, id: backend.OperationId) Error!*Meta {
            if (self.lifecycle == .deinitialized or id.slot >= self.metadata.len) {
                return error.InvalidHandle;
            }
            const meta = &self.metadata[id.slot];
            if (meta.id == null or !std.meta.eql(meta.id.?, id)) return error.InvalidHandle;
            return meta;
        }

        fn expireDeadlines(self: *Self, current_ns: u64) Error!void {
            var expired: [32]timers.Expiration = undefined;
            while (true) {
                const batch = try self.deadlines.advance(current_ns, &expired);
                for (batch) |expiration| {
                    const id = self.deadline_owners[expiration.id.index] orelse continue;
                    self.deadline_owners[expiration.id.index] = null;
                    const meta = try self.metaFor(id);
                    if (meta.timer == null or !std.meta.eql(meta.timer.?, expiration.id)) continue;
                    meta.timer = null;
                    meta.cancellation_due = true;
                    self.cancellations_due += 1;
                }
                if (batch.len != expired.len) break;
            }

            // Retain cancellation intent on poller errors. The next drive retries it,
            // instead of silently losing a deadline whose heap entry already expired.
            if (self.cancellations_due == 0) return;
            var first_error: ?Error = null;
            for (self.metadata) |*meta| {
                if (!meta.cancellation_due) continue;
                self.loop.cancel(meta.id.?) catch |err| {
                    if (isTerminalCancellation(err)) {
                        meta.cancellation_due = false;
                        self.cancellations_due -= 1;
                        continue;
                    }
                    first_error = first_error orelse err;
                    continue;
                };
                // Accepted cancellation transfers retry ownership to the native loop,
                // including asynchronous cancel-CQE failure after this timer is gone.
                meta.cancellation_due = false;
                self.cancellations_due -= 1;
                meta.timed_out = true;
            }
            if (first_error) |err| return err;
        }

        fn isTerminalCancellation(err: anyerror) bool {
            // Native loops intentionally retain their platform-specific error sets.
            return err == error.InvalidHandle or err == error.InvalidOperation;
        }

        fn finishShutdown(self: *Self) void {
            if (self.lifecycle == .draining and self.active_operations == 0 and
                self.ready.state() == .stopped)
            {
                self.lifecycle = .stopped;
            }
        }
    };
}

const CancellationTestBackend = struct {
    const uring_native = @import("native_uring.zig");
    pub const Loop = uring_native.cancellation_testing.Loop;
    pub const Options = uring_native.Options;
    pub const Error = uring_native.Error;
    pub const InitError = uring_native.InitError;
    pub const Completion = uring_native.Completion;
    pub const OperationId = uring_native.OperationId;
    pub const Address = uring_native.Address;
    pub const Socket = uring_native.Socket;
    pub const Stream = uring_native.Stream;
    pub const Listener = uring_native.Listener;
    pub const ListenOptions = uring_native.ListenOptions;
};

test "runtime timeout retains native retry ownership after an accepted cancel CQE fails" {
    const Runtime = RuntimeWithNative(CancellationTestBackend);
    for ([_]bool{ false, true }) |target_succeeds| {
        var clock: TestClock = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{
            .io = .{ .max_sockets = 1, .max_operations = 1, .event_batch = 1 },
            .clock = clock.clock(),
        });
        defer runtime.deinit() catch unreachable;
        runtime.loop.sockets[0].state = .stream;
        runtime.loop.free_socket = null;
        const stream: CancellationTestBackend.Stream = .{
            .instance = runtime.loop.identity,
            .slot = 0,
            .generation = runtime.loop.sockets[0].generation,
        };
        var buffer: [8]u8 = @splat(0xa5);
        const id = try runtime.submitRead(stream, &buffer, .{
            .user_data = 72,
            .deadline_ns = 10,
        });
        clock.value = 10;
        try runtime.runOnce(0);
        try std.testing.expectEqual(@as(usize, 1), runtime.loop.ring.cancel_submissions);
        try std.testing.expectEqual(@as(?u64, null), runtime.deadlines.nextDeadline());
        try std.testing.expect(runtime.metadata[id.slot].timed_out);
        try std.testing.expectError(error.InvalidHandle, runtime.release(id));

        // The request was accepted above; failure arrives asynchronously here.
        runtime.loop.ring.complete(id, true, -11);
        try runtime.runOnce(null);
        try std.testing.expectEqual(@as(?Runtime.Completion, null), try runtime.takeCompleted());
        try std.testing.expectEqual(@as(usize, 1), runtime.active_operations);
        try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0xa5)), &buffer);

        // HTTP's error path begins shutdown, while its ordinary path drives again.
        // Neither needs to reconstruct the expired timer or duplicate a cancel.
        try runtime.beginShutdown();
        try runtime.beginShutdown();
        try std.testing.expectEqual(@as(usize, 1), runtime.loop.ring.cancel_submissions);
        try runtime.runOnce(null);
        try std.testing.expectEqual(@as(usize, 2), runtime.loop.ring.cancel_submissions);
        runtime.loop.ring.complete(id, false, if (target_succeeds) 3 else -125);
        try runtime.runOnce(null);
        try std.testing.expectEqual(@as(?Runtime.Completion, null), try runtime.takeCompleted());
        try std.testing.expectError(error.InvalidHandle, runtime.release(id));
        runtime.loop.ring.complete(id, true, if (target_succeeds) -2 else 0);
        try runtime.runOnce(null);
        const completion = (try runtime.takeCompleted()).?;
        try std.testing.expectEqual(id, completion.id);
        try std.testing.expectEqual(@as(usize, 72), completion.user_data);
        if (target_succeeds) {
            try std.testing.expectEqual(@as(usize, 3), completion.result.read.bytes);
        } else {
            try std.testing.expectEqual(error.TimedOut, completion.result.failure);
        }
        try runtime.release(id);
        try std.testing.expectEqual(Runtime.State.stopped, runtime.state());
        try std.testing.expectEqual(@as(?Runtime.Completion, null), try runtime.takeCompleted());
        try std.testing.expectEqual(@as(u32, 0), runtime.loop.ring.outstanding_count);
    }
}

const TestClock = struct {
    value: u64 = 0,
    unavailable: bool = false,
    calls: usize = 0,

    fn read(context: ?*anyopaque) clock_module.Error!u64 {
        const self: *TestClock = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.unavailable) return error.ClockUnavailable;
        return self.value;
    }

    fn clock(self: *TestClock) clock_module.Clock {
        return .{ .context = self, .read = read };
    }
};

const TestOwner = struct {
    runtime: IoRuntime,
    sockets: [8]?native.Socket = @splat(null),

    fn init(clock: clock_module.Clock) IoRuntime.InitError!TestOwner {
        return .{ .runtime = try IoRuntime.init(std.testing.allocator, .{
            .io = .{ .max_sockets = 8, .max_operations = 8, .event_batch = 2 },
            .ready_capacity = 4,
            .task_budget = 2,
            .clock = clock,
        }) };
    }

    fn own(self: *TestOwner, socket: native.Socket) void {
        for (&self.sockets) |*entry| {
            if (entry.* == null) {
                entry.* = socket;
                return;
            }
        }
        unreachable;
    }

    fn listen(self: *TestOwner) !native.Listener {
        const listener = try self.runtime.listen(try native.Address.parse("127.0.0.1", 0), .{});
        self.own(listener);
        return listener;
    }

    fn wait(self: *TestOwner) !native.Completion {
        for (0..100) |_| {
            if (try self.runtime.takeCompleted()) |completion| return completion;
            try self.runtime.runOnce(10 * std.time.ns_per_ms);
        }
        return error.TestCompletionTimeout;
    }

    fn connectPair(self: *TestOwner) !struct { client: native.Stream, server: native.Stream } {
        const listener = try self.listen();
        _ = try self.runtime.submitAccept(listener, .{ .user_data = 1 });
        _ = try self.runtime.submitConnect(
            try self.runtime.localAddress(listener),
            .{ .user_data = 2 },
        );
        var client: ?native.Stream = null;
        var server: ?native.Stream = null;
        for (0..2) |_| {
            const completion = try self.wait();
            defer self.runtime.release(completion.id) catch unreachable;
            switch (completion.result) {
                .accepted => |accepted| {
                    self.own(accepted.stream);
                    server = accepted.stream;
                },
                .connected => |stream| {
                    self.own(stream);
                    client = stream;
                },
                .failure => |err| return err,
                else => return error.UnexpectedTestCompletion,
            }
        }
        return .{ .client = client.?, .server = server.? };
    }

    fn deinit(self: *TestOwner) void {
        for (&self.sockets) |*entry| {
            if (entry.*) |socket| {
                self.runtime.close(socket) catch @panic("Test socket close failed");
                entry.* = null;
            }
        }
        self.runtime.beginShutdown() catch @panic("Test shutdown failed");
        for (0..100) |_| {
            while (self.runtime.takeCompleted() catch unreachable) |completion| {
                switch (completion.result) {
                    .accepted => |accepted| self.runtime.close(accepted.stream) catch unreachable,
                    .connected => |stream| self.runtime.close(stream) catch unreachable,
                    else => {},
                }
                self.runtime.release(completion.id) catch unreachable;
            }
            if (self.runtime.active_operations == 0 and self.runtime.ready.pendingCount() == 0) {
                break;
            }
            self.runtime.runOnce(10 * std.time.ns_per_ms) catch unreachable;
        }
        self.runtime.deinit() catch @panic("Test runtime did not drain");
    }
};

test "runtime expires accept only after native cancellation retires" {
    if (!native.is_supported) return error.SkipZigTest;
    var clock: TestClock = .{};
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    const listener = try owner.listen();
    const id = try owner.runtime.submitAccept(listener, .{ .user_data = 123, .deadline_ns = 10 });
    try std.testing.expectError(error.InvalidHandle, owner.runtime.release(id));
    clock.value = 10;
    try owner.runtime.runOnce(0);

    const completion = try owner.wait();
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(@as(usize, 123), completion.user_data);
    try std.testing.expectEqual(error.TimedOut, completion.result.failure);
    try std.testing.expectError(error.OutstandingOperations, owner.runtime.deinit());
    try owner.runtime.release(id);
    try std.testing.expectError(error.InvalidHandle, owner.runtime.release(id));
}

test "runtime explicit cancellation stays cancelled and timer cannot cancel a replacement" {
    if (!native.is_supported) return error.SkipZigTest;
    var clock: TestClock = .{};
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    const listener = try owner.listen();
    const first = try owner.runtime.submitAccept(listener, .{ .deadline_ns = 10 });
    try owner.runtime.cancel(first);
    const cancelled = try owner.wait();
    try std.testing.expectEqual(first, cancelled.id);
    try std.testing.expect(cancelled.result == .cancelled);
    try owner.runtime.release(first);

    const replacement = try owner.runtime.submitAccept(listener, .{ .deadline_ns = 20 });
    clock.value = 10;
    try owner.runtime.runOnce(0);
    try std.testing.expectEqual(@as(?native.Completion, null), try owner.runtime.takeCompleted());
    try std.testing.expectError(error.InvalidHandle, owner.runtime.cancel(first));
    clock.value = 20;
    const completed = try owner.wait();
    try std.testing.expectEqual(replacement, completed.id);
    try std.testing.expectEqual(error.TimedOut, completed.result.failure);
    try owner.runtime.release(replacement);
}

test "runtime active connect and borrowed I/O complete before their deadlines" {
    if (!native.is_supported) return error.SkipZigTest;
    var clock: TestClock = .{};
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    const pair = try owner.connectPair();
    var buffer: [32]u8 = undefined;
    const read_id = try owner.runtime.submitRead(pair.server, &buffer, .{ .deadline_ns = 100 });
    const write_id = try owner.runtime.submitWrite(pair.client, "hello", .{ .deadline_ns = 100 });
    for (0..2) |_| {
        const completion = try owner.wait();
        defer owner.runtime.release(completion.id) catch unreachable;
        if (std.meta.eql(completion.id, read_id)) {
            try std.testing.expectEqual(@as(usize, 5), completion.result.read.bytes);
            try std.testing.expectEqualStrings("hello", buffer[0..5]);
        } else {
            try std.testing.expectEqual(write_id, completion.id);
            try std.testing.expectEqual(@as(usize, 5), completion.result.write);
        }
    }
    clock.value = 100;
    try owner.runtime.runOnce(0);
    try std.testing.expectEqual(@as(?native.Completion, null), try owner.runtime.takeCompleted());
}

test "runtime rejected submissions roll back deadline capacity" {
    if (!native.is_supported) return error.SkipZigTest;
    var clock: TestClock = .{};
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    var buffer: [1]u8 = undefined;
    const invalid: native.Stream = .{ .instance = 0, .slot = 0, .generation = 0 };
    for (0..16) |_| {
        try std.testing.expectError(error.InvalidHandle, owner.runtime.submitRead(
            invalid,
            &buffer,
            .{ .deadline_ns = 10 },
        ));
    }
    try std.testing.expectEqual(@as(usize, 0), owner.runtime.active_operations);
    try std.testing.expectEqual(@as(?u64, null), owner.runtime.deadlines.nextDeadline());
    const listener = try owner.listen();
    _ = try owner.runtime.submitAccept(listener, .{ .deadline_ns = 10 });
    try owner.runtime.beginShutdown();
    try std.testing.expectEqual(IoRuntime.State.draining, owner.runtime.state());
    try std.testing.expectError(error.Closed, owner.runtime.submitAccept(listener, .{}));
    const completion = try owner.wait();
    try std.testing.expect(completion.result == .cancelled);
    try owner.runtime.release(completion.id);
    try std.testing.expectEqual(IoRuntime.State.stopped, owner.runtime.state());
}

test "runtime task budget and reentrancy protect the native owner" {
    if (!native.is_supported) return error.SkipZigTest;
    const Harness = struct {
        runtime: *IoRuntime,
        count: usize = 0,
        failure: ?IoRuntime.Error = null,

        fn callback(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
            self.runtime.runOnce(0) catch |err| {
                if (err != error.Reentrant) self.failure = err;
            };
            self.runtime.deinit() catch |err| {
                if (err != error.Reentrant) self.failure = err;
            };
            if (self.count < 5) {
                self.runtime.enqueue(.{ .callback = callback, .context = self }) catch |err| {
                    self.failure = err;
                };
            }
        }
    };
    var owner = try TestOwner.init(.{});
    defer owner.deinit();
    var harness: Harness = .{ .runtime = &owner.runtime };
    try owner.runtime.enqueue(.{ .callback = Harness.callback, .context = &harness });
    try std.testing.expectError(error.OutstandingTasks, owner.runtime.deinit());
    try owner.runtime.runOnce(null);
    try std.testing.expectEqual(@as(usize, 2), harness.count);
    try owner.runtime.runOnce(null);
    try std.testing.expectEqual(@as(usize, 4), harness.count);
    try owner.runtime.runOnce(null);
    try std.testing.expectEqual(@as(usize, 5), harness.count);
    try std.testing.expectEqual(@as(?IoRuntime.Error, null), harness.failure);
}

test "runtime untimed polling and ready tasks do not require an available clock" {
    if (!native.is_supported) return error.SkipZigTest;
    const Callback = struct {
        fn run(context: ?*anyopaque) void {
            const ran: *bool = @ptrCast(@alignCast(context.?));
            ran.* = true;
        }
    };
    var clock: TestClock = .{};
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    const listener = try owner.listen();
    _ = try owner.runtime.submitAccept(listener, .{});
    var ran = false;
    try owner.runtime.enqueue(.{ .callback = Callback.run, .context = &ran });
    clock.unavailable = true;
    defer clock.unavailable = false;

    try owner.runtime.runOnce(null);
    try std.testing.expect(ran);
    try owner.runtime.runOnce(0);
    try std.testing.expectEqual(@as(?native.Completion, null), try owner.runtime.takeCompleted());
    try std.testing.expectError(error.ClockUnavailable, owner.runtime.now());
}

test "absolute wait deadline shares the runtime operation-deadline clock snapshot" {
    if (!native.is_supported) return error.SkipZigTest;
    var clock: TestClock = .{};
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    const listener = try owner.listen();
    _ = try owner.runtime.submitAccept(listener, .{ .deadline_ns = 100 });
    clock.calls = 0;

    try owner.runtime.runOnceUntil(0, 20_000_000);

    try std.testing.expectEqual(@as(usize, 2), clock.calls);
}

test "absolute wait deadline reads the clock once without operation timers" {
    if (!native.is_supported) return error.SkipZigTest;
    var clock: TestClock = .{};
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    clock.calls = 0;

    try owner.runtime.runOnceUntil(0, 20_000_000);

    try std.testing.expectEqual(@as(usize, 1), clock.calls);
}

test "runtime deadlines admitted by tasks use fresh time after the callback" {
    if (!native.is_supported) return error.SkipZigTest;
    const Callback = struct {
        runtime: *IoRuntime,
        clock: *TestClock,
        listener: native.Listener,
        id: ?native.OperationId = null,
        failure: ?IoRuntime.Error = null,

        fn run(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.id = self.runtime.submitAccept(self.listener, .{ .deadline_ns = 10 }) catch |err| {
                self.failure = err;
                return;
            };
            self.clock.value = 10;
        }
    };
    var clock: TestClock = .{};
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    var callback: Callback = .{
        .runtime = &owner.runtime,
        .clock = &clock,
        .listener = try owner.listen(),
    };
    try owner.runtime.enqueue(.{ .callback = Callback.run, .context = &callback });

    try owner.runtime.runOnce(null);
    try std.testing.expectEqual(@as(?IoRuntime.Error, null), callback.failure);
    try std.testing.expectEqual(@as(?u64, null), owner.runtime.deadlines.nextDeadline());
    const completion = try owner.wait();
    try std.testing.expectEqual(callback.id.?, completion.id);
    try std.testing.expectEqual(error.TimedOut, completion.result.failure);
    try owner.runtime.release(completion.id);
}

test "runtime clock regression and relative deadline overflow are explicit" {
    if (!native.is_supported) return error.SkipZigTest;
    var clock: TestClock = .{ .value = 10 };
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    try std.testing.expectEqual(@as(u64, 15), try owner.runtime.deadlineAfter(5));
    try std.testing.expectError(
        error.DeadlineOverflow,
        owner.runtime.deadlineAfter(std.math.maxInt(u64)),
    );
    const listener = try owner.listen();
    _ = try owner.runtime.submitAccept(listener, .{ .deadline_ns = 100 });
    clock.value = 9;
    try std.testing.expectError(error.ClockRegression, owner.runtime.runOnce(0));
    clock.value = 10;
    try owner.runtime.runOnce(0);
}

test "pending reads keep the first cancellation cause across deadline and repeated shutdown" {
    if (!native.is_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |expire_first| {
        var clock: TestClock = .{};
        var buffers: [2][16]u8 = @splat(@splat(0xa5));
        var owner = try TestOwner.init(clock.clock());
        defer owner.deinit();
        const runtime = &owner.runtime;
        const pair = try owner.connectPair();
        const explicit = try runtime.submitRead(pair.client, &buffers[0], .{ .deadline_ns = 10 });
        const other = try runtime.submitRead(pair.server, &buffers[1], .{ .deadline_ns = 10 });
        try runtime.runOnce(0);
        try runtime.cancel(explicit);

        // Both orders observe the same clock value. Only driving the timer before
        // shutdown should turn the second cancellation into a timeout.
        clock.value = 10;
        if (expire_first) try runtime.runOnce(0);
        try runtime.beginShutdown();
        try runtime.beginShutdown();
        try runtime.runOnce(0);
        try std.testing.expectError(error.Closed, runtime.submitWrite(pair.client, "x", .{}));
        try std.testing.expectError(error.InvalidHandle, runtime.release(explicit));
        try std.testing.expectError(error.InvalidHandle, runtime.release(other));

        for (0..2) |index| {
            const completion = try owner.wait();
            defer runtime.release(completion.id) catch unreachable;
            if (std.meta.eql(completion.id, explicit)) {
                try std.testing.expect(completion.result == .cancelled);
            } else {
                try std.testing.expectEqual(other, completion.id);
                if (expire_first) {
                    try std.testing.expect(completion.result == .failure);
                    try std.testing.expectEqual(error.TimedOut, completion.result.failure);
                } else {
                    try std.testing.expect(completion.result == .cancelled);
                }
            }
            try std.testing.expectEqual(IoRuntime.State.draining, runtime.state());
            if (index == 0) try runtime.beginShutdown();
        }
        try std.testing.expectEqual(IoRuntime.State.stopped, runtime.state());
        try std.testing.expectEqual(@as(?native.Completion, null), try runtime.takeCompleted());
        try std.testing.expectEqualDeep(@as([2][16]u8, @splat(@splat(0xa5))), buffers);
    }
}

test "runtime native read timeout retains the operation until completion release" {
    if (!native.is_supported) return error.SkipZigTest;
    var clock: TestClock = .{};
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    const pair = try owner.connectPair();
    var buffer: [16]u8 = @splat(0xa5);
    const id = try owner.runtime.submitRead(pair.server, &buffer, .{ .deadline_ns = 10 });
    clock.value = 10;
    try owner.runtime.runOnce(0);
    try std.testing.expectError(error.InvalidHandle, owner.runtime.release(id));
    const completion = try owner.wait();
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(error.TimedOut, completion.result.failure);
    try owner.runtime.release(id);
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xa5)), &buffer);
}

test "runtime preserves terminal native success when its undelivered deadline expires" {
    if (!native.is_supported) return error.SkipZigTest;
    var clock: TestClock = .{};
    var owner = try TestOwner.init(clock.clock());
    defer owner.deinit();
    const pair = try owner.connectPair();
    const id = try owner.runtime.submitWrite(pair.client, "hello", .{ .deadline_ns = 10 });
    // Retire native I/O without consuming its completion, then advance time. This
    // models an owner observing a successful completion after its deadline passed.
    _ = try owner.runtime.loop.runOnce(100 * std.time.ns_per_ms);
    clock.value = 10;
    try owner.runtime.runOnce(0);
    const completion = try owner.wait();
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(@as(usize, 5), completion.result.write);
    try owner.runtime.release(id);
}

test "runtime deadline caps an otherwise indefinite native poll" {
    if (!native.is_supported) return error.SkipZigTest;
    var owner = try TestOwner.init(.{});
    defer owner.deinit();
    const listener = try owner.listen();
    const deadline = try owner.runtime.deadlineAfter(std.time.ns_per_ms);
    const id = try owner.runtime.submitAccept(listener, .{ .deadline_ns = deadline });
    try owner.runtime.runOnce(null);
    try std.testing.expect(try owner.runtime.now() >= deadline);
    const completion = try owner.wait();
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(error.TimedOut, completion.result.failure);
    try owner.runtime.release(id);
}

test "runtime partial initialization is leak free at every allocation failure" {
    if (!native.is_supported) return error.SkipZigTest;
    const Harness = struct {
        fn exercise(allocator: std.mem.Allocator) !void {
            var runtime = try IoRuntime.init(allocator, .{
                .io = .{ .max_sockets = 4, .max_operations = 4, .event_batch = 2 },
                .ready_capacity = 2,
            });
            defer runtime.deinit() catch unreachable;
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.exercise, .{});
}

test "runtime operation deadlines and tasks allocate nothing after initialization" {
    if (!native.is_supported) return error.SkipZigTest;
    const Harness = struct {
        fn callback(context: ?*anyopaque) void {
            const counter: *usize = @ptrCast(@alignCast(context.?));
            counter.* += 1;
        }
    };
    var clock: TestClock = .{};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var runtime = try IoRuntime.init(failing.allocator(), .{
        .io = .{ .max_sockets = 4, .max_operations = 4, .event_batch = 2 },
        .ready_capacity = 2,
        .clock = clock.clock(),
    });
    defer runtime.deinit() catch unreachable;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    const listener = try runtime.listen(try native.Address.parse("127.0.0.1", 0), .{});
    defer runtime.close(listener) catch unreachable;
    const id = try runtime.submitAccept(listener, .{ .deadline_ns = 1 });
    var counter: usize = 0;
    try runtime.enqueue(.{ .callback = Harness.callback, .context = &counter });
    clock.value = 1;
    var completed = false;
    for (0..100) |_| {
        try runtime.runOnce(10 * std.time.ns_per_ms);
        if (try runtime.takeCompleted()) |completion| {
            try std.testing.expectEqual(id, completion.id);
            try std.testing.expectEqual(error.TimedOut, completion.result.failure);
            try runtime.release(completion.id);
            completed = true;
            break;
        }
    }
    try std.testing.expect(completed);
    try std.testing.expectEqual(@as(usize, 1), counter);
    try runtime.beginShutdown();
    try std.testing.expectEqual(IoRuntime.State.stopped, runtime.state());
}
