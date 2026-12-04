//! Bounded, single-owner runtime control plane. This module performs no I/O.
//!
//! Calls must be serialized by one owner, including lease release and observations.
//! No OS threads, pollers, sockets, or background tasks are created. `workers` is a
//! validated configuration value for a future backend, not a running thread count.
//! Initialization allocates all metadata; subsequent methods do not allocate.
//!
//! Do not copy an initialized Runtime. Leases may be copied, but a successful release
//! invalidates every copy. Lease tokens are lifetime checks, not security credentials.
//! All tokens expire at deinit and must never be used with a later initialization,
//! even if the allocator reuses an address. The allocator must outlive the runtime.

const std = @import("std");
const instance_id = @import("instance_id.zig");

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    configuration: Options,
    lifecycle: State = .running,
    connections: LeaseTable,
    operations: LeaseTable,

    /// Explicit upper bound on configured workers; no environment is consulted.
    pub const max_workers: usize = 1024;

    pub const Options = struct {
        workers: usize = 1,
        max_connections: usize = 1024,
        max_operations: usize = 4096,
    };

    pub const State = enum {
        running,
        draining,
        stopped,
        deinitialized,
    };

    /// Reports implemented behavior, not planned native backend features.
    pub const Capabilities = struct {
        native_io: bool,
        worker_threads: bool,
        thread_safe: bool,
        bounded_capacity: bool,
        allocation_free_after_init: bool,
    };

    pub const Capacity = struct {
        connections_in_use: usize,
        connections_available: usize,
        operations_in_use: usize,
        operations_available: usize,
    };

    pub const InitError = std.mem.Allocator.Error || error{
        InvalidWorkerCount,
        InvalidConnectionLimit,
        InvalidOperationLimit,
        SizeOverflow,
        IdentityExhausted,
    };
    pub const AcquireError = error{ Closed, CapacityExceeded };
    pub const ReleaseError = error{InvalidLease};
    pub const DeinitError = error{OutstandingLeases};

    /// Reserves capacity only; does not represent an open socket.
    pub const ConnectionLease = struct {
        token: Token,

        /// The explicit runtime argument permits foreign-owner validation.
        /// Releasing an invalid token leaves capacity and lifecycle unchanged.
        pub fn release(self: ConnectionLease, runtime: *Runtime) ReleaseError!void {
            if (runtime.lifecycle == .deinitialized) {
                return error.InvalidLease;
            }
            try runtime.connections.release(self.token);
            runtime.finishShutdownIfDrained();
        }
    };

    /// Reserves capacity only; does not submit, cancel, or complete native I/O.
    pub const OperationLease = struct {
        token: Token,

        /// Release only after any associated backend operation has actually completed
        /// and stopped accessing its borrowed buffers, including late cancellation.
        pub fn release(self: OperationLease, runtime: *Runtime) ReleaseError!void {
            if (runtime.lifecycle == .deinitialized) {
                return error.InvalidLease;
            }
            try runtime.operations.release(self.token);
            runtime.finishShutdownIfDrained();
        }
    };

    /// Validates options before allocating. Connection and operation limits must be
    /// positive, metadata byte counts must fit usize, and workers must be 1..max_workers.
    /// Failure frees partial allocations and leaves no runtime to deinitialize.
    pub fn init(allocator: std.mem.Allocator, options: Options) InitError!Runtime {
        if (options.workers == 0 or options.workers > max_workers) {
            return error.InvalidWorkerCount;
        }
        if (options.max_connections == 0) {
            return error.InvalidConnectionLimit;
        }
        if (options.max_operations == 0) {
            return error.InvalidOperationLimit;
        }
        const connection_bytes = std.math.mul(
            usize,
            @sizeOf(LeaseTable.Slot),
            options.max_connections,
        ) catch return error.SizeOverflow;
        const operation_bytes = std.math.mul(
            usize,
            @sizeOf(LeaseTable.Slot),
            options.max_operations,
        ) catch return error.SizeOverflow;
        _ = std.math.add(usize, connection_bytes, operation_bytes) catch {
            return error.SizeOverflow;
        };

        const connection_identity = instance_id.next() catch return error.IdentityExhausted;
        const operation_identity = instance_id.next() catch return error.IdentityExhausted;
        const connections = try LeaseTable.init(allocator, options.max_connections, connection_identity);
        errdefer allocator.free(connections.slots);
        const operations = try LeaseTable.init(allocator, options.max_operations, operation_identity);
        return .{
            .allocator = allocator,
            .configuration = options,
            .connections = connections,
            .operations = operations,
        };
    }

    /// Refuses to free metadata while leases remain; failure does not change state.
    /// May be called directly on an idle runtime or after draining. Idempotent after
    /// success; observations and rejected acquisitions remain safe until reinit.
    /// Does not dispose of sockets or operations managed by another component.
    pub fn deinit(self: *Runtime) DeinitError!void {
        if (self.lifecycle == .deinitialized) {
            return;
        }
        if (self.connections.in_use != 0 or self.operations.in_use != 0) {
            return error.OutstandingLeases;
        }
        self.allocator.free(self.operations.slots);
        self.allocator.free(self.connections.slots);
        self.operations = .{};
        self.connections = .{};
        self.lifecycle = .deinitialized;
    }

    pub fn state(self: *const Runtime) State {
        return self.lifecycle;
    }

    pub fn capabilities(self: *const Runtime) Capabilities {
        _ = self;
        return .{
            .native_io = false,
            .worker_threads = false,
            .thread_safe = false,
            .bounded_capacity = true,
            .allocation_free_after_init = true,
        };
    }

    /// Returns the configured worker count. This control plane creates zero threads.
    pub fn workerCount(self: *const Runtime) usize {
        return self.configuration.workers;
    }

    /// Point-in-time accounting, not a reservation. Generation-exhausted slots are
    /// permanently retired and excluded from available capacity instead of wrapping.
    pub fn capacity(self: *const Runtime) Capacity {
        return .{
            .connections_in_use = self.connections.in_use,
            .connections_available = self.connections.available(),
            .operations_in_use = self.operations.in_use,
            .operations_available = self.operations.available(),
        };
    }

    /// True exactly when a new connection lease could be acquired at this instant.
    pub fn isAccepting(self: *const Runtime) bool {
        return self.lifecycle == .running and self.connections.free_head != null;
    }

    /// True exactly when a new operation lease could be acquired at this instant.
    /// Operation capacity is independent of connection capacity (e.g. file I/O).
    pub fn canAcceptWork(self: *const Runtime) bool {
        return self.lifecycle == .running and self.operations.free_head != null;
    }

    /// O(1); Closed takes precedence over CapacityExceeded. No waiting or allocation.
    pub fn tryAcquireConnection(self: *Runtime) AcquireError!ConnectionLease {
        if (self.lifecycle != .running) {
            return error.Closed;
        }
        return .{ .token = try self.connections.acquire() };
    }

    /// O(1); reserves an independent operation slot without submitting work.
    pub fn tryAcquireOperation(self: *Runtime) AcquireError!OperationLease {
        if (self.lifecycle != .running) {
            return error.Closed;
        }
        return .{ .token = try self.operations.acquire() };
    }

    /// Idempotently freezes admission of BOTH connections and operations. Existing
    /// leases may still be released; the last release transitions draining to stopped.
    /// This is an accounting barrier, not an event-loop drain: it does not wait,
    /// cancel I/O, close sockets, enforce a deadline, or admit follow-up operations.
    /// A future backend must orchestrate its graceful drain before this barrier.
    pub fn beginShutdown(self: *Runtime) void {
        if (self.lifecycle == .running) {
            self.lifecycle = .draining;
            self.finishShutdownIfDrained();
        }
    }

    fn finishShutdownIfDrained(self: *Runtime) void {
        if (self.lifecycle == .draining and
            self.connections.in_use == 0 and self.operations.in_use == 0)
        {
            self.lifecycle = .stopped;
        }
    }
};

const Token = struct {
    owner: u64,
    slot: usize,
    generation: u64,
};

const LeaseTable = struct {
    identity: u64 = 0,
    slots: []Slot = &.{},
    free_head: ?usize = null,
    in_use: usize = 0,
    retired: usize = 0,

    const Slot = struct {
        generation: u64 = 1,
        leased: bool = false,
        next_free: ?usize,
    };

    fn init(allocator: std.mem.Allocator, count: usize, identity: u64) std.mem.Allocator.Error!LeaseTable {
        const slots = try allocator.alloc(Slot, count);
        for (slots, 0..) |*slot, index| {
            slot.* = .{
                .next_free = if (index + 1 < slots.len) index + 1 else null,
            };
        }
        return .{ .identity = identity, .slots = slots, .free_head = 0 };
    }

    fn available(self: *const LeaseTable) usize {
        return self.slots.len - self.in_use - self.retired;
    }

    fn acquire(self: *LeaseTable) error{CapacityExceeded}!Token {
        const index = self.free_head orelse return error.CapacityExceeded;
        const slot = &self.slots[index];
        self.free_head = slot.next_free;
        slot.next_free = null;
        slot.leased = true;
        self.in_use += 1;
        return .{
            .owner = self.identity,
            .slot = index,
            .generation = slot.generation,
        };
    }

    fn release(self: *LeaseTable, token: Token) Runtime.ReleaseError!void {
        if (token.owner != self.identity or token.slot >= self.slots.len) {
            return error.InvalidLease;
        }
        const slot = &self.slots[token.slot];
        if (!slot.leased or token.generation != slot.generation) {
            return error.InvalidLease;
        }

        slot.leased = false;
        self.in_use -= 1;
        if (slot.generation == std.math.maxInt(u64)) {
            self.retired += 1;
            return;
        }
        slot.generation += 1;
        slot.next_free = self.free_head;
        self.free_head = token.slot;
    }
};

test "initial state and capabilities describe only the implemented control plane" {
    var runtime = try Runtime.init(std.testing.allocator, .{
        .workers = 4,
        .max_connections = 2,
        .max_operations = 3,
    });
    defer runtime.deinit() catch unreachable;

    try std.testing.expectEqual(Runtime.State.running, runtime.state());
    try std.testing.expectEqual(@as(usize, 4), runtime.workerCount());
    try std.testing.expectEqual(Runtime.Capacity{
        .connections_in_use = 0,
        .connections_available = 2,
        .operations_in_use = 0,
        .operations_available = 3,
    }, runtime.capacity());
    try std.testing.expect(runtime.isAccepting());
    try std.testing.expect(runtime.canAcceptWork());
    try std.testing.expectEqual(Runtime.Capabilities{
        .native_io = false,
        .worker_threads = false,
        .thread_safe = false,
        .bounded_capacity = true,
        .allocation_free_after_init = true,
    }, runtime.capabilities());
}

test "connection and operation capacities exhaust independently and recover" {
    var runtime = try Runtime.init(std.testing.allocator, .{
        .max_connections = 1,
        .max_operations = 1,
    });
    defer runtime.deinit() catch unreachable;

    const connection = try runtime.tryAcquireConnection();
    try std.testing.expect(!runtime.isAccepting());
    try std.testing.expect(runtime.canAcceptWork());
    try std.testing.expectError(error.CapacityExceeded, runtime.tryAcquireConnection());

    const operation = try runtime.tryAcquireOperation();
    try std.testing.expect(!runtime.canAcceptWork());
    try std.testing.expectError(error.CapacityExceeded, runtime.tryAcquireOperation());
    try std.testing.expectEqual(@as(usize, 1), runtime.capacity().connections_in_use);
    try std.testing.expectEqual(@as(usize, 1), runtime.capacity().operations_in_use);

    try connection.release(&runtime);
    try operation.release(&runtime);
    try std.testing.expect(runtime.isAccepting());
    try std.testing.expect(runtime.canAcceptWork());
    const next_connection = try runtime.tryAcquireConnection();
    const next_operation = try runtime.tryAcquireOperation();
    try next_connection.release(&runtime);
    try next_operation.release(&runtime);
}

test "shutdown freezes admission and stops only after both kinds of lease drain" {
    var runtime = try Runtime.init(std.testing.allocator, .{
        .max_connections = 1,
        .max_operations = 1,
    });
    defer runtime.deinit() catch unreachable;
    const connection = try runtime.tryAcquireConnection();
    const operation = try runtime.tryAcquireOperation();

    runtime.beginShutdown();
    runtime.beginShutdown();
    try std.testing.expectEqual(Runtime.State.draining, runtime.state());
    try std.testing.expect(!runtime.isAccepting());
    try std.testing.expect(!runtime.canAcceptWork());
    try std.testing.expectError(error.Closed, runtime.tryAcquireConnection());
    try std.testing.expectError(error.Closed, runtime.tryAcquireOperation());

    try connection.release(&runtime);
    try std.testing.expectEqual(Runtime.State.draining, runtime.state());
    try operation.release(&runtime);
    try std.testing.expectEqual(Runtime.State.stopped, runtime.state());
    runtime.beginShutdown();
    try std.testing.expectEqual(Runtime.State.stopped, runtime.state());
    try std.testing.expectError(error.Closed, runtime.tryAcquireConnection());
    try std.testing.expectError(error.Closed, runtime.tryAcquireOperation());
}

test "shutdown of an idle runtime stops immediately" {
    var runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit() catch unreachable;

    runtime.beginShutdown();
    try std.testing.expectEqual(Runtime.State.stopped, runtime.state());
}

test "deinit refuses outstanding leases without changing admission or accounting" {
    var runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit() catch unreachable;
    const connection = try runtime.tryAcquireConnection();
    const operation = try runtime.tryAcquireOperation();
    const before = runtime.capacity();

    try std.testing.expectError(error.OutstandingLeases, runtime.deinit());
    try std.testing.expectEqual(Runtime.State.running, runtime.state());
    try std.testing.expectEqual(before, runtime.capacity());
    try connection.release(&runtime);
    try std.testing.expectError(error.OutstandingLeases, runtime.deinit());
    try operation.release(&runtime);
}

test "deinit is idempotent and observations and rejections remain safe" {
    var runtime = try Runtime.init(std.testing.allocator, .{});
    const connection = try runtime.tryAcquireConnection();
    const operation = try runtime.tryAcquireOperation();
    try connection.release(&runtime);
    try operation.release(&runtime);

    try runtime.deinit();
    try runtime.deinit();
    runtime.beginShutdown();
    try std.testing.expectEqual(Runtime.State.deinitialized, runtime.state());
    try std.testing.expect(!runtime.isAccepting());
    try std.testing.expect(!runtime.canAcceptWork());
    try std.testing.expectEqual(@as(usize, 0), runtime.capacity().connections_available);
    try std.testing.expectEqual(@as(usize, 0), runtime.capacity().operations_available);
    try std.testing.expectError(error.Closed, runtime.tryAcquireConnection());
    try std.testing.expectError(error.Closed, runtime.tryAcquireOperation());
    try std.testing.expectError(error.InvalidLease, connection.release(&runtime));
    try std.testing.expectError(error.InvalidLease, operation.release(&runtime));
}

test "duplicate and stale connection leases cannot release a replacement" {
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_connections = 1 });
    defer runtime.deinit() catch unreachable;
    const old = try runtime.tryAcquireConnection();
    const copied = old;
    try old.release(&runtime);
    try std.testing.expectError(error.InvalidLease, copied.release(&runtime));
    const current = try runtime.tryAcquireConnection();

    try std.testing.expectError(error.InvalidLease, old.release(&runtime));
    try std.testing.expectError(error.CapacityExceeded, runtime.tryAcquireConnection());
    try current.release(&runtime);
}

test "duplicate and stale operation leases cannot release a replacement" {
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_operations = 1 });
    defer runtime.deinit() catch unreachable;
    const old = try runtime.tryAcquireOperation();
    try old.release(&runtime);
    try std.testing.expectError(error.InvalidLease, old.release(&runtime));
    const current = try runtime.tryAcquireOperation();

    try std.testing.expectError(error.InvalidLease, old.release(&runtime));
    try std.testing.expectError(error.CapacityExceeded, runtime.tryAcquireOperation());
    try current.release(&runtime);
}

test "foreign leases cannot mutate another runtime" {
    var first = try Runtime.init(std.testing.allocator, .{});
    defer first.deinit() catch unreachable;
    var second = try Runtime.init(std.testing.allocator, .{});
    defer second.deinit() catch unreachable;
    const connection = try first.tryAcquireConnection();
    const operation = try first.tryAcquireOperation();
    const before = second.capacity();

    try std.testing.expectError(error.InvalidLease, connection.release(&second));
    try std.testing.expectError(error.InvalidLease, operation.release(&second));
    try std.testing.expectEqual(before, second.capacity());
    try connection.release(&first);
    try operation.release(&first);
}

test "stale leases cannot cross a deinit and reinitialization" {
    var first = try Runtime.init(std.testing.allocator, .{ .max_connections = 1 });
    const stale = try first.tryAcquireConnection();
    try stale.release(&first);
    try first.deinit();
    defer first.deinit() catch unreachable;

    var second = try Runtime.init(std.testing.allocator, .{ .max_connections = 1 });
    defer second.deinit() catch unreachable;
    const current = try second.tryAcquireConnection();

    try std.testing.expectError(error.InvalidLease, stale.release(&second));
    try std.testing.expectEqual(@as(usize, 1), second.capacity().connections_in_use);
    try current.release(&second);
}

test "out of range and wrong generation leases do not alter capacity" {
    var runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit() catch unreachable;
    const connection = try runtime.tryAcquireConnection();
    const operation = try runtime.tryAcquireOperation();
    const before = runtime.capacity();
    var invalid_connection = connection;
    invalid_connection.token.slot = std.math.maxInt(usize);
    var invalid_operation = operation;
    invalid_operation.token.generation = 0;

    try std.testing.expectError(error.InvalidLease, invalid_connection.release(&runtime));
    try std.testing.expectError(error.InvalidLease, invalid_operation.release(&runtime));
    try std.testing.expectEqual(before, runtime.capacity());
    try connection.release(&runtime);
    try operation.release(&runtime);
}

test "invalid releases during shutdown cannot complete draining prematurely" {
    var runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit() catch unreachable;
    const connection = try runtime.tryAcquireConnection();
    const operation = try runtime.tryAcquireOperation();
    runtime.beginShutdown();
    try connection.release(&runtime);

    try std.testing.expectError(error.InvalidLease, connection.release(&runtime));
    try std.testing.expectEqual(Runtime.State.draining, runtime.state());
    try std.testing.expectError(error.OutstandingLeases, runtime.deinit());
    try operation.release(&runtime);
    try std.testing.expectEqual(Runtime.State.stopped, runtime.state());
}

test "invalid worker bounds fail before allocation" {
    try std.testing.expectError(error.InvalidWorkerCount, Runtime.init(
        std.testing.failing_allocator,
        .{ .workers = 0 },
    ));
    try std.testing.expectError(error.InvalidWorkerCount, Runtime.init(
        std.testing.failing_allocator,
        .{ .workers = Runtime.max_workers + 1 },
    ));
}

test "worker upper bound is accepted without starting threads" {
    var runtime = try Runtime.init(std.testing.allocator, .{
        .workers = Runtime.max_workers,
        .max_connections = 1,
        .max_operations = 1,
    });
    defer runtime.deinit() catch unreachable;

    try std.testing.expectEqual(Runtime.max_workers, runtime.workerCount());
    try std.testing.expect(!runtime.capabilities().worker_threads);
}

test "zero capacity limits fail before allocation" {
    try std.testing.expectError(error.InvalidConnectionLimit, Runtime.init(
        std.testing.failing_allocator,
        .{ .max_connections = 0 },
    ));
    try std.testing.expectError(error.InvalidOperationLimit, Runtime.init(
        std.testing.failing_allocator,
        .{ .max_operations = 0 },
    ));
}

test "metadata overflow fails before allocation for either table" {
    try std.testing.expectError(error.SizeOverflow, Runtime.init(
        std.testing.failing_allocator,
        .{ .max_connections = std.math.maxInt(usize) },
    ));
    try std.testing.expectError(error.SizeOverflow, Runtime.init(
        std.testing.failing_allocator,
        .{ .max_operations = std.math.maxInt(usize) },
    ));
    const count = std.math.maxInt(usize) / @sizeOf(LeaseTable.Slot);
    try std.testing.expectError(error.SizeOverflow, Runtime.init(
        std.testing.failing_allocator,
        .{ .max_connections = count, .max_operations = count },
    ));
}

fn exerciseAllocationFailures(allocator: std.mem.Allocator) !void {
    var runtime = try Runtime.init(allocator, .{ .max_connections = 2, .max_operations = 2 });
    defer runtime.deinit() catch unreachable;
    const connection = try runtime.tryAcquireConnection();
    const operation = try runtime.tryAcquireOperation();
    runtime.beginShutdown();
    try connection.release(&runtime);
    try operation.release(&runtime);
    try std.testing.expectEqual(Runtime.State.stopped, runtime.state());
}

test "every initialization allocation failure frees partial storage" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseAllocationFailures,
        .{},
    );
}

test "acquisition release shutdown and deinit need no allocations after init" {
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var runtime = try Runtime.init(allocator.allocator(), .{
        .max_connections = 1,
        .max_operations = 1,
    });
    defer runtime.deinit() catch unreachable;
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;

    const connection = try runtime.tryAcquireConnection();
    const operation = try runtime.tryAcquireOperation();
    try std.testing.expectError(error.CapacityExceeded, runtime.tryAcquireConnection());
    try std.testing.expectError(error.CapacityExceeded, runtime.tryAcquireOperation());
    try connection.release(&runtime);
    try operation.release(&runtime);
    const reused_connection = try runtime.tryAcquireConnection();
    const reused_operation = try runtime.tryAcquireOperation();
    runtime.beginShutdown();
    try reused_connection.release(&runtime);
    try reused_operation.release(&runtime);
    try runtime.deinit();
    try std.testing.expect(!allocator.has_induced_failure);
}

test "generation exhaustion retires a slot instead of accepting an ancient lease" {
    var runtime = try Runtime.init(std.testing.allocator, .{
        .max_connections = 1,
        .max_operations = 1,
    });
    defer runtime.deinit() catch unreachable;
    // Inject the otherwise unreachable lifetime boundary without billions of operations.
    runtime.connections.slots[0].generation = std.math.maxInt(u64);
    runtime.operations.slots[0].generation = std.math.maxInt(u64);
    const connection = try runtime.tryAcquireConnection();
    const operation = try runtime.tryAcquireOperation();
    try connection.release(&runtime);
    try operation.release(&runtime);

    try std.testing.expectEqual(@as(usize, 0), runtime.capacity().connections_available);
    try std.testing.expectEqual(@as(usize, 0), runtime.capacity().operations_available);
    try std.testing.expectError(error.CapacityExceeded, runtime.tryAcquireConnection());
    try std.testing.expectError(error.CapacityExceeded, runtime.tryAcquireOperation());
    try std.testing.expectError(error.InvalidLease, connection.release(&runtime));
    try std.testing.expectError(error.InvalidLease, operation.release(&runtime));
    runtime.beginShutdown();
    try std.testing.expectEqual(Runtime.State.stopped, runtime.state());
}
