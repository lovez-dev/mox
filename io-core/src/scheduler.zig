//! Bounded FIFO task scheduling for one cooperative event-loop owner.
//!
//! No threads are created and no operation allocates after init. All access,
//! including observations, must be serialized by the owner. Do not copy an
//! initialized Scheduler or move it while a method or callback is executing.
//! The allocator must outlive the scheduler. Callbacks run inline on the caller.

const std = @import("std");

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    tasks: []Task,
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,
    lifecycle: State = .running,
    running_ready: bool = false,

    pub const Options = struct {
        /// Positive number of queued tasks; an executing callback uses no slot.
        capacity: usize = 1024,
    };

    /// Copied into the queue, but callback code and context remain borrowed until
    /// callback returns. A rejected enqueue retains nothing. Callbacks must return
    /// normally: they cannot throw errors, unwind, or destroy/reinitialize/move
    /// this scheduler. Handle failures inside the callback. Blocking callbacks
    /// block the owner; the budget bounds callback count, not elapsed time.
    pub const Task = struct {
        callback: *const fn (?*anyopaque) void,
        context: ?*anyopaque = null,
    };

    pub const State = enum {
        running,
        draining,
        stopped,
        deinitialized,
    };

    pub const InitError = std.mem.Allocator.Error || error{ InvalidCapacity, SizeOverflow };
    pub const EnqueueError = error{ Closed, CapacityExceeded };
    pub const RunError = error{ Closed, Reentrant };
    pub const DeinitError = error{ OutstandingTasks, Reentrant };

    /// Validates storage size before the single allocation. Failure leaves no
    /// partially owned storage or scheduler requiring deinit.
    pub fn init(allocator: std.mem.Allocator, options: Options) InitError!Scheduler {
        if (options.capacity == 0) {
            return error.InvalidCapacity;
        }
        _ = std.math.mul(usize, @sizeOf(Task), options.capacity) catch {
            return error.SizeOverflow;
        };
        return .{
            .allocator = allocator,
            .tasks = try allocator.alloc(Task, options.capacity),
        };
    }

    /// Refuses destruction during runReady (Reentrant takes precedence) or with
    /// queued tasks. Failure changes nothing. Idle running/stopped instances may
    /// be freed directly. Success is idempotent; observations, beginShutdown, and
    /// rejected enqueue/runReady remain safe on this instance until reinit.
    pub fn deinit(self: *Scheduler) DeinitError!void {
        if (self.running_ready) {
            return error.Reentrant;
        }
        if (self.lifecycle == .deinitialized) {
            return;
        }
        if (self.count != 0) {
            return error.OutstandingTasks;
        }
        self.allocator.free(self.tasks);
        self.tasks = &.{};
        self.head = 0;
        self.tail = 0;
        self.lifecycle = .deinitialized;
    }

    /// Appends in O(1), including from callbacks while running. Closed takes
    /// precedence over CapacityExceeded. Rejection does not change the queue.
    pub fn enqueue(self: *Scheduler, task: Task) EnqueueError!void {
        if (self.lifecycle != .running) {
            return error.Closed;
        }
        if (self.count == self.tasks.len) {
            return error.CapacityExceeded;
        }
        self.tasks[self.tail] = task;
        self.tail = self.nextIndex(self.tail);
        self.count += 1;
    }

    /// Executes up to budget callbacks in FIFO order, including tasks appended by
    /// callbacks. Zero budget does no work. Recursive calls always return Reentrant,
    /// even with zero budget or after beginShutdown. Stopped/deinitialized instances
    /// return Closed; an empty running instance returns zero. The call delivering
    /// the last draining task returns its executed count before later calls close.
    pub fn runReady(self: *Scheduler, budget: usize) RunError!usize {
        if (self.running_ready) {
            return error.Reentrant;
        }
        if (self.lifecycle == .stopped or self.lifecycle == .deinitialized) {
            return error.Closed;
        }
        self.running_ready = true;
        defer {
            self.running_ready = false;
            self.finishShutdownIfDrained();
        }

        var executed: usize = 0;
        while (executed < budget and self.count != 0) {
            const task = self.tasks[self.head];
            // Release the slot before calling user code so a full queue can
            // accept a replacement without overwriting the active task record.
            self.tasks[self.head] = undefined;
            self.head = self.nextIndex(self.head);
            self.count -= 1;
            task.callback(task.context);
            executed += 1;
        }
        return executed;
    }

    /// Number waiting, excluding the callback currently executing.
    pub fn pendingCount(self: *const Scheduler) usize {
        return self.count;
    }

    /// Idempotently freezes enqueue without invoking callbacks. Keep calling
    /// runReady to drain existing tasks. May be called inside a callback; stopped
    /// is reached only when no queued task or executing callback remains.
    pub fn beginShutdown(self: *Scheduler) void {
        if (self.lifecycle == .running) {
            self.lifecycle = .draining;
            self.finishShutdownIfDrained();
        }
    }

    pub fn state(self: *const Scheduler) State {
        return self.lifecycle;
    }

    fn nextIndex(self: *const Scheduler, index: usize) usize {
        return if (index == self.tasks.len - 1) 0 else index + 1;
    }

    fn finishShutdownIfDrained(self: *Scheduler) void {
        if (self.lifecycle == .draining and self.count == 0 and !self.running_ready) {
            self.lifecycle = .stopped;
        }
    }
};

const TestRecord = struct {
    output: []usize,
    length: *usize,
    value: usize,

    fn callback(context: ?*anyopaque) void {
        const self: *TestRecord = @ptrCast(@alignCast(context.?));
        self.output[self.length.*] = self.value;
        self.length.* += 1;
    }

    fn task(self: *TestRecord) Scheduler.Task {
        return .{ .callback = callback, .context = self };
    }
};

fn ignoreContext(_: ?*anyopaque) void {}

test "FIFO order survives ring wrapping and full capacity rejection" {
    var scheduler = try Scheduler.init(std.testing.allocator, .{ .capacity = 3 });
    defer scheduler.deinit() catch unreachable;
    var output: [5]usize = undefined;
    var length: usize = 0;
    var records: [5]TestRecord = undefined;
    for (&records, 0..) |*record, index| {
        record.* = .{ .output = &output, .length = &length, .value = index };
    }

    try std.testing.expectEqual(Scheduler.State.running, scheduler.state());
    try std.testing.expectEqual(@as(usize, 0), try scheduler.runReady(10));
    for (records[0..3]) |*record| {
        try scheduler.enqueue(record.task());
    }
    try std.testing.expectError(error.CapacityExceeded, scheduler.enqueue(records[3].task()));
    try std.testing.expectEqual(@as(usize, 0), try scheduler.runReady(0));
    try std.testing.expectEqual(@as(usize, 3), scheduler.pendingCount());
    try std.testing.expectEqual(@as(usize, 2), try scheduler.runReady(2));
    try scheduler.enqueue(records[3].task());
    try scheduler.enqueue(records[4].task());
    try std.testing.expectEqual(@as(usize, 3), try scheduler.runReady(20));

    try std.testing.expectEqual(@as(usize, 5), length);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4 }, &output);
    try std.testing.expectEqual(@as(usize, 0), scheduler.pendingCount());
}

test "callback enqueue reuses a full queue slot and follows waiting tasks" {
    const Harness = struct {
        scheduler: *Scheduler,
        record: TestRecord,
        followup: Scheduler.Task,
        enqueue_error: ?Scheduler.EnqueueError = null,

        fn callback(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            TestRecord.callback(&self.record);
            self.scheduler.enqueue(self.followup) catch |err| {
                self.enqueue_error = err;
            };
        }
    };
    var scheduler = try Scheduler.init(std.testing.allocator, .{ .capacity = 2 });
    defer scheduler.deinit() catch unreachable;
    var output: [3]usize = undefined;
    var length: usize = 0;
    var second: TestRecord = .{ .output = &output, .length = &length, .value = 2 };
    var third: TestRecord = .{ .output = &output, .length = &length, .value = 3 };
    var harness: Harness = .{
        .scheduler = &scheduler,
        .record = .{ .output = &output, .length = &length, .value = 1 },
        .followup = third.task(),
    };

    try scheduler.enqueue(.{ .callback = Harness.callback, .context = &harness });
    try scheduler.enqueue(second.task());
    try std.testing.expectEqual(@as(usize, 3), try scheduler.runReady(3));
    try std.testing.expectEqual(@as(?Scheduler.EnqueueError, null), harness.enqueue_error);
    try std.testing.expectEqual(@as(usize, 3), length);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3 }, &output);
}

test "self rescheduling is bounded by each call budget" {
    const Harness = struct {
        scheduler: *Scheduler,
        calls: usize = 0,
        reschedule: bool = true,

        fn callback(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            if (self.reschedule) {
                self.scheduler.enqueue(.{ .callback = callback, .context = self }) catch unreachable;
            }
        }
    };
    var scheduler = try Scheduler.init(std.testing.allocator, .{ .capacity = 1 });
    defer scheduler.deinit() catch unreachable;
    var harness: Harness = .{ .scheduler = &scheduler };
    try scheduler.enqueue(.{ .callback = Harness.callback, .context = &harness });

    try std.testing.expectEqual(@as(usize, 7), try scheduler.runReady(7));
    try std.testing.expectEqual(@as(usize, 7), harness.calls);
    try std.testing.expectEqual(@as(usize, 1), scheduler.pendingCount());
    try std.testing.expectEqual(@as(usize, 2), try scheduler.runReady(2));
    try std.testing.expectEqual(@as(usize, 9), harness.calls);
    harness.reschedule = false;
    try std.testing.expectEqual(@as(usize, 1), try scheduler.runReady(10));
    try std.testing.expectEqual(@as(usize, 10), harness.calls);
    try std.testing.expectEqual(@as(usize, 0), scheduler.pendingCount());
}

test "recursive run and deinit are rejected even with no queued tasks" {
    const Harness = struct {
        scheduler: *Scheduler,
        run_error: ?Scheduler.RunError = null,
        deinit_error: ?Scheduler.DeinitError = null,
        pending: usize = 1,
        observed_state: Scheduler.State = .stopped,

        fn callback(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.pending = self.scheduler.pendingCount();
            _ = self.scheduler.runReady(0) catch |err| {
                self.run_error = err;
            };
            self.scheduler.deinit() catch |err| {
                self.deinit_error = err;
            };
            self.observed_state = self.scheduler.state();
        }
    };
    var scheduler = try Scheduler.init(std.testing.allocator, .{ .capacity = 1 });
    defer scheduler.deinit() catch unreachable;
    var harness: Harness = .{ .scheduler = &scheduler };
    try scheduler.enqueue(.{ .callback = Harness.callback, .context = &harness });

    try std.testing.expectEqual(@as(usize, 1), try scheduler.runReady(1));
    try std.testing.expectEqual(@as(usize, 0), harness.pending);
    try std.testing.expectEqual(error.Reentrant, harness.run_error.?);
    try std.testing.expectEqual(error.Reentrant, harness.deinit_error.?);
    try std.testing.expectEqual(Scheduler.State.running, harness.observed_state);
    try std.testing.expectEqual(@as(usize, 0), try scheduler.runReady(1));
}

test "shutdown freezes admission and drains with the caller budget" {
    var scheduler = try Scheduler.init(std.testing.allocator, .{ .capacity = 2 });
    defer scheduler.deinit() catch unreachable;
    var output: [2]usize = undefined;
    var length: usize = 0;
    var first: TestRecord = .{ .output = &output, .length = &length, .value = 1 };
    var second: TestRecord = .{ .output = &output, .length = &length, .value = 2 };
    try scheduler.enqueue(first.task());
    try scheduler.enqueue(second.task());

    scheduler.beginShutdown();
    scheduler.beginShutdown();
    try std.testing.expectEqual(Scheduler.State.draining, scheduler.state());
    try std.testing.expectEqual(@as(usize, 0), length);
    try std.testing.expectError(error.Closed, scheduler.enqueue(first.task()));
    try std.testing.expectError(error.OutstandingTasks, scheduler.deinit());
    try std.testing.expectEqual(Scheduler.State.draining, scheduler.state());
    try std.testing.expectEqual(@as(usize, 0), try scheduler.runReady(0));
    try std.testing.expectEqual(@as(usize, 1), try scheduler.runReady(1));
    try std.testing.expectEqual(Scheduler.State.draining, scheduler.state());
    try std.testing.expectEqual(@as(usize, 1), try scheduler.runReady(10));
    try std.testing.expectEqual(Scheduler.State.stopped, scheduler.state());
    try std.testing.expectEqual(@as(usize, 2), length);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, &output);
    try std.testing.expectError(error.Closed, scheduler.runReady(0));
    try std.testing.expectError(error.Closed, scheduler.enqueue(first.task()));
    scheduler.beginShutdown();
    try std.testing.expectEqual(Scheduler.State.stopped, scheduler.state());
}

test "shutdown inside the last callback waits for its return" {
    const Harness = struct {
        scheduler: *Scheduler,
        observed_state: Scheduler.State = .running,
        enqueue_error: ?Scheduler.EnqueueError = null,
        run_error: ?Scheduler.RunError = null,
        deinit_error: ?Scheduler.DeinitError = null,

        fn callback(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.scheduler.beginShutdown();
            self.scheduler.beginShutdown();
            self.observed_state = self.scheduler.state();
            self.scheduler.enqueue(.{ .callback = ignoreContext }) catch |err| {
                self.enqueue_error = err;
            };
            _ = self.scheduler.runReady(1) catch |err| {
                self.run_error = err;
            };
            self.scheduler.deinit() catch |err| {
                self.deinit_error = err;
            };
        }
    };
    var scheduler = try Scheduler.init(std.testing.allocator, .{ .capacity = 1 });
    defer scheduler.deinit() catch unreachable;
    var harness: Harness = .{ .scheduler = &scheduler };
    try scheduler.enqueue(.{ .callback = Harness.callback, .context = &harness });

    try std.testing.expectEqual(@as(usize, 1), try scheduler.runReady(8));
    try std.testing.expectEqual(Scheduler.State.draining, harness.observed_state);
    try std.testing.expectEqual(error.Closed, harness.enqueue_error.?);
    try std.testing.expectEqual(error.Reentrant, harness.run_error.?);
    try std.testing.expectEqual(error.Reentrant, harness.deinit_error.?);
    try std.testing.expectEqual(Scheduler.State.stopped, scheduler.state());
}

test "queued tasks refuse deinit without changing running state" {
    var scheduler = try Scheduler.init(std.testing.allocator, .{});
    defer scheduler.deinit() catch unreachable;
    try scheduler.enqueue(.{ .callback = ignoreContext });

    try std.testing.expectError(error.OutstandingTasks, scheduler.deinit());
    try std.testing.expectEqual(Scheduler.State.running, scheduler.state());
    try std.testing.expectEqual(@as(usize, 1), scheduler.pendingCount());
    try std.testing.expectEqual(@as(usize, 1), try scheduler.runReady(1));
    try scheduler.deinit();
    try scheduler.deinit();
    scheduler.beginShutdown();
    try std.testing.expectEqual(Scheduler.State.deinitialized, scheduler.state());
    try std.testing.expectEqual(@as(usize, 0), scheduler.pendingCount());
    try std.testing.expectError(error.Closed, scheduler.enqueue(.{ .callback = ignoreContext }));
    try std.testing.expectError(error.Closed, scheduler.runReady(1));
}

test "idle shutdown stops immediately and idle running deinit is permitted" {
    var scheduler = try Scheduler.init(std.testing.allocator, .{ .capacity = 1 });
    scheduler.beginShutdown();
    try std.testing.expectEqual(Scheduler.State.stopped, scheduler.state());
    try scheduler.deinit();

    scheduler = try Scheduler.init(std.testing.allocator, .{ .capacity = 1 });
    try scheduler.deinit();
    try std.testing.expectEqual(Scheduler.State.deinitialized, scheduler.state());
}

test "initialization rejects zero capacity and storage size overflow" {
    try std.testing.expectError(
        error.InvalidCapacity,
        Scheduler.init(std.testing.allocator, .{ .capacity = 0 }),
    );
    try std.testing.expectError(
        error.SizeOverflow,
        Scheduler.init(std.testing.allocator, .{
            .capacity = std.math.maxInt(usize) / @sizeOf(Scheduler.Task) + 1,
        }),
    );
}

test "all initialization allocation failures are leak free" {
    const Harness = struct {
        fn exercise(allocator: std.mem.Allocator) !void {
            var scheduler = try Scheduler.init(allocator, .{ .capacity = 3 });
            defer scheduler.deinit() catch unreachable;
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.exercise, .{});
}

test "enqueue run shutdown and deinit make no allocations after init" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var scheduler = try Scheduler.init(failing.allocator(), .{ .capacity = 1 });
    defer scheduler.deinit() catch unreachable;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;

    try scheduler.enqueue(.{ .callback = ignoreContext });
    try std.testing.expectError(
        error.CapacityExceeded,
        scheduler.enqueue(.{ .callback = ignoreContext }),
    );
    try std.testing.expectEqual(@as(usize, 1), try scheduler.runReady(1));
    try scheduler.enqueue(.{ .callback = ignoreContext });
    scheduler.beginShutdown();
    try std.testing.expectEqual(@as(usize, 1), try scheduler.runReady(1));
    try scheduler.deinit();
    try std.testing.expect(!failing.has_induced_failure);
}
