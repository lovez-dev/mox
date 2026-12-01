//! Atomic admission closure with producer pins held through publication and wake return.
//! Callers own independent gates for distinct publication and resource lifetimes.

const errors = @import("../error.zig");

const Gate = @This();
const closed_bit = @as(usize, 1) << (@bitSizeOf(usize) - 1);

pub const Snapshot = struct { sealed: bool, active: usize };

state: usize = closed_bit,

/// Owner-only during startup, before any producer can enter this gate.
pub fn open(self: *Gate) void {
    @atomicStore(usize, &self.state, 0, .release);
}

/// Pin publication and its wake call; every successful entry requires one leave.
pub fn enter(self: *Gate) errors.Error!void {
    var state = @atomicLoad(usize, &self.state, .acquire);
    while (true) {
        if (state & closed_bit != 0) {
            return error.Closing;
        }
        if (@cmpxchgWeak(
            usize,
            &self.state,
            state,
            state + 1,
            .acq_rel,
            .acquire,
        )) |observed| {
            state = observed;
        } else {
            return;
        }
    }
}

pub fn leave(self: *Gate) void {
    _ = @atomicRmw(usize, &self.state, .Sub, 1, .release);
}

/// Reject new producers while retaining the pins of already admitted producers.
pub fn seal(self: *Gate) void {
    _ = @atomicRmw(usize, &self.state, .Or, closed_bit, .acq_rel);
}

pub fn snapshot(self: *const Gate) Snapshot {
    const state = @atomicLoad(usize, &self.state, .acquire);
    return .{ .sealed = state & closed_bit != 0, .active = state & ~closed_bit };
}

test "a default gate rejects admission until opened" {
    const testing = @import("std").testing;
    var gate: Gate = .{};

    try testing.expectEqualDeep(Snapshot{ .sealed = true, .active = 0 }, gate.snapshot());
    try testing.expectError(error.Closing, gate.enter());

    gate.open();
    try testing.expectEqualDeep(Snapshot{ .sealed = false, .active = 0 }, gate.snapshot());
}

test "an open gate counts multiple producer pins until each leaves" {
    const testing = @import("std").testing;
    var gate: Gate = .{};
    gate.open();

    try gate.enter();
    try gate.enter();
    try testing.expectEqualDeep(Snapshot{ .sealed = false, .active = 2 }, gate.snapshot());

    gate.leave();
    try testing.expectEqualDeep(Snapshot{ .sealed = false, .active = 1 }, gate.snapshot());
    gate.leave();
    try testing.expectEqualDeep(Snapshot{ .sealed = false, .active = 0 }, gate.snapshot());
}

test "sealing rejects new producers while existing pins drain" {
    const testing = @import("std").testing;
    var gate: Gate = .{};
    gate.open();
    try gate.enter();
    try gate.enter();

    gate.seal();
    gate.seal();
    try testing.expectError(error.Closing, gate.enter());
    try testing.expectEqualDeep(Snapshot{ .sealed = true, .active = 2 }, gate.snapshot());

    gate.leave();
    try testing.expectError(error.Closing, gate.enter());
    try testing.expectEqualDeep(Snapshot{ .sealed = true, .active = 1 }, gate.snapshot());
    gate.leave();
    try testing.expectEqualDeep(Snapshot{ .sealed = true, .active = 0 }, gate.snapshot());
}
