//! Owner-only close retries stored in borrowed resource slots without allocation.
//! Slots stay alive and retain their queue links until taken from this queue.

const resource = @import("resource.zig");
const t = @import("values.zig");
const CloseQueue = @This();

head: u32 = t.none,
tail: u32 = t.none,
count: u32 = 0,

/// Schedule one millisecond after now; timestamps are monotonic nanoseconds.
pub fn schedule(self: *CloseQueue, slots: []resource.Slot, index: u32, now: u64) void {
    const slot = &slots[index];
    if (slot.retry_queued) {
        return;
    }

    slot.retry_at = now +| 1_000_000;
    slot.retry_queued = true;
    slot.next = t.none;
    if (self.tail != t.none) {
        slots[self.tail].next = index;
    } else {
        self.head = index;
    }
    self.tail = index;
    self.count += 1;
}

/// Take the due FIFO head. Snapshot count before a pass that may schedule more retries.
pub fn takeReady(self: *CloseQueue, slots: []resource.Slot, now: u64) ?u32 {
    if (self.head == t.none) {
        return null;
    }
    const index = self.head;
    const slot = &slots[index];
    if (slot.retry_at > now) {
        return null;
    }

    self.head = slot.next;
    if (self.head == t.none) {
        self.tail = t.none;
    }
    self.count -= 1;
    slot.retry_queued = false;
    slot.next = t.none;
    return index;
}

/// Return the head deadline in monotonic nanoseconds without removing it.
pub fn deadline(self: *const CloseQueue, slots: []const resource.Slot) ?u64 {
    return if (self.head == t.none) null else slots[self.head].retry_at;
}

const testing = @import("std").testing;

test "empty close retry queues have no ready slot or deadline" {
    var queue: CloseQueue = .{};
    var slots: [0]resource.Slot = .{};

    try testing.expectEqual(@as(?u64, null), queue.deadline(&slots));
    try testing.expectEqual(@as(?u32, null), queue.takeReady(&slots, 0));
    try testing.expectEqual(@as(u32, 0), queue.count);
    try testing.expectEqual(t.none, queue.head);
    try testing.expectEqual(t.none, queue.tail);
}

test "duplicate close retries preserve their deadline and queue position" {
    var queue: CloseQueue = .{};
    var slots = [_]resource.Slot{ .{ .state = .closing }, .{ .state = .closing } };
    queue.schedule(&slots, 0, 10);
    queue.schedule(&slots, 1, 20);

    queue.schedule(&slots, 0, 30);
    queue.schedule(&slots, 1, 40);

    try testing.expectEqual(@as(u32, 2), queue.count);
    try testing.expectEqual(@as(u32, 0), queue.head);
    try testing.expectEqual(@as(u32, 1), queue.tail);
    try testing.expectEqual(@as(u32, 1), slots[0].next);
    try testing.expectEqual(t.none, slots[1].next);
    try testing.expectEqual(@as(u64, 1_000_010), slots[0].retry_at);
    try testing.expectEqual(@as(u64, 1_000_020), slots[1].retry_at);
    try testing.expect(slots[0].retry_queued);
    try testing.expect(slots[1].retry_queued);
}

test "close retries wait for their deadlines and retire in FIFO order" {
    var queue: CloseQueue = .{};
    var slots = [_]resource.Slot{ .{ .state = .closing }, .{ .state = .closing } };
    queue.schedule(&slots, 0, 7);
    queue.schedule(&slots, 1, 9);

    try testing.expectEqual(@as(?u64, 1_000_007), queue.deadline(&slots));
    try testing.expectEqual(@as(?u32, null), queue.takeReady(&slots, 1_000_006));
    try testing.expectEqual(@as(u32, 2), queue.count);
    try testing.expectEqual(@as(u32, 0), queue.head);
    try testing.expect(slots[0].retry_queued);

    try testing.expectEqual(@as(?u32, 0), queue.takeReady(&slots, 1_000_007));
    try testing.expect(!slots[0].retry_queued);
    try testing.expectEqual(t.none, slots[0].next);
    try testing.expectEqual(@as(u32, 1), queue.count);
    try testing.expectEqual(@as(u32, 1), queue.head);
    try testing.expectEqual(@as(u32, 1), queue.tail);
    try testing.expectEqual(@as(?u64, 1_000_009), queue.deadline(&slots));
    try testing.expectEqual(@as(?u32, null), queue.takeReady(&slots, 1_000_008));

    try testing.expectEqual(@as(?u32, 1), queue.takeReady(&slots, 1_000_009));
    try testing.expect(!slots[1].retry_queued);
    try testing.expectEqual(t.none, slots[1].next);
    try testing.expectEqual(t.none, queue.head);
    try testing.expectEqual(t.none, queue.tail);
    try testing.expectEqual(@as(u32, 0), queue.count);
    try testing.expectEqual(@as(?u64, null), queue.deadline(&slots));
}

test "taken close retries can be appended again with a new deadline" {
    var queue: CloseQueue = .{};
    var slots = [_]resource.Slot{ .{ .state = .closing }, .{ .state = .closing } };
    queue.schedule(&slots, 0, 10);
    queue.schedule(&slots, 1, 20);
    try testing.expectEqual(@as(?u32, 0), queue.takeReady(&slots, 1_000_010));

    queue.schedule(&slots, 0, 1_000_010);

    try testing.expectEqual(@as(u32, 2), queue.count);
    try testing.expectEqual(@as(u32, 1), queue.head);
    try testing.expectEqual(@as(u32, 0), queue.tail);
    try testing.expectEqual(@as(u32, 0), slots[1].next);
    try testing.expectEqual(t.none, slots[0].next);
    try testing.expectEqual(@as(u64, 2_000_010), slots[0].retry_at);
    try testing.expectEqual(@as(?u32, 1), queue.takeReady(&slots, 1_000_020));
    try testing.expectEqual(@as(?u32, null), queue.takeReady(&slots, 2_000_009));
    try testing.expectEqual(@as(?u32, 0), queue.takeReady(&slots, 2_000_010));
    try testing.expectEqual(@as(u32, 0), queue.count);
}

test "close retry deadlines saturate without wrapping and allow requeueing" {
    const maximum = ~@as(u64, 0);
    var queue: CloseQueue = .{};
    var slots = [_]resource.Slot{.{ .state = .closing }};
    queue.schedule(&slots, 0, maximum - 5);

    try testing.expectEqual(@as(?u64, maximum), queue.deadline(&slots));
    try testing.expectEqual(@as(?u32, null), queue.takeReady(&slots, maximum - 1));
    try testing.expectEqual(@as(?u32, 0), queue.takeReady(&slots, maximum));

    queue.schedule(&slots, 0, maximum);

    try testing.expectEqual(@as(?u64, maximum), queue.deadline(&slots));
    try testing.expectEqual(@as(?u32, 0), queue.takeReady(&slots, maximum));
    try testing.expectEqual(@as(u32, 0), queue.count);
    try testing.expectEqual(t.none, queue.head);
    try testing.expectEqual(t.none, queue.tail);
}
