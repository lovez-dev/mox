//! Owner-only native resources and their pending-close reservations.

const t = @import("../types.zig");
const Error = @import("../error.zig").Error;

pub const State = enum { free, reserved, opening, open, closing, closed, retired };

pub const CloseAction = enum { none, retry, detach, close_native };

pub const Slot = struct {
    generation: u64 = 0,
    state: State = .free,
    kind: t.ResourceKind = .tcp,
    native: usize = t.invalid_native,

    next: u32 = t.none,
    read_op: u32 = t.none,
    write_op: u32 = t.none,

    // Native close waits for all borrowing operations to retire.
    references: u32 = 0,
    operation_head: u32 = t.none,

    close_tag: usize = 0,
    close_error: i32 = 0,
    close_submitted: bool = false,
    retry_queued: bool = false,
    retry_at: u64 = 0,

    // Unpublished native resources close without detaching or exposing a close completion.
    unpublished: bool = false,
    opening_operation: u32 = t.none,
    connection: t.Connection = .unconnected,

    /// Retain a rejected native value until release without publishing a handle or close result.
    pub fn retainUnpublished(self: *Slot, native: usize, kind: t.ResourceKind) void {
        @import("std").debug.assert(self.state == .reserved and self.references == 0);
        self.state = .closing;
        self.kind = kind;
        self.native = native;
        self.unpublished = true;
    }

    /// Keep an unsuccessful async open pinned until its unwanted descriptor closes.
    pub fn retainOpening(self: *Slot, native: usize, operation_index: u32) void {
        @import("std").debug.assert(self.state == .opening);
        self.native = native;
        self.state = .closing;
        self.opening_operation = operation_index;
    }

    /// Reserve closing once and retain the first completion tag across repeated calls.
    pub fn beginClose(self: *Slot, tag: usize) Error!bool {
        switch (self.state) {
            .closed => return false,
            .reserved, .opening => return error.InvalidState,
            .free, .retired => return error.StaleHandle,
            .open => {
                self.state = .closing;
                self.close_tag = tag;
            },
            .closing => {},
        }
        return true;
    }

    /// Native release waits for borrowers, pending close requests and queued retries.
    pub fn closeAction(self: *const Slot) CloseAction {
        if (self.state != .closing or self.references != 0 or self.close_submitted) {
            return .none;
        }
        if (self.retry_queued) {
            return .retry;
        }
        return if (self.unpublished) .close_native else .detach;
    }

    /// Record native retirement; the owner delivers completion and releases the slot.
    pub fn retireClose(self: *Slot, native_error: i32) void {
        @import("std").debug.assert(self.state == .closing and self.references == 0);
        self.close_error = native_error;
        self.native = t.invalid_native;
        self.state = .closed;
        self.close_submitted = false;
    }
};

pub const Store = struct {
    slots: []Slot,
    free_head: u32,
    active: u32 = 0,
    high_water: u32 = 0,

    pub fn initialize(self: *Store) void {
        for (self.slots, 0..) |*slot, index| {
            slot.* = .{ .next = if (index + 1 < self.slots.len)
                @intCast(index + 1)
            else
                t.none };
        }
        self.free_head = 0;
    }

    pub fn reserve(self: *Store) Error!t.Handle {
        while (self.free_head != t.none) {
            const index = self.free_head;
            const slot = &self.slots[index];
            self.free_head = slot.next;
            // Exhausted slots stay unavailable rather than allowing identity wraparound.
            if (slot.generation == ~@as(u64, 0)) {
                slot.state = .retired;
                continue;
            }
            slot.* = .{ .generation = slot.generation + 1, .state = .reserved };
            self.active += 1;
            self.high_water = @max(self.high_water, self.active);
            return .{ .index = index, .generation = slot.generation };
        }
        return error.Capacity;
    }

    pub fn get(self: *Store, key: t.Handle) Error!*Slot {
        if (key.index >= self.slots.len) {
            return error.StaleHandle;
        }
        const slot = &self.slots[key.index];
        if (slot.generation != key.generation or slot.state == .free or slot.state == .retired) {
            return error.StaleHandle;
        }
        return slot;
    }

    pub fn handle(self: *const Store, index: u32) t.Handle {
        return .{ .index = index, .generation = self.slots[index].generation };
    }

    /// Release a reservation or retired ownership; published close IDs stay pinned until delivery.
    pub fn release(self: *Store, index: u32) void {
        const slot = &self.slots[index];
        slot.state = .free;
        slot.next = self.free_head;
        self.free_head = index;
        self.active -= 1;
    }
};

const testing = @import("std").testing;

test "hidden native ownership selects the correct close path" {
    var rejected: Slot = .{ .state = .reserved, .generation = 3 };
    rejected.retainUnpublished(12, .tcp);
    try testing.expectEqual(@as(usize, 12), rejected.native);
    try testing.expectEqual(@as(u64, 3), rejected.generation);
    try testing.expectEqual(CloseAction.close_native, rejected.closeAction());

    var opening: Slot = .{ .state = .opening, .kind = .file, .references = 1 };
    opening.retainOpening(13, 4);
    try testing.expectEqual(@as(usize, 13), opening.native);
    try testing.expectEqual(@as(u32, 4), opening.opening_operation);
    try testing.expectEqual(CloseAction.none, opening.closeAction());
    opening.references = 0;
    try testing.expectEqual(CloseAction.detach, opening.closeAction());
}

test "repeated close requests preserve the first tag including zero" {
    var slot: Slot = .{ .state = .open, .native = 12 };

    try testing.expect(try slot.beginClose(0));
    try testing.expect(try slot.beginClose(99));
    try testing.expectEqual(State.closing, slot.state);
    try testing.expectEqual(@as(usize, 0), slot.close_tag);
    try testing.expectEqual(@as(usize, 12), slot.native);
}

test "unavailable resource states reject close requests" {
    var reserved: Slot = .{ .state = .reserved };
    var opening: Slot = .{ .state = .opening };
    var free: Slot = .{};
    var retired: Slot = .{ .state = .retired };

    try testing.expectError(error.InvalidState, reserved.beginClose(1));
    try testing.expectError(error.InvalidState, opening.beginClose(1));
    try testing.expectError(error.StaleHandle, free.beginClose(1));
    try testing.expectError(error.StaleHandle, retired.beginClose(1));
    try testing.expectEqual(State.reserved, reserved.state);
    try testing.expectEqual(State.opening, opening.state);
    try testing.expectEqual(State.free, free.state);
    try testing.expectEqual(State.retired, retired.state);
}

test "borrowed and pending resources cannot submit another close" {
    var slot: Slot = .{
        .state = .closing,
        .references = 1,
        .retry_queued = true,
        .unpublished = true,
    };

    try testing.expectEqual(CloseAction.none, slot.closeAction());

    slot.references = 0;
    slot.close_submitted = true;
    try testing.expectEqual(CloseAction.none, slot.closeAction());

    slot.close_submitted = false;
    try testing.expectEqual(CloseAction.retry, slot.closeAction());

    slot.state = .open;
    try testing.expectEqual(CloseAction.none, slot.closeAction());
}

test "unpublished resources close natively while published resources detach" {
    var slot: Slot = .{ .state = .closing };

    try testing.expectEqual(CloseAction.detach, slot.closeAction());

    slot.unpublished = true;
    try testing.expectEqual(CloseAction.close_native, slot.closeAction());

    slot.retry_queued = true;
    try testing.expectEqual(CloseAction.retry, slot.closeAction());
}

test "native retirement records the close error and leaves completion reserved" {
    var slot: Slot = .{
        .generation = 3,
        .state = .closing,
        .kind = .file,
        .native = 12,
        .close_tag = 9,
        .close_submitted = true,
    };

    slot.retireClose(5);

    try testing.expectEqualDeep(Slot{
        .generation = 3,
        .state = .closed,
        .kind = .file,
        .close_tag = 9,
        .close_error = 5,
    }, slot);
    try testing.expectEqual(CloseAction.none, slot.closeAction());
    try testing.expect(!try slot.beginClose(99));
    try testing.expectEqual(@as(usize, 9), slot.close_tag);
}
