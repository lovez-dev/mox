//! Bounded multi-producer inbox with one owner-side consumer.

const Error = @import("../error.zig").Error;
const AdmissionGate = @import("admission_gate.zig");

pub const Stats = struct {
    capacity: usize = 0,
    queued: usize = 0,
    high_water: usize = 0,
    posted: u64 = 0,
    processed: u64 = 0,
    rejected: u64 = 0,
    errors: u64 = 0,
    active_producers: usize = 0,
    sealed: bool = true,
};

pub fn Inbox(comptime Command: type) type {
    return struct {
        const Self = @This();

        // Sequence numbers distinguish free and published cells across ring wraparound.
        pub const Cell = struct { sequence: usize, command: Command = undefined };

        storage: []Cell = &.{},
        // Separate producer and consumer cursors to avoid sharing their cache line on
        // typical targets; sequence numbers, not these counters, publish each payload.
        tail: usize align(64) = 0,
        head: usize align(64) = 0,
        // This gate pins queue publication through wake return, independently of Runtime admission.
        gate: AdmissionGate align(64) = .{},
        wake_pending: u32 = 0,

        posted: u64 = 0,
        rejected: u64 = 0,
        high_water: usize = 0,
        processed: u64 = 0,
        errors: u64 = 0,

        /// Storage is empty or a power of two; its address remains stable while producers run.
        pub fn init(self: *Self, storage: []Cell) void {
            self.* = .{ .storage = storage };
            for (storage, 0..) |*cell, index| {
                cell.* = .{ .sequence = index };
            }
            self.gate.open();
        }

        /// Seal before joining producers. The Loop must outlive every producer.
        pub fn seal(self: *Self) void {
            self.gate.seal();
        }

        fn enter(self: *Self) Error!void {
            self.gate.enter() catch |err| {
                _ = @atomicRmw(u64, &self.rejected, .Add, 1, .monotonic);
                return err;
            };
        }

        /// Multi-producer admission copies Command only; any referenced data stays caller-
        /// owned until the owner processes it. wake/context remain valid through return.
        /// A claimed but not yet published head cell can temporarily hide later commands.
        pub fn post(
            self: *Self,
            command: Command,
            context: anytype,
            comptime wake: fn (@TypeOf(context)) void,
        ) Error!void {
            try self.enter();
            defer self.gate.leave();
            if (self.storage.len == 0) {
                _ = @atomicRmw(u64, &self.rejected, .Add, 1, .monotonic);
                return error.QueueFull;
            }
            var position = @atomicLoad(usize, &self.tail, .monotonic);
            const cell = while (true) {
                const candidate = &self.storage[position & (self.storage.len - 1)];
                const sequence = @atomicLoad(usize, &candidate.sequence, .acquire);
                const difference: isize = @bitCast(sequence -% position);
                // For one cell, publication and release use the same sequence. Only the
                // consumer's head store proves the previous payload has been copied.
                const available = difference == 0 and (self.storage.len != 1 or
                    @atomicLoad(usize, &self.head, .acquire) == position);
                if (available) {
                    if (@cmpxchgWeak(
                        usize,
                        &self.tail,
                        position,
                        position +% 1,
                        .monotonic,
                        .monotonic,
                    )) |observed| {
                        position = observed;
                    } else {
                        break candidate;
                    }
                } else if (difference <= 0) {
                    _ = @atomicRmw(u64, &self.rejected, .Add, 1, .monotonic);
                    return error.QueueFull;
                } else {
                    position = @atomicLoad(usize, &self.tail, .monotonic);
                }
            };

            const depth = @min(
                position +% 1 -% @atomicLoad(usize, &self.head, .acquire),
                self.storage.len,
            );
            var peak = @atomicLoad(usize, &self.high_water, .monotonic);
            while (peak < depth) {
                if (@cmpxchgWeak(
                    usize,
                    &self.high_water,
                    peak,
                    depth,
                    .monotonic,
                    .monotonic,
                )) |observed| {
                    peak = observed;
                } else {
                    break;
                }
            }
            cell.command = command;
            _ = @atomicRmw(u64, &self.posted, .Add, 1, .monotonic);
            // Publish the payload before signaling its availability.
            @atomicStore(usize, &cell.sequence, position +% 1, .release);
            // Coalesce notifications until prepareWait rearms them. Under load this avoids
            // one native wake per command without assuming the consumer is currently asleep.
            if (@atomicRmw(u32, &self.wake_pending, .Xchg, 1, .acq_rel) == 0) {
                wake(context);
            }
        }

        /// Single-consumer only. Null means the head is not published yet, not that all
        /// producers have finished; use seal plus quiescent before releasing storage.
        pub fn pop(self: *Self) ?Command {
            if (self.storage.len == 0) {
                return null;
            }
            const position = @atomicLoad(usize, &self.head, .monotonic);
            const cell = &self.storage[position & (self.storage.len - 1)];
            if (@atomicLoad(usize, &cell.sequence, .acquire) != position +% 1) {
                return null;
            }
            const command = cell.command;
            // Publish reuse only after copying the payload out of the claimed cell.
            @atomicStore(usize, &cell.sequence, position +% self.storage.len, .release);
            @atomicStore(usize, &self.head, position +% 1, .release);
            self.processed +|= 1;
            return command;
        }

        pub fn ready(self: *const Self) bool {
            if (self.storage.len == 0) {
                return false;
            }
            const position = @atomicLoad(usize, &self.head, .monotonic);
            const cell = &self.storage[position & (self.storage.len - 1)];
            return @atomicLoad(usize, &cell.sequence, .acquire) == position +% 1;
        }

        /// Owner-only rearm before blocking. True requires a nonblocking poll; producers
        /// publishing after the recheck will issue a fresh native wake.
        pub fn prepareWait(self: *Self) bool {
            if (self.storage.len == 0) {
                return false;
            }
            // Clear, then recheck: a racing producer either becomes visible or wakes us.
            _ = @atomicRmw(u32, &self.wake_pending, .Xchg, 0, .acq_rel);
            return self.ready();
        }

        /// True only after claimed cells are consumed and every admitted producer returns.
        pub fn quiescent(self: *const Self) bool {
            const gate = self.gate.snapshot();
            if (gate.active != 0) {
                return false;
            }
            const tail = @atomicLoad(usize, &self.tail, .acquire);
            const head = @atomicLoad(usize, &self.head, .acquire);
            return tail == head;
        }

        /// Concurrent approximate counters, not an atomic snapshot of the entire queue.
        pub fn stats(self: *const Self) Stats {
            const gate = self.gate.snapshot();
            return .{
                .capacity = self.storage.len,
                .queued = @atomicLoad(usize, &self.tail, .acquire) -%
                    @atomicLoad(usize, &self.head, .acquire),
                .high_water = @atomicLoad(usize, &self.high_water, .monotonic),
                .posted = @atomicLoad(u64, &self.posted, .monotonic),
                .rejected = @atomicLoad(u64, &self.rejected, .monotonic),
                .processed = self.processed,
                .errors = self.errors,
                .active_producers = gate.active,
                .sealed = gate.sealed,
            };
        }
    };
}

fn ignoreWake(_: void) void {}

test "a single inbox cell rejects posts until its payload is copied out" {
    const testing = @import("std").testing;
    const Queue = Inbox(u32);
    var cells: [1]Queue.Cell = undefined;
    var queue: Queue = .{};
    queue.init(&cells);

    try queue.post(10, {}, ignoreWake);
    try testing.expectError(error.QueueFull, queue.post(20, {}, ignoreWake));
    try testing.expectEqual(@as(?u32, 10), queue.pop());

    try queue.post(20, {}, ignoreWake);
    queue.seal();
    try testing.expect(!queue.quiescent());
    try testing.expectEqual(@as(?u32, 20), queue.pop());
    try testing.expect(queue.quiescent());
}
