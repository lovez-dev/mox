//! Bounded MPMC FIFO with mutex synchronization and explicit shutdown.
//!
//! Storage is allocated only by init. Values are copied into and out of the queue;
//! pointee ownership remains the caller's responsibility. The injected std.Io must support
//! cross-thread synchronization and outlive the queue and all callers. This is not lock-free.

const std = @import("std");

pub fn BoundedQueue(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        io: std.Io,
        items: []T,
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,
        closed: bool = false,
        mutex: std.Io.Mutex = .init,
        readable: std.Io.Condition = .init,
        waiting_consumers: u16 = 0,
        max_waiters: u16,

        pub const Options = struct {
            /// Must be positive; storage is allocated in one bounded allocation.
            capacity: usize,
            /// Bounds blocking consumers and the standard condition variable's waiter count.
            max_waiters: u16 = std.math.maxInt(u16),
        };

        pub const InitError = std.mem.Allocator.Error || error{ InvalidCapacity, SizeOverflow };
        pub const PushError = error{ Full, Closed };
        pub const PopError = error{ Empty, Closed };
        pub const WaitError = error{ Closed, WaiterLimit };

        pub const Snapshot = struct {
            length: usize,
            capacity: usize,
            closed: bool,
            waiting_consumers: u16,
        };

        /// After init, do not copy the queue or move it while any caller is using it.
        pub fn init(
            allocator: std.mem.Allocator,
            io: std.Io,
            options: Options,
        ) InitError!Self {
            if (options.capacity == 0) {
                return error.InvalidCapacity;
            }
            _ = std.math.mul(usize, @sizeOf(T), options.capacity) catch {
                return error.SizeOverflow;
            };
            return .{
                .allocator = allocator,
                .io = io,
                .items = try allocator.alloc(T, options.capacity),
                .max_waiters = options.max_waiters,
            };
        }

        /// Call close, join all callers, and drain or dispose of owned values before deinit.
        /// Does not destroy resources referenced by queued values.
        pub fn deinit(self: *Self) void {
            self.allocator.free(self.items);
            self.* = undefined;
        }

        /// Does not wait for free capacity. Lock acquisition can wait for another caller.
        /// Closed takes precedence over Full; rejection does not transfer value ownership.
        pub fn tryPush(self: *Self, value: T) PushError!void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closed) {
                return error.Closed;
            }
            if (self.count == self.items.len) {
                return error.Full;
            }

            self.items[self.tail] = value;
            self.tail = self.nextIndex(self.tail);
            self.count += 1;
            self.readable.signal(self.io);
        }

        /// Does not wait for data. Lock acquisition can wait for another caller.
        /// Buffered values remain available after close; Closed means closed and drained.
        pub fn tryPop(self: *Self) PopError!T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.count == 0) {
                return if (self.closed) error.Closed else error.Empty;
            }
            return self.removeFirst();
        }

        /// Waits until data or close. Use close to stop blocked consumers; this operation
        /// does not introduce an std.Io cancellation point. max_waiters bounds sleepers.
        pub fn pop(self: *Self) WaitError!T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (self.count == 0) {
                if (self.closed) {
                    return error.Closed;
                }
                if (self.waiting_consumers == self.max_waiters) {
                    return error.WaiterLimit;
                }
                self.waiting_consumers += 1;
                self.readable.waitUncancelable(self.io, &self.mutex);
                self.waiting_consumers -= 1;
            }
            return self.removeFirst();
        }

        /// Idempotent. Rejects new pushes, preserves queued values, and wakes all consumers.
        /// This does not wait for callers to exit; join them before deinit.
        pub fn close(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.closed = true;
            self.readable.broadcast(self.io);
        }

        /// A consistent point-in-time observation, not a reservation for a future operation.
        pub fn snapshot(self: *Self) Snapshot {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return .{
                .length = self.count,
                .capacity = self.items.len,
                .closed = self.closed,
                .waiting_consumers = self.waiting_consumers,
            };
        }

        fn nextIndex(self: *const Self, index: usize) usize {
            return if (index == self.items.len - 1) 0 else index + 1;
        }

        fn removeFirst(self: *Self) T {
            const value = self.items[self.head];
            self.items[self.head] = undefined;
            self.head = self.nextIndex(self.head);
            self.count -= 1;
            return value;
        }
    };
}

test "FIFO preserves order through wraparound and reports full and empty" {
    var queue = try BoundedQueue(u32).init(std.testing.allocator, std.testing.io, .{
        .capacity = 2,
    });
    defer queue.deinit();

    try std.testing.expectError(error.Empty, queue.tryPop());
    try queue.tryPush(10);
    try queue.tryPush(20);
    try std.testing.expectError(error.Full, queue.tryPush(30));
    try std.testing.expectEqual(@as(u32, 10), try queue.tryPop());
    try queue.tryPush(30);

    try std.testing.expectEqual(@as(u32, 20), try queue.tryPop());
    try std.testing.expectEqual(@as(u32, 30), try queue.tryPop());
    try std.testing.expectError(error.Empty, queue.tryPop());
    const snapshot = queue.snapshot();
    try std.testing.expectEqual(@as(usize, 0), snapshot.length);
    try std.testing.expectEqual(@as(usize, 2), snapshot.capacity);
    try std.testing.expect(!snapshot.closed);
}

test "close is idempotent and permits draining buffered values" {
    var queue = try BoundedQueue(u8).init(std.testing.allocator, std.testing.io, .{
        .capacity = 1,
    });
    defer queue.deinit();
    try queue.tryPush(7);

    queue.close();
    queue.close();
    try std.testing.expectError(error.Closed, queue.tryPush(8));
    try std.testing.expectEqual(@as(u8, 7), try queue.pop());
    try std.testing.expectError(error.Closed, queue.tryPop());
    try std.testing.expectError(error.Closed, queue.pop());
    try std.testing.expect(queue.snapshot().closed);
}

test "blocking consumers can be disabled without disabling nonblocking reads" {
    var queue = try BoundedQueue(u8).init(std.testing.allocator, std.testing.io, .{
        .capacity = 1,
        .max_waiters = 0,
    });
    defer queue.deinit();

    try std.testing.expectError(error.WaiterLimit, queue.pop());
    try queue.tryPush(4);
    try std.testing.expectEqual(@as(u8, 4), try queue.pop());
}

test "zero capacity and overflowing allocation sizes are rejected" {
    try std.testing.expectError(error.InvalidCapacity, BoundedQueue(u8).init(
        std.testing.allocator,
        std.testing.io,
        .{ .capacity = 0 },
    ));
    try std.testing.expectError(error.SizeOverflow, BoundedQueue(u64).init(
        std.testing.allocator,
        std.testing.io,
        .{ .capacity = std.math.maxInt(usize) },
    ));
}

fn exerciseAllocationFailure(allocator: std.mem.Allocator) !void {
    var queue = try BoundedQueue(u8).init(allocator, std.testing.io, .{ .capacity = 8 });
    defer queue.deinit();
    try queue.tryPush(7);
    try std.testing.expectEqual(@as(u8, 7), try queue.tryPop());
}

test "initialization propagates allocation failure without leaking" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseAllocationFailure,
        .{},
    );
}

test "operations do not allocate queue storage after initialization" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var queue = try BoundedQueue(u8).init(failing.allocator(), std.testing.io, .{
        .capacity = 1,
    });
    defer queue.deinit();
    failing.fail_index = failing.alloc_index;

    try queue.tryPush(9);
    try std.testing.expectEqual(@as(u8, 9), try queue.tryPop());
    queue.close();
    try std.testing.expectError(error.Closed, queue.pop());
    try std.testing.expect(!failing.has_induced_failure);
}

const WakeContext = struct {
    queue: *BoundedQueue(u8),
    ready: std.Io.Event = .unset,
    done: std.Io.Event = .unset,
    received: ?u8 = null,
    result: ?BoundedQueue(u8).WaitError = null,

    fn run(self: *WakeContext) void {
        defer self.done.set(std.testing.io);
        self.ready.set(std.testing.io);
        self.received = self.queue.pop() catch |err| {
            self.result = err;
            return;
        };
    }
};

fn waitForConsumers(queue: *BoundedQueue(u8), expected: u16) !void {
    const deadline = std.Io.Clock.awake.now(std.testing.io).addDuration(
        .fromMilliseconds(5000),
    );
    while (queue.snapshot().waiting_consumers != expected) {
        if (std.Io.Clock.awake.now(std.testing.io).compare(.gte, deadline)) {
            return error.TestTimeout;
        }
        try std.Thread.yield();
    }
}

test "push wakes a blocked consumer and excess waiters are rejected" {
    var queue = try BoundedQueue(u8).init(std.testing.allocator, std.testing.io, .{
        .capacity = 1,
        .max_waiters = 1,
    });
    defer queue.deinit();
    var context: WakeContext = .{ .queue = &queue };
    const thread = try std.Thread.spawn(.{}, WakeContext.run, .{&context});
    defer thread.join();
    defer queue.close();

    try waitForConsumers(&queue, 1);
    try std.testing.expectError(error.WaiterLimit, queue.pop());
    try queue.tryPush(42);
    context.done.waitUncancelable(std.testing.io);

    try std.testing.expectEqual(@as(?u8, 42), context.received);
    try std.testing.expectEqual(@as(?BoundedQueue(u8).WaitError, null), context.result);
}

test "close wakes consumers and lets all callers terminate" {
    var queue = try BoundedQueue(u8).init(std.testing.allocator, std.testing.io, .{
        .capacity = 1,
    });
    defer queue.deinit();
    var first: WakeContext = .{ .queue = &queue };
    var second: WakeContext = .{ .queue = &queue };
    const first_thread = try std.Thread.spawn(.{}, WakeContext.run, .{&first});
    defer first_thread.join();
    defer queue.close();
    const second_thread = try std.Thread.spawn(.{}, WakeContext.run, .{&second});
    defer second_thread.join();
    // Ensure an early assertion or spawn failure cannot leave a sleeping consumer behind.
    defer queue.close();

    first.ready.waitUncancelable(std.testing.io);
    second.ready.waitUncancelable(std.testing.io);
    try waitForConsumers(&queue, 2);
    queue.close();
    first.done.waitUncancelable(std.testing.io);
    second.done.waitUncancelable(std.testing.io);

    try std.testing.expectEqual(error.Closed, first.result.?);
    try std.testing.expectEqual(error.Closed, second.result.?);
    try std.testing.expectEqual(@as(?u8, null), first.received);
    try std.testing.expectEqual(@as(?u8, null), second.received);
}

const StressContext = struct {
    const Queue = BoundedQueue(usize);
    const producer_count = 3;
    const consumer_count = 3;
    const values_per_producer = 1000;

    queue: *Queue,
    counts: []std.atomic.Value(u32),
    failures: std.atomic.Value(u32) = .init(0),

    fn produce(self: *StressContext, producer: usize) void {
        for (0..values_per_producer) |offset| {
            const value = producer * values_per_producer + offset;
            while (true) {
                self.queue.tryPush(value) catch |err| switch (err) {
                    error.Full => {
                        std.atomic.spinLoopHint();
                        continue;
                    },
                    error.Closed => {
                        _ = self.failures.fetchAdd(1, .monotonic);
                        return;
                    },
                };
                break;
            }
        }
    }

    fn consume(self: *StressContext) void {
        while (true) {
            const value = self.queue.pop() catch |err| switch (err) {
                error.Closed => return,
                error.WaiterLimit => {
                    _ = self.failures.fetchAdd(1, .monotonic);
                    return;
                },
            };
            if (value >= self.counts.len) {
                _ = self.failures.fetchAdd(1, .monotonic);
                continue;
            }
            _ = self.counts[value].fetchAdd(1, .monotonic);
        }
    }
};

fn runMpmcStress(context: *StressContext) !void {
    var consumers: [StressContext.consumer_count]std.Thread = undefined;
    var consumer_count: usize = 0;
    defer {
        context.queue.close();
        for (consumers[0..consumer_count]) |thread| {
            thread.join();
        }
    }
    for (&consumers) |*thread| {
        thread.* = try std.Thread.spawn(.{}, StressContext.consume, .{context});
        consumer_count += 1;
    }

    var producers: [StressContext.producer_count]std.Thread = undefined;
    var producer_count: usize = 0;
    defer {
        for (producers[0..producer_count]) |thread| {
            thread.join();
        }
    }
    for (&producers, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, StressContext.produce, .{ context, index });
        producer_count += 1;
    }
}

test "multiple producers and consumers deliver each value exactly once" {
    var queue = try StressContext.Queue.init(std.testing.allocator, std.testing.io, .{
        .capacity = 17,
    });
    defer queue.deinit();
    const value_count = StressContext.producer_count * StressContext.values_per_producer;
    var counts: [value_count]std.atomic.Value(u32) = undefined;
    for (&counts) |*count| {
        count.* = .init(0);
    }
    var context: StressContext = .{ .queue = &queue, .counts = &counts };

    try runMpmcStress(&context);

    const observed = try std.testing.allocator.alloc(u32, value_count);
    defer std.testing.allocator.free(observed);
    for (observed, &counts) |*destination, *count| {
        destination.* = count.load(.monotonic);
    }
    const expected: [value_count]u32 = @splat(1);
    try std.testing.expectEqualSlices(u32, &expected, observed);
    try std.testing.expectEqual(@as(u32, 0), context.failures.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), queue.snapshot().length);
}
