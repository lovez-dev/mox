//! Bounded, single-owner operation state and FIFO completion storage.
//!
//! An accepted operation transitions pending -> completed -> delivered -> released.
//! Every call, including observations, must be serialized by the owning event loop.
//! Initialization allocates one slot array; all subsequent methods are O(1) and
//! allocation-free. Do not copy an initialized table. The allocator must outlive it.
//!
//! No native I/O is submitted or cancelled here. The backend must keep borrowed
//! buffers and native operation objects alive until it reports terminal completion.
//! Cancellation requests alone are not terminal completion: report a cancellation
//! result only after the backend has stopped accessing those objects. Result values
//! and user_data are copied without ownership transfer, destructors, or dereferences.
//! Any pointers/slices inside Result remain caller-owned and require an explicit
//! lifetime through delivery and any subsequent caller use.

const std = @import("std");
const instance_id = @import("instance_id.zig");

/// Lifetime validation token, not a security credential. Copies share one lifetime.
pub const Id = struct {
    instance: u64,
    slot: usize,
    generation: u64,
};

/// Result is caller-defined, e.g. a tagged union of transferred bytes and errors.
/// Completion storage occupies the same slots as operations, so completing any
/// pending operation always has room and never needs a separate queue allocation.
pub fn OperationTable(comptime Result: type) type {
    return struct {
        const Self = @This();
        const State = enum { free, pending, completed, delivered, retired };
        const Slot = struct {
            generation: u64 = 1,
            state: State = .free,
            next: ?usize = null,
            user_data: usize = 0,
            result: Result = undefined,
        };

        pub const Completion = struct {
            id: Id,
            user_data: usize,
            result: Result,
        };

        pub const Counts = struct {
            pending: usize,
            completed: usize,
            delivered: usize,
            available: usize,
            retired: usize,
        };

        pub const InitError = std.mem.Allocator.Error || instance_id.Error || error{
            InvalidCapacity,
            SizeOverflow,
        };
        pub const SubmitError = error{ Closed, CapacityExceeded };
        pub const TransitionError = error{InvalidOperation};
        pub const DeinitError = error{OutstandingOperations};

        allocator: std.mem.Allocator,
        slots: []Slot,
        identity: u64,
        free_head: ?usize,
        completed_head: ?usize = null,
        completed_tail: ?usize = null,
        pending_count: usize = 0,
        completed_count: usize = 0,
        delivered_count: usize = 0,
        retired_count: usize = 0,

        /// Capacity must be positive. Failure does not leave partial allocations.
        pub fn init(allocator: std.mem.Allocator, capacity: usize) InitError!Self {
            if (capacity == 0) {
                return error.InvalidCapacity;
            }
            _ = std.math.mul(usize, capacity, @sizeOf(Slot)) catch {
                return error.SizeOverflow;
            };
            const identity = try instance_id.next();
            const slots = try allocator.alloc(Slot, capacity);
            for (slots, 0..) |*slot, index| {
                slot.* = .{ .next = if (index + 1 < capacity) index + 1 else null };
            }
            return .{
                .allocator = allocator,
                .slots = slots,
                .identity = identity,
                .free_head = 0,
            };
        }

        /// Refuses destruction while any accepted operation or delivered result is
        /// outstanding. First retire native I/O, deliver completions, and release
        /// their IDs. Calling deinit again after successful destruction is harmless.
        pub fn deinit(self: *Self) DeinitError!void {
            if (self.hasOutstanding()) {
                return error.OutstandingOperations;
            }
            if (self.identity == 0) {
                return;
            }
            self.allocator.free(self.slots);
            self.slots = &.{};
            self.identity = 0;
            self.free_head = null;
            self.retired_count = 0;
        }

        /// Reserves a pending slot before native submission. Failure makes no
        /// mutation and produces no completion. If native submission then fails
        /// synchronously without acceptance, call rejectSubmission to roll back.
        pub fn submit(self: *Self, user_data: usize) SubmitError!Id {
            if (self.identity == 0) {
                return error.Closed;
            }
            const index = self.free_head orelse return error.CapacityExceeded;
            const slot = &self.slots[index];
            self.free_head = slot.next;
            slot.next = null;
            slot.state = .pending;
            slot.user_data = user_data;
            self.pending_count += 1;
            return self.idFor(index);
        }

        /// Rollback ONLY for a synchronous native submission failure that guarantees
        /// no future completion and no native access to borrowed buffers. This is
        /// not cancellation and must never be used after native acceptance. The
        /// reserved ID is invalidated without producing a completion.
        pub fn rejectSubmission(self: *Self, id: Id) TransitionError!void {
            const slot = try self.validate(id, .pending);
            self.pending_count -= 1;
            self.recycle(id.slot, slot);
        }

        /// Records one terminal backend result. Duplicate/foreign/stale IDs or any
        /// non-pending state fail without changing counters, payloads, or FIFO order.
        pub fn complete(self: *Self, id: Id, result: Result) TransitionError!void {
            const slot = try self.validate(id, .pending);
            slot.result = result;
            slot.state = .completed;
            if (self.completed_tail) |tail| {
                self.slots[tail].next = id.slot;
            } else {
                self.completed_head = id.slot;
            }
            self.completed_tail = id.slot;
            self.pending_count -= 1;
            self.completed_count += 1;
        }

        /// Delivers completions once, in complete() order. Delivery does not return
        /// capacity: the caller must release the returned ID after consuming it.
        pub fn takeCompleted(self: *Self) ?Completion {
            const index = self.completed_head orelse return null;
            const slot = &self.slots[index];
            self.completed_head = slot.next;
            if (self.completed_head == null) {
                self.completed_tail = null;
            }
            slot.next = null;
            slot.state = .delivered;
            self.completed_count -= 1;
            self.delivered_count += 1;
            return .{
                .id = self.idFor(index),
                .user_data = slot.user_data,
                .result = slot.result,
            };
        }

        /// Only a delivered ID can be released. Release invalidates all copies of
        /// that ID. Saturated generation counters retire slots rather than wrap.
        pub fn release(self: *Self, id: Id) TransitionError!void {
            const slot = try self.validate(id, .delivered);
            self.delivered_count -= 1;
            self.recycle(id.slot, slot);
        }

        /// Pending means native operations without a terminal result, including
        /// operations with a cancellation request still awaiting backend retirement.
        pub fn pendingCount(self: *const Self) usize {
            return self.pending_count;
        }

        pub fn hasOutstanding(self: *const Self) bool {
            return self.pending_count != 0 or self.completed_count != 0 or
                self.delivered_count != 0;
        }

        pub fn counts(self: *const Self) Counts {
            return .{
                .pending = self.pending_count,
                .completed = self.completed_count,
                .delivered = self.delivered_count,
                .available = self.slots.len - self.pending_count - self.completed_count -
                    self.delivered_count - self.retired_count,
                .retired = self.retired_count,
            };
        }

        fn idFor(self: *const Self, index: usize) Id {
            return .{
                .instance = self.identity,
                .slot = index,
                .generation = self.slots[index].generation,
            };
        }

        fn validate(self: *Self, id: Id, expected: State) TransitionError!*Slot {
            if (self.identity == 0 or id.instance != self.identity or
                id.slot >= self.slots.len)
            {
                return error.InvalidOperation;
            }
            const slot = &self.slots[id.slot];
            if (slot.generation != id.generation or slot.state != expected) {
                return error.InvalidOperation;
            }
            return slot;
        }

        fn recycle(self: *Self, index: usize, slot: *Slot) void {
            slot.result = undefined;
            slot.user_data = 0;
            if (slot.generation == std.math.maxInt(u64)) {
                slot.state = .retired;
                self.retired_count += 1;
                return;
            }
            slot.generation += 1;
            slot.state = .free;
            slot.next = self.free_head;
            self.free_head = index;
        }
    };
}

const TestResult = union(enum) {
    bytes: usize,
    cancelled,
};
const TestTable = OperationTable(TestResult);

test "capacity remains reserved until a delivered completion is released" {
    var table = try TestTable.init(std.testing.allocator, 1);
    defer table.deinit() catch unreachable;

    const id = try table.submit(41);
    try std.testing.expectEqual(@as(usize, 1), table.pendingCount());
    try std.testing.expectError(error.CapacityExceeded, table.submit(42));
    try std.testing.expectError(error.InvalidOperation, table.release(id));
    try std.testing.expectError(error.OutstandingOperations, table.deinit());

    try table.complete(id, .{ .bytes = 17 });
    try std.testing.expectError(error.CapacityExceeded, table.submit(42));
    try std.testing.expectError(error.InvalidOperation, table.release(id));
    try std.testing.expectError(error.OutstandingOperations, table.deinit());

    const completion = table.takeCompleted().?;
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(@as(usize, 41), completion.user_data);
    try std.testing.expectEqual(@as(usize, 17), completion.result.bytes);
    try std.testing.expectEqual(@as(?TestTable.Completion, null), table.takeCompleted());
    try std.testing.expectError(error.CapacityExceeded, table.submit(42));
    try std.testing.expectError(error.OutstandingOperations, table.deinit());

    try table.release(completion.id);
    try std.testing.expect(!table.hasOutstanding());
    try std.testing.expectEqual(@as(usize, 1), table.counts().available);
    try std.testing.expectError(error.InvalidOperation, table.release(completion.id));
}

test "duplicate completion cannot change payload or enqueue a second result" {
    var table = try TestTable.init(std.testing.allocator, 1);
    defer table.deinit() catch unreachable;

    const id = try table.submit(7);
    try table.complete(id, .{ .bytes = 23 });
    const before = table.counts();
    try std.testing.expectError(error.InvalidOperation, table.complete(id, .cancelled));
    try std.testing.expectEqual(before, table.counts());

    const completion = table.takeCompleted().?;
    try std.testing.expectEqual(@as(usize, 23), completion.result.bytes);
    try std.testing.expectError(error.InvalidOperation, table.complete(id, .cancelled));
    try std.testing.expectEqual(@as(?TestTable.Completion, null), table.takeCompleted());
    try table.release(id);
}

test "completion FIFO follows terminal completion order including cancellation" {
    var table = try TestTable.init(std.testing.allocator, 2);
    defer table.deinit() catch unreachable;

    const first = try table.submit(100);
    const second = try table.submit(200);
    try table.complete(second, .cancelled);
    try table.complete(first, .{ .bytes = 9 });

    const cancelled = table.takeCompleted().?;
    const success = table.takeCompleted().?;
    try std.testing.expectEqual(second, cancelled.id);
    try std.testing.expectEqual(@as(usize, 200), cancelled.user_data);
    try std.testing.expectEqual(TestResult.cancelled, cancelled.result);
    try std.testing.expectEqual(first, success.id);
    try std.testing.expectEqual(@as(usize, 9), success.result.bytes);
    try table.release(success.id);
    try table.release(cancelled.id);
}

test "synchronous rejection invalidates a reservation without completion" {
    var table = try TestTable.init(std.testing.allocator, 1);
    defer table.deinit() catch unreachable;

    const rejected = try table.submit(5);
    try table.rejectSubmission(rejected);
    try std.testing.expect(!table.hasOutstanding());
    try std.testing.expectEqual(@as(?TestTable.Completion, null), table.takeCompleted());
    try std.testing.expectError(error.InvalidOperation, table.rejectSubmission(rejected));

    const accepted = try table.submit(6);
    try std.testing.expect(accepted.generation != rejected.generation);
    try std.testing.expectError(error.InvalidOperation, table.complete(rejected, .cancelled));
    try table.complete(accepted, .{ .bytes = 1 });
    try std.testing.expectError(error.InvalidOperation, table.rejectSubmission(accepted));
    _ = table.takeCompleted().?;
    try std.testing.expectError(error.InvalidOperation, table.rejectSubmission(accepted));
    try table.release(accepted);
}

test "foreign malformed and stale IDs leave live operation state unchanged" {
    var table = try TestTable.init(std.testing.allocator, 1);
    defer table.deinit() catch unreachable;
    var foreign = try TestTable.init(std.testing.allocator, 1);
    defer foreign.deinit() catch unreachable;

    const id = try table.submit(11);
    const other = try foreign.submit(22);
    const before = table.counts();
    try std.testing.expectError(error.InvalidOperation, table.complete(other, .cancelled));
    try std.testing.expectError(error.InvalidOperation, table.release(other));
    try std.testing.expectError(error.InvalidOperation, table.rejectSubmission(other));
    var malformed = id;
    malformed.slot = std.math.maxInt(usize);
    try std.testing.expectError(error.InvalidOperation, table.complete(malformed, .cancelled));
    try std.testing.expectEqual(before, table.counts());

    try table.complete(id, .cancelled);
    _ = table.takeCompleted().?;
    try table.release(id);
    const reused = try table.submit(33);
    try std.testing.expectEqual(id.slot, reused.slot);
    try std.testing.expect(reused.generation != id.generation);
    try std.testing.expectError(error.InvalidOperation, table.complete(id, .cancelled));
    try std.testing.expectError(error.InvalidOperation, table.release(id));
    try std.testing.expectEqual(@as(usize, 1), table.pendingCount());
    try table.rejectSubmission(reused);
    try foreign.rejectSubmission(other);
}

test "IDs cannot cross destruction and reinitialization" {
    var table = try TestTable.init(std.testing.allocator, 1);
    const old = try table.submit(1);
    try table.rejectSubmission(old);
    try table.deinit();
    try table.deinit();
    try std.testing.expectError(error.Closed, table.submit(2));
    try std.testing.expectError(error.InvalidOperation, table.complete(old, .cancelled));

    table = try TestTable.init(std.testing.allocator, 1);
    defer table.deinit() catch unreachable;
    const current = try table.submit(2);
    try std.testing.expect(old.instance != current.instance);
    try std.testing.expectError(error.InvalidOperation, table.complete(old, .cancelled));
    try std.testing.expectError(error.InvalidOperation, table.release(old));
    try std.testing.expectError(error.InvalidOperation, table.rejectSubmission(old));
    try std.testing.expectEqual(@as(usize, 1), table.pendingCount());
    try table.rejectSubmission(current);
}

test "initialization rejects zero capacity overflow and allocation failure" {
    try std.testing.expectError(error.InvalidCapacity, TestTable.init(std.testing.allocator, 0));
    try std.testing.expectError(
        error.SizeOverflow,
        TestTable.init(std.testing.allocator, std.math.maxInt(usize)),
    );
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, TestTable.init(failing.allocator(), 1));
}

test "exhausted slot generations retire instead of reusing an ID" {
    var table = try TestTable.init(std.testing.allocator, 1);
    defer table.deinit() catch unreachable;
    // Boundary injection avoids requiring 2^64 operations to exercise retirement.
    table.slots[0].generation = std.math.maxInt(u64);
    const id = try table.submit(1);
    try table.complete(id, .cancelled);
    _ = table.takeCompleted().?;
    try table.release(id);

    try std.testing.expectEqual(@as(usize, 1), table.counts().retired);
    try std.testing.expectEqual(@as(usize, 0), table.counts().available);
    try std.testing.expectError(error.CapacityExceeded, table.submit(2));
    try std.testing.expectError(error.InvalidOperation, table.complete(id, .cancelled));
}

test "reused delivered slots preserve the remaining completion FIFO" {
    var table = try TestTable.init(std.testing.allocator, 2);
    defer table.deinit() catch unreachable;

    const first = try table.submit(1);
    const second = try table.submit(2);
    try table.complete(first, .{ .bytes = 10 });
    try table.complete(second, .{ .bytes = 20 });
    try std.testing.expectEqual(first, table.takeCompleted().?.id);
    try table.release(first);

    const third = try table.submit(3);
    try std.testing.expectEqual(first.slot, third.slot);
    try table.complete(third, .{ .bytes = 30 });
    try std.testing.expectEqual(second, table.takeCompleted().?.id);
    try std.testing.expectEqual(third, table.takeCompleted().?.id);
    try std.testing.expectEqual(@as(?TestTable.Completion, null), table.takeCompleted());
    try table.release(second);
    try table.release(third);
    try std.testing.expectEqual(@as(usize, 2), table.counts().available);
}

test "error union results require no allocation after initialization" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const ErrorTable = OperationTable(error{Cancelled}!usize);
    var table = try ErrorTable.init(failing.allocator(), 1);
    defer table.deinit() catch unreachable;

    const cancelled_id = try table.submit(12);
    try table.complete(cancelled_id, error.Cancelled);
    const cancelled = table.takeCompleted().?;
    try std.testing.expectError(error.Cancelled, cancelled.result);
    try table.release(cancelled.id);

    const success_id = try table.submit(13);
    try table.complete(success_id, 15);
    const success = table.takeCompleted().?;
    try std.testing.expectEqual(@as(usize, 15), try success.result);
    try table.release(success.id);
}
