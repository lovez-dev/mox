//! Bounded, event-loop-owned monotonic timers with generational cancellation.
//!
//! Despite the module name, an indexed min-heap is used instead of a time wheel.
//! It preserves exact nanosecond deadlines, O(1) idle polling, and bounded work per
//! expiration batch even after large clock jumps. A wheel would trade precision
//! or bounded tick/cascade work for typical O(1) insertion; that trade is avoided.
//! Schedule/cancel cost O(log n); advance costs O(1 + k log n) for k delivered timers.
//! All storage is allocated by init; no subsequent operation allocates.

const std = @import("std");
const instance_id = @import("instance_id.zig");

/// Opaque identity scoped to the originating TimerWheel's lifetime. Do not mix
/// IDs from different instances or construct IDs manually.
pub const TimerId = struct {
    instance: u64 = 0,
    index: usize,
    generation: u64,
};

/// A copied completion record. The ID is already stale when advance returns.
pub const Expiration = struct {
    id: TimerId,
    deadline_ns: u64,
    user_data: u64,
};

/// Single-owner structure: callers must synchronize all access, including reads.
/// An initialized instance owns its storage and must not be copied. IDs do not
/// borrow memory. Deinit discards outstanding timers without generating events.
pub const TimerWheel = struct {
    allocator: std.mem.Allocator,
    identity: u64,
    slots: []Slot,
    heap: []usize,
    heap_len: usize = 0,
    free_head: ?usize,
    last_now_ns: u64 = 0,

    const Slot = struct {
        generation: u64 = 1,
        deadline_ns: u64 = 0,
        user_data: u64 = 0,
        heap_index: usize = 0,
        next_free: ?usize,
        active: bool = false,
    };

    pub const ScheduleError = error{CapacityExceeded};
    pub const AdvanceError = error{ClockRegression};

    /// Preallocates capacity slots and heap entries. Zero capacity is supported.
    /// The allocator must outlive the instance. Allocation failure frees all
    /// partially acquired storage. Storage and initialization cost are O(capacity).
    pub const InitError = std.mem.Allocator.Error || instance_id.Error;
    pub fn init(allocator: std.mem.Allocator, capacity: usize) InitError!TimerWheel {
        const identity = try instance_id.next();
        const slots = try allocator.alloc(Slot, capacity);
        errdefer allocator.free(slots);
        const heap = try allocator.alloc(usize, capacity);

        for (slots, 0..) |*slot, index| {
            slot.* = .{ .next_free = if (index + 1 < capacity) index + 1 else null };
        }

        return .{
            .allocator = allocator,
            .identity = identity,
            .slots = slots,
            .heap = heap,
            .free_head = if (capacity == 0) null else 0,
        };
    }

    /// Invalidates every ID and frees storage. Do not access the instance again.
    pub fn deinit(self: *TimerWheel) void {
        self.allocator.free(self.heap);
        self.allocator.free(self.slots);
        self.* = undefined;
    }

    /// Schedules an absolute deadline in the same monotonic epoch as advance.
    /// All u64 deadlines, including 0 and maxInt(u64), are valid. Past deadlines
    /// become due on the next advance; scheduling never changes the clock.
    /// Callers must use checked arithmetic when converting relative timeouts;
    /// wrapping clocks/deadlines are not supported or interpreted modulo 2^64.
    ///
    /// CapacityExceeded leaves the instance unchanged. Cancelled/delivered slots
    /// are immediately reusable, except a slot exhausted after 2^64-1 generations
    /// is permanently retired to prevent ABA; it then reduces usable capacity.
    pub fn schedule(self: *TimerWheel, deadline_ns: u64, user_data: u64) ScheduleError!TimerId {
        const index = self.free_head orelse return error.CapacityExceeded;
        const slot = &self.slots[index];
        self.free_head = slot.next_free;
        slot.deadline_ns = deadline_ns;
        slot.user_data = user_data;
        slot.active = true;
        slot.next_free = null;
        slot.heap_index = self.heap_len;
        self.heap[self.heap_len] = index;
        self.heap_len += 1;
        self.siftUp(slot.heap_index);
        return .{ .instance = self.identity, .index = index, .generation = slot.generation };
    }

    /// Returns true only when a pending timer was removed. Stale, already
    /// delivered/cancelled, and out-of-range IDs return false without mutation.
    /// Cancellation never emits an expiration and immediately releases capacity.
    pub fn cancel(self: *TimerWheel, id: TimerId) bool {
        if (id.instance != self.identity) {
            return false;
        }
        if (id.index >= self.slots.len) {
            return false;
        }
        const slot = &self.slots[id.index];
        if (!slot.active or slot.generation != id.generation) {
            return false;
        }
        self.removeAt(slot.heap_index);
        return true;
    }

    /// Delivers at most output.len timers whose deadline <= now_ns. The returned
    /// slice aliases output; only that prefix is written. Remaining due timers
    /// stay pending, cancellable, and visible through nextDeadline. Call again
    /// with the same or a later now_ns to drain them. An empty output updates the
    /// clock but consumes nothing. Output must not alias this instance's storage.
    ///
    /// Events are ordered by deadline then slot index, not insertion order for
    /// equal deadlines. ClockRegression leaves the clock, timers, and output
    /// untouched. Equal timestamps are valid; wrapping from maxInt(u64) is not.
    pub fn advance(
        self: *TimerWheel,
        now_ns: u64,
        output: []Expiration,
    ) AdvanceError![]Expiration {
        if (now_ns < self.last_now_ns) {
            return error.ClockRegression;
        }
        self.last_now_ns = now_ns;

        var delivered_count: usize = 0;
        while (delivered_count < output.len and self.heap_len > 0) {
            const index = self.heap[0];
            const slot = &self.slots[index];
            if (slot.deadline_ns > now_ns) {
                break;
            }
            output[delivered_count] = .{
                .id = .{ .instance = self.identity, .index = index, .generation = slot.generation },
                .deadline_ns = slot.deadline_ns,
                .user_data = slot.user_data,
            };
            self.removeAt(0);
            delivered_count += 1;
        }
        return output[0..delivered_count];
    }

    /// Earliest pending absolute deadline in O(1), including undelivered overdue
    /// timers. A value <= the last advance time means immediate work remains.
    pub fn nextDeadline(self: *const TimerWheel) ?u64 {
        if (self.heap_len == 0) {
            return null;
        }
        return self.slots[self.heap[0]].deadline_ns;
    }

    pub fn count(self: *const TimerWheel) usize {
        return self.heap_len;
    }

    fn precedes(self: *const TimerWheel, left: usize, right: usize) bool {
        const left_deadline = self.slots[left].deadline_ns;
        const right_deadline = self.slots[right].deadline_ns;
        return left_deadline < right_deadline or
            (left_deadline == right_deadline and left < right);
    }

    fn swapHeap(self: *TimerWheel, left: usize, right: usize) void {
        std.mem.swap(usize, &self.heap[left], &self.heap[right]);
        self.slots[self.heap[left]].heap_index = left;
        self.slots[self.heap[right]].heap_index = right;
    }

    fn siftUp(self: *TimerWheel, start: usize) void {
        var index = start;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (!self.precedes(self.heap[index], self.heap[parent])) {
                break;
            }
            self.swapHeap(index, parent);
            index = parent;
        }
    }

    fn siftDown(self: *TimerWheel, start: usize) void {
        var index = start;
        // Testing for an internal node before multiplying avoids usize overflow.
        while (index < self.heap_len / 2) {
            const left = index * 2 + 1;
            const right = left + 1;
            const child = if (right < self.heap_len and
                self.precedes(self.heap[right], self.heap[left])) right else left;
            if (!self.precedes(self.heap[child], self.heap[index])) {
                break;
            }
            self.swapHeap(index, child);
            index = child;
        }
    }

    fn removeAt(self: *TimerWheel, position: usize) void {
        const removed_index = self.heap[position];
        self.heap_len -= 1;
        if (position < self.heap_len) {
            const moved_index = self.heap[self.heap_len];
            self.heap[position] = moved_index;
            self.slots[moved_index].heap_index = position;
            if (position > 0 and
                self.precedes(moved_index, self.heap[(position - 1) / 2]))
            {
                self.siftUp(position);
            } else {
                self.siftDown(position);
            }
        }

        const slot = &self.slots[removed_index];
        slot.active = false;
        if (slot.generation == std.math.maxInt(u64)) {
            // Never wrap a generation: even an ancient ID must stay stale.
            return;
        }
        slot.generation += 1;
        slot.next_free = self.free_head;
        self.free_head = removed_index;
    }
};

test "deadline boundary includes zero and never expires early" {
    var timers = try TimerWheel.init(std.testing.allocator, 2);
    defer timers.deinit();
    var output: [2]Expiration = undefined;
    const zero = try timers.schedule(0, 11);
    const later = try timers.schedule(10, 22);

    const first = try timers.advance(0, &output);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqual(zero, first[0].id);
    try std.testing.expectEqual(@as(u64, 11), first[0].user_data);
    try std.testing.expectEqual(@as(usize, 0), (try timers.advance(9, &output)).len);
    const second = try timers.advance(10, &output);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expectEqual(later, second[0].id);
    try std.testing.expectEqual(@as(u64, 10), second[0].deadline_ns);
    try std.testing.expectEqual(@as(?u64, null), timers.nextDeadline());
}

test "expiration order is deadline then slot index for equal deadlines" {
    var timers = try TimerWheel.init(std.testing.allocator, 4);
    defer timers.deinit();
    var output: [4]Expiration = undefined;
    const first = try timers.schedule(20, 1);
    const second = try timers.schedule(10, 2);
    const third = try timers.schedule(10, 3);
    const fourth = try timers.schedule(30, 4);

    const due = try timers.advance(30, &output);
    try std.testing.expectEqual(@as(usize, 4), due.len);
    try std.testing.expectEqual(second, due[0].id);
    try std.testing.expectEqual(third, due[1].id);
    try std.testing.expectEqual(first, due[2].id);
    try std.testing.expectEqual(fourth, due[3].id);
}

test "cancel frees capacity and stale IDs cannot cancel reused slots" {
    var timers = try TimerWheel.init(std.testing.allocator, 1);
    defer timers.deinit();
    var output: [1]Expiration = undefined;
    const old = try timers.schedule(20, 1);
    try std.testing.expectError(error.CapacityExceeded, timers.schedule(5, 2));
    try std.testing.expect(timers.cancel(old));
    try std.testing.expect(!timers.cancel(old));

    const current = try timers.schedule(10, 3);
    try std.testing.expectEqual(old.index, current.index);
    try std.testing.expect(old.generation != current.generation);
    try std.testing.expect(!timers.cancel(old));
    try std.testing.expect(!timers.cancel(.{ .index = 100, .generation = 1 }));
    const due = try timers.advance(20, &output);
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(current, due[0].id);
    try std.testing.expectEqual(@as(u64, 3), due[0].user_data);
    try std.testing.expect(!timers.cancel(current));
    _ = try timers.schedule(30, 4);
}
test "timer IDs cannot cross a deinit and reinitialization" {
    var first = try TimerWheel.init(std.testing.allocator, 1);
    const stale = try first.schedule(10, 1);
    first.deinit();

    var second = try TimerWheel.init(std.testing.allocator, 1);
    defer second.deinit();
    const current = try second.schedule(20, 2);

    try std.testing.expect(!second.cancel(stale));
    try std.testing.expectEqual(@as(usize, 1), second.count());
    try std.testing.expect(second.cancel(current));
}

test "small expiration buffers preserve all remaining due timers" {
    var timers = try TimerWheel.init(std.testing.allocator, 3);
    defer timers.deinit();
    var output: [1]Expiration = undefined;
    const first = try timers.schedule(10, 1);
    const second = try timers.schedule(20, 2);
    const third = try timers.schedule(30, 3);

    try std.testing.expectEqual(first, (try timers.advance(100, &output))[0].id);
    try std.testing.expectEqual(@as(usize, 2), timers.count());
    try std.testing.expectEqual(@as(?u64, 20), timers.nextDeadline());
    try std.testing.expect(timers.cancel(third));
    try std.testing.expectEqual(second, (try timers.advance(100, &output))[0].id);
    try std.testing.expectEqual(@as(usize, 0), timers.count());
    try std.testing.expectEqual(@as(usize, 0), (try timers.advance(100, &output)).len);
}

test "empty expiration buffer consumes no timers and still advances the clock" {
    var timers = try TimerWheel.init(std.testing.allocator, 1);
    defer timers.deinit();
    var empty: [0]Expiration = .{};
    var output: [1]Expiration = undefined;
    const id = try timers.schedule(5, 9);

    try std.testing.expectEqual(@as(usize, 0), (try timers.advance(10, &empty)).len);
    try std.testing.expectEqual(@as(usize, 1), timers.count());
    try std.testing.expectEqual(@as(?u64, 5), timers.nextDeadline());
    try std.testing.expectError(error.ClockRegression, timers.advance(9, &output));
    try std.testing.expectEqual(id, (try timers.advance(10, &output))[0].id);
}

test "clock regression preserves output and pending timers" {
    var timers = try TimerWheel.init(std.testing.allocator, 1);
    defer timers.deinit();
    const sentinel: Expiration = .{
        .id = .{ .index = 99, .generation = 88 },
        .deadline_ns = 77,
        .user_data = 66,
    };
    var output = [_]Expiration{sentinel};
    _ = try timers.advance(100, &output);
    const id = try timers.schedule(50, 1);

    try std.testing.expectError(error.ClockRegression, timers.advance(99, &output));
    try std.testing.expectEqual(sentinel, output[0]);
    try std.testing.expectEqual(@as(usize, 1), timers.count());
    try std.testing.expectEqual(id, (try timers.advance(100, &output))[0].id);
}

test "maximum deadline is valid and clock wrapping is rejected" {
    var timers = try TimerWheel.init(std.testing.allocator, 1);
    defer timers.deinit();
    var output: [1]Expiration = undefined;
    const maximum = std.math.maxInt(u64);
    const id = try timers.schedule(maximum, maximum);

    try std.testing.expectEqual(@as(usize, 0), (try timers.advance(maximum - 1, &output)).len);
    const due = try timers.advance(maximum, &output);
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(id, due[0].id);
    try std.testing.expectEqual(maximum, due[0].user_data);
    try std.testing.expectError(error.ClockRegression, timers.advance(0, &output));
}

test "zero capacity has no deadlines and rejects schedules" {
    var timers = try TimerWheel.init(std.testing.allocator, 0);
    defer timers.deinit();
    var output: [1]Expiration = undefined;

    try std.testing.expectError(error.CapacityExceeded, timers.schedule(0, 0));
    try std.testing.expectEqual(@as(?u64, null), timers.nextDeadline());
    try std.testing.expectEqual(@as(usize, 0), (try timers.advance(0, &output)).len);
    try std.testing.expect(!timers.cancel(.{ .index = 0, .generation = 1 }));
}

test "generation exhaustion retires a slot instead of resurrecting old IDs" {
    var timers = try TimerWheel.init(std.testing.allocator, 1);
    defer timers.deinit();
    // Fault injection reaches a boundary that is impractical to iterate to.
    timers.slots[0].generation = std.math.maxInt(u64);
    const id = try timers.schedule(0, 1);

    try std.testing.expect(timers.cancel(id));
    try std.testing.expect(!timers.cancel(id));
    try std.testing.expect(!timers.cancel(.{ .index = 0, .generation = 1 }));
    try std.testing.expectError(error.CapacityExceeded, timers.schedule(0, 2));
    try std.testing.expectEqual(@as(usize, 0), timers.count());
}

test "init cleans up each allocation failure" {
    const Helper = struct {
        fn exercise(allocator: std.mem.Allocator) !void {
            var timers = try TimerWheel.init(allocator, 8);
            defer timers.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Helper.exercise, .{});
}

test "schedule cancel and advance require no allocation after init" {
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
    var timers = try TimerWheel.init(allocator.allocator(), 2);
    defer timers.deinit();
    var output: [2]Expiration = undefined;
    const first = try timers.schedule(10, 1);
    _ = try timers.schedule(20, 2);
    try std.testing.expect(timers.cancel(first));
    _ = try timers.schedule(5, 3);

    const due = try timers.advance(20, &output);
    try std.testing.expectEqual(@as(usize, 2), due.len);
    try std.testing.expectEqual(@as(u64, 3), due[0].user_data);
    try std.testing.expectEqual(@as(u64, 2), due[1].user_data);
    try std.testing.expect(!allocator.has_induced_failure);
}

test "mixed schedule cancel and bounded expiration match a linear reference" {
    const ModelEntry = struct { id: TimerId, deadline_ns: u64, user_data: u64 };
    var model: [32]?ModelEntry = @splat(null);
    var timers = try TimerWheel.init(std.testing.allocator, model.len);
    defer timers.deinit();
    var output: [3]Expiration = undefined;
    var random: u64 = 0x1205_8539_abcd_7171;
    var now_ns: u64 = 0;
    var model_count: usize = 0;

    // A fixed generator and a scan-based oracle exercise both heap repair paths.
    for (0..4000) |step| {
        random = random *% 6364136223846793005 +% 1442695040888963407;
        const index: usize = @intCast((random >> 32) % model.len);
        switch (random % 3) {
            0 => {
                if (model_count < model.len) {
                    const deadline = now_ns + (random >> 40) % 100;
                    const id = try timers.schedule(deadline, step);
                    model[id.index] = .{
                        .id = id,
                        .deadline_ns = deadline,
                        .user_data = step,
                    };
                    model_count += 1;
                } else {
                    try std.testing.expectError(error.CapacityExceeded, timers.schedule(0, 0));
                }
            },
            1 => {
                if (model[index]) |entry| {
                    try std.testing.expect(timers.cancel(entry.id));
                    try std.testing.expect(!timers.cancel(entry.id));
                    model[index] = null;
                    model_count -= 1;
                }
            },
            2 => {
                now_ns += (random >> 48) % 10;
                const due = try timers.advance(now_ns, &output);
                var expected_count: usize = 0;
                while (expected_count < output.len) {
                    var best: ?ModelEntry = null;
                    for (model) |candidate| {
                        const entry = candidate orelse continue;
                        if (entry.deadline_ns > now_ns) {
                            continue;
                        }
                        if (best == null or entry.deadline_ns < best.?.deadline_ns or
                            (entry.deadline_ns == best.?.deadline_ns and
                                entry.id.index < best.?.id.index))
                        {
                            best = entry;
                        }
                    }
                    const entry = best orelse break;
                    try std.testing.expect(expected_count < due.len);
                    try std.testing.expectEqual(entry.id, due[expected_count].id);
                    try std.testing.expectEqual(entry.deadline_ns, due[expected_count].deadline_ns);
                    try std.testing.expectEqual(entry.user_data, due[expected_count].user_data);
                    model[entry.id.index] = null;
                    model_count -= 1;
                    expected_count += 1;
                }
                try std.testing.expectEqual(expected_count, due.len);
            },
            else => unreachable,
        }
        try std.testing.expectEqual(model_count, timers.count());
    }
}
