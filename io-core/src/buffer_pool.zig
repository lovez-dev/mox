//! Fixed-size, preallocated buffers for one owning worker.
//!
//! A pool has one owner and is not thread-safe; do not copy an initialized pool. Move it
//! only while no calls are in progress. Release every lease and stop all users before deinit;
//! the allocator must outlive the pool. Buffer contents are uninitialized and not cleared.
const std = @import("std");
const instance_id = @import("instance_id.zig");

pub const BufferPool = struct {
    allocator: std.mem.Allocator,
    identity: u64,
    storage: []u8,
    slots: []Slot,
    buffer_size: usize,
    free_head: ?usize,

    pub const Options = struct {
        /// Maximum bytes in one lease. Zero permits only zero-byte leases.
        buffer_size: usize,
        /// Number of simultaneous leases. Zero creates an always-exhausted pool.
        capacity: usize,
    };

    pub const Token = struct {
        /// Never-reused identity of the originating pool instance.
        pool: u64,
        slot: usize,
        generation: u64,
    };

    pub const Lease = struct {
        /// Exactly the requested length. Valid exclusively until successful release.
        /// Copies of this slice and token become invalid when any copy is released.
        bytes: []u8,
        token: Token,
    };

    const Slot = struct {
        generation: u64 = 1,
        in_use: bool = false,
        next_free: ?usize,
    };

    pub const InitError = std.mem.Allocator.Error || error{ SizeOverflow, IdentityExhausted };
    pub const AcquireError = error{ CapacityExceeded, RequestTooLarge };
    pub const ReleaseError = error{InvalidLease};

    /// Allocates all payload and metadata storage up front. No subsequent operation allocates.
    pub fn init(allocator: std.mem.Allocator, options: Options) InitError!BufferPool {
        const byte_count = std.math.mul(usize, options.buffer_size, options.capacity) catch {
            return error.SizeOverflow;
        };
        _ = std.math.mul(usize, @sizeOf(Slot), options.capacity) catch {
            return error.SizeOverflow;
        };

        const identity = instance_id.next() catch return error.IdentityExhausted;
        const storage = try allocator.alloc(u8, byte_count);
        errdefer allocator.free(storage);
        const slots = try allocator.alloc(Slot, options.capacity);
        errdefer allocator.free(slots);

        for (slots, 0..) |*slot, index| {
            slot.* = .{
                .next_free = if (index + 1 < slots.len) index + 1 else null,
            };
        }

        return .{
            .allocator = allocator,
            .identity = identity,
            .storage = storage,
            .slots = slots,
            .buffer_size = options.buffer_size,
            .free_head = if (slots.len > 0) 0 else null,
        };
    }

    /// Invalidates this pool. The caller must first release all leases and stop all users.
    pub fn deinit(self: *BufferPool) void {
        self.allocator.free(self.slots);
        self.allocator.free(self.storage);
        self.* = undefined;
    }

    /// Returns an exclusive lease; zero bytes still consumes one slot.
    /// Oversized requests fail before capacity is considered.
    pub fn acquire(self: *BufferPool, size: usize) AcquireError!Lease {
        if (size > self.buffer_size) {
            return error.RequestTooLarge;
        }
        const index = self.free_head orelse return error.CapacityExceeded;
        const slot = &self.slots[index];
        self.free_head = slot.next_free;
        slot.in_use = true;
        slot.next_free = null;

        const offset = index * self.buffer_size;
        return .{
            .bytes = self.storage[offset .. offset + size],
            .token = .{
                .pool = self.identity,
                .slot = index,
                .generation = slot.generation,
            },
        };
    }

    /// Rejects a duplicate, stale, foreign, or structurally invalid lease without mutation.
    /// Tokens are lifetime checks, not security credentials; callers must not forge them.
    pub fn release(self: *BufferPool, lease: Lease) ReleaseError!void {
        if (lease.token.pool != self.identity or
            lease.token.slot >= self.slots.len)
        {
            return error.InvalidLease;
        }
        const index = lease.token.slot;
        const slot = &self.slots[index];
        if (!slot.in_use or slot.generation != lease.token.generation) {
            return error.InvalidLease;
        }
        const offset = index * self.buffer_size;
        if (lease.bytes.ptr != self.storage[offset..].ptr or
            lease.bytes.len > self.buffer_size)
        {
            return error.InvalidLease;
        }

        slot.in_use = false;
        // Retire rather than wrap a generation and allow an ancient token to match again.
        if (slot.generation == std.math.maxInt(u64)) {
            return;
        }
        slot.generation += 1;
        slot.next_free = self.free_head;
        self.free_head = index;
    }
};

test "leases are exclusive and exhaustion recovers after release" {
    var pool = try BufferPool.init(std.testing.allocator, .{ .buffer_size = 8, .capacity = 2 });
    defer pool.deinit();

    const first = try pool.acquire(8);
    const second = try pool.acquire(3);
    @memset(first.bytes, 17);
    @memset(second.bytes, 29);

    try std.testing.expectEqualSlices(u8, &.{ 17, 17, 17, 17, 17, 17, 17, 17 }, first.bytes);
    try std.testing.expectEqualSlices(u8, &.{ 29, 29, 29 }, second.bytes);
    try std.testing.expectError(error.CapacityExceeded, pool.acquire(1));
    try std.testing.expectError(error.RequestTooLarge, pool.acquire(9));

    try pool.release(first);
    const reused = try pool.acquire(4);
    try std.testing.expectEqual(first.token.slot, reused.token.slot);
    try std.testing.expect(first.token.generation != reused.token.generation);
    try pool.release(reused);
    try pool.release(second);
}

test "duplicate and stale releases preserve a currently leased slot" {
    var pool = try BufferPool.init(std.testing.allocator, .{ .buffer_size = 8, .capacity = 1 });
    defer pool.deinit();

    const first = try pool.acquire(1);
    try pool.release(first);
    try std.testing.expectError(error.InvalidLease, pool.release(first));

    const current = try pool.acquire(1);
    try std.testing.expectError(error.InvalidLease, pool.release(first));
    try std.testing.expectError(error.CapacityExceeded, pool.acquire(1));
    try pool.release(current);
}

test "foreign and out of range leases are rejected" {
    var first = try BufferPool.init(std.testing.allocator, .{ .buffer_size = 1, .capacity = 1 });
    defer first.deinit();
    var second = try BufferPool.init(std.testing.allocator, .{ .buffer_size = 1, .capacity = 1 });
    defer second.deinit();
    const lease = try first.acquire(1);
    defer first.release(lease) catch unreachable;

    try std.testing.expectError(error.InvalidLease, second.release(lease));
    var invalid = lease;
    invalid.token.slot = 1;
    try std.testing.expectError(error.InvalidLease, first.release(invalid));
    invalid = lease;
    var foreign_bytes: [1]u8 = undefined;
    invalid.bytes = &foreign_bytes;
    try std.testing.expectError(error.InvalidLease, first.release(invalid));
}

test "stale leases cannot cross a deinit and reinitialization" {
    var first = try BufferPool.init(std.testing.allocator, .{ .buffer_size = 1, .capacity = 1 });
    const stale = try first.acquire(1);
    try first.release(stale);
    first.deinit();

    var second = try BufferPool.init(std.testing.allocator, .{ .buffer_size = 1, .capacity = 1 });
    defer second.deinit();
    const current = try second.acquire(1);

    try std.testing.expectError(error.InvalidLease, second.release(stale));
    try std.testing.expectError(error.CapacityExceeded, second.acquire(1));
    try second.release(current);
}

test "zero size leases consume capacity and zero capacity is exhausted" {
    var pool = try BufferPool.init(std.testing.allocator, .{ .buffer_size = 0, .capacity = 1 });
    defer pool.deinit();
    const lease = try pool.acquire(0);
    try std.testing.expectEqual(@as(usize, 0), lease.bytes.len);
    try std.testing.expectError(error.CapacityExceeded, pool.acquire(0));
    try std.testing.expectError(error.RequestTooLarge, pool.acquire(1));
    try pool.release(lease);

    var empty = try BufferPool.init(std.testing.allocator, .{ .buffer_size = 0, .capacity = 0 });
    defer empty.deinit();
    try std.testing.expectError(error.CapacityExceeded, empty.acquire(0));
}

test "initialization rejects payload and metadata size overflow" {
    try std.testing.expectError(error.SizeOverflow, BufferPool.init(std.testing.allocator, .{
        .buffer_size = std.math.maxInt(usize),
        .capacity = 2,
    }));
    try std.testing.expectError(error.SizeOverflow, BufferPool.init(std.testing.allocator, .{
        .buffer_size = 0,
        .capacity = std.math.maxInt(usize),
    }));
}

fn exerciseAllocationFailure(allocator: std.mem.Allocator) !void {
    var pool = try BufferPool.init(allocator, .{ .buffer_size = 64, .capacity = 4 });
    defer pool.deinit();
    const lease = try pool.acquire(12);
    try pool.release(lease);
}

test "initialization cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseAllocationFailure,
        .{},
    );
}

test "acquire and release succeed after allocator begins rejecting all allocations" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var pool = try BufferPool.init(failing.allocator(), .{ .buffer_size = 8, .capacity = 1 });
    defer pool.deinit();
    failing.fail_index = failing.alloc_index;

    const lease = try pool.acquire(8);
    try pool.release(lease);
    try std.testing.expect(!failing.has_induced_failure);
}
