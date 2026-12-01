//! Owner-only operation identities retained through terminal result consumption.

const t = @import("values.zig");
const Error = @import("../error.zig").Error;

// Retiring holds hidden cleanup; retired permanently excludes exhausted generations.
pub const State = enum { free, queued, submitted, retiring, completed, retired };

pub const CancelAction = enum {
    already_completed,
    already_requested,
    complete,
    cancel_native,
    retiring,
};

pub const Slot = struct {
    generation: u64 = 0,
    state: State = .free,

    next: u32 = t.none,
    timer: u32 = t.none,
    reason: ?t.Status = null,
    progress: usize = 0,
    child: u32 = t.none,

    resource_previous: u32 = t.none,
    resource_next: u32 = t.none,

    /// Record the first cancellation reason; the owner performs the returned action.
    pub fn requestCancel(self: *Slot, reason: t.Status, is_timer: bool) CancelAction {
        if (self.state == .completed) {
            return .already_completed;
        }
        if (self.reason != null) {
            return .already_requested;
        }
        self.reason = reason;
        if (self.state == .queued or is_timer) {
            return .complete;
        }
        if (self.state == .retiring) {
            return .retiring;
        }
        return .cancel_native;
    }

    /// Account retired bytes and prepare a short full transfer for resubmission.
    /// Borrowed buffers remain valid through terminal completion, including cancellation.
    pub fn advance(self: *Slot, request: *Request, bytes: usize, status: t.Status) bool {
        self.progress += bytes;
        const remaining = @max(request.read_buffer.len, request.write_buffer.len);
        if (request.kind != .work and bytes > remaining) {
            @panic("backend returned an invalid transfer length");
        }
        if (self.reason == null and
            status == .ok and request.full and
            bytes != 0 and
            bytes < remaining)
        {
            if (request.read_buffer.len != 0) {
                request.read_buffer = request.read_buffer[bytes..];
            }
            if (request.write_buffer.len != 0) {
                request.write_buffer = request.write_buffer[bytes..];
            }
            if (request.kind == .read or request.kind == .write) {
                request.offset += bytes;
            }
            self.state = .queued;
            return true;
        }
        return false;
    }
};

pub const Request = @import("execution.zig").Request;

pub const Store = struct {
    slots: []Slot,
    requests: []Request,
    results: []t.Completion,
    free_head: u32,
    active: u32 = 0,
    high_water: u32 = 0,

    pub fn initialize(self: *Store) void {
        for (self.slots, 0..) |*slot, index| {
            slot.* = .{ .next = if (index + 1 < self.slots.len) @intCast(index + 1) else t.none };
        }
        self.free_head = 0;
    }

    pub fn reserve(self: *Store) Error!t.OpId {
        while (self.free_head != t.none) {
            const index = self.free_head;
            const slot = &self.slots[index];
            self.free_head = slot.next;
            // Never wrap identities: an ancient ID must not match a recycled slot.
            if (slot.generation == ~@as(u64, 0)) {
                slot.state = .retired;
                continue;
            }

            const generation = slot.generation + 1;
            slot.* = .{ .generation = generation, .state = .queued };
            self.active += 1;
            self.high_water = @max(self.high_water, self.active);
            return .{ .index = index, .generation = generation };
        }
        return error.Capacity;
    }

    pub fn get(self: *Store, id: t.OpId) Error!*Slot {
        if (id.index >= self.slots.len) {
            return error.StaleOperation;
        }
        const slot = &self.slots[id.index];
        if (slot.generation != id.generation or slot.state == .free or slot.state == .retired) {
            return error.StaleOperation;
        }
        return slot;
    }

    /// Release after failed admission, or after consuming the admitted terminal result.
    pub fn release(self: *Store, index: u32) void {
        const slot = &self.slots[index];
        slot.state = .free;
        slot.next = self.free_head;
        self.free_head = index;
        self.active -= 1;
    }
};

const testing = @import("std").testing;

test "cancellation preserves the first reason" {
    var slot: Slot = .{ .state = .submitted, .progress = 7 };

    try testing.expectEqual(CancelAction.cancel_native, slot.requestCancel(.timed_out, false));
    try testing.expectEqual(CancelAction.already_requested, slot.requestCancel(.canceled, false));
    try testing.expectEqual(t.Status.timed_out, slot.reason.?);
    try testing.expectEqual(State.submitted, slot.state);
    try testing.expectEqual(@as(usize, 7), slot.progress);
}

test "completed cancellation leaves the slot unchanged" {
    var slot: Slot = .{ .state = .completed, .progress = 3 };
    const completed = slot;

    try testing.expectEqual(CancelAction.already_completed, slot.requestCancel(.canceled, false));
    try testing.expectEqualDeep(completed, slot);

    slot.reason = .timed_out;
    const canceled = slot;
    try testing.expectEqual(CancelAction.already_completed, slot.requestCancel(.canceled, false));
    try testing.expectEqualDeep(canceled, slot);
}

test "queued operations and timers complete cancellation locally" {
    var queued: Slot = .{ .state = .queued };
    var timer: Slot = .{ .state = .submitted };

    try testing.expectEqual(CancelAction.complete, queued.requestCancel(.canceled, false));
    try testing.expectEqual(CancelAction.complete, timer.requestCancel(.timed_out, true));
    try testing.expectEqual(t.Status.canceled, queued.reason.?);
    try testing.expectEqual(t.Status.timed_out, timer.reason.?);
    try testing.expectEqual(State.queued, queued.state);
    try testing.expectEqual(State.submitted, timer.state);
}

test "retiring cancellation waits without requesting native cancellation" {
    var slot: Slot = .{ .state = .retiring };

    try testing.expectEqual(CancelAction.retiring, slot.requestCancel(.canceled, false));
    try testing.expectEqual(CancelAction.already_requested, slot.requestCancel(.timed_out, false));
    try testing.expectEqual(t.Status.canceled, slot.reason.?);
    try testing.expectEqual(State.retiring, slot.state);
}

test "partial reads advance the buffer and offset while cancellation preserves progress" {
    var buffer: [8]u8 = undefined;
    var request: Request = .{
        .id = .{ .index = 0, .generation = 1 },
        .handle = t.invalid_handle,
        .native = t.invalid_native,
        .kind = .read,
        .options = .{},
        .read_buffer = &buffer,
        .offset = 10,
        .full = true,
    };
    var slot: Slot = .{ .state = .submitted };

    try testing.expect(slot.advance(&request, 3, .ok));
    try testing.expectEqual(@as(usize, 3), slot.progress);
    try testing.expectEqual(State.queued, slot.state);
    try testing.expectEqual(@as(usize, 5), request.read_buffer.len);
    try testing.expect(request.read_buffer.ptr == @as([]u8, buffer[3..]).ptr);
    try testing.expectEqual(@as(u64, 13), request.offset);

    slot.state = .submitted;
    try testing.expectEqual(CancelAction.cancel_native, slot.requestCancel(.canceled, false));
    try testing.expect(!slot.advance(&request, 2, .ok));
    try testing.expectEqual(@as(usize, 5), slot.progress);
    try testing.expectEqual(State.submitted, slot.state);
    try testing.expectEqual(@as(usize, 5), request.read_buffer.len);
    try testing.expect(request.read_buffer.ptr == @as([]u8, buffer[3..]).ptr);
    try testing.expectEqual(@as(u64, 13), request.offset);
}

test "partial writes advance the buffer and offset until the final transfer" {
    var request: Request = .{
        .id = .{ .index = 0, .generation = 1 },
        .handle = t.invalid_handle,
        .native = t.invalid_native,
        .kind = .write,
        .options = .{},
        .write_buffer = "abcdef",
        .offset = 20,
        .full = true,
    };
    var slot: Slot = .{ .state = .submitted };

    try testing.expect(slot.advance(&request, 2, .ok));
    try testing.expectEqualStrings("cdef", request.write_buffer);
    try testing.expectEqual(@as(u64, 22), request.offset);
    try testing.expectEqual(@as(usize, 2), slot.progress);
    try testing.expectEqual(State.queued, slot.state);

    slot.state = .submitted;
    try testing.expect(!slot.advance(&request, 4, .ok));
    try testing.expectEqual(@as(usize, 6), slot.progress);
    try testing.expectEqual(State.submitted, slot.state);
    try testing.expectEqualStrings("cdef", request.write_buffer);
    try testing.expectEqual(@as(u64, 22), request.offset);
}

test "partial socket transfers leave the file offset unchanged" {
    var request: Request = .{
        .id = .{ .index = 0, .generation = 1 },
        .handle = t.invalid_handle,
        .native = t.invalid_native,
        .kind = .send,
        .options = .{},
        .write_buffer = "abc",
        .offset = 20,
        .full = true,
    };
    var slot: Slot = .{ .state = .submitted };

    try testing.expect(slot.advance(&request, 1, .ok));
    try testing.expectEqualStrings("bc", request.write_buffer);
    try testing.expectEqual(@as(u64, 20), request.offset);
}

test "zero byte completions and empty buffers do not retry full transfers" {
    var buffer: [4]u8 = undefined;
    var request: Request = .{
        .id = .{ .index = 0, .generation = 1 },
        .handle = t.invalid_handle,
        .native = t.invalid_native,
        .kind = .read,
        .options = .{},
        .read_buffer = &buffer,
        .offset = 10,
        .full = true,
    };
    var slot: Slot = .{ .state = .submitted, .progress = 2 };

    try testing.expect(!slot.advance(&request, 0, .ok));
    try testing.expectEqual(@as(usize, 4), request.read_buffer.len);
    try testing.expectEqual(@as(u64, 10), request.offset);
    try testing.expectEqual(@as(usize, 2), slot.progress);
    try testing.expectEqual(State.submitted, slot.state);

    request.read_buffer = &.{};
    try testing.expect(!slot.advance(&request, 0, .ok));
    try testing.expectEqual(@as(usize, 2), slot.progress);
    try testing.expectEqual(State.submitted, slot.state);
}

test "failed transfers account bytes without resubmission" {
    var request: Request = .{
        .id = .{ .index = 0, .generation = 1 },
        .handle = t.invalid_handle,
        .native = t.invalid_native,
        .kind = .write,
        .options = .{},
        .write_buffer = "abc",
        .offset = 10,
        .full = true,
    };
    var slot: Slot = .{ .state = .submitted, .progress = 2 };

    try testing.expect(!slot.advance(&request, 1, .failed));
    try testing.expectEqual(@as(usize, 3), slot.progress);
    try testing.expectEqualStrings("abc", request.write_buffer);
    try testing.expectEqual(@as(u64, 10), request.offset);
    try testing.expectEqual(State.submitted, slot.state);
}
