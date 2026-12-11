//! Bounded Linux io_uring ownership, submission, completion retention, and wakeup.
//!
//! One owner serializes every method except wake(). Join all wake callers before
//! deinit(); never copy a live Ring. Buffers, address records, descriptors, and
//! cancellation identities remain caller-owned and valid until the target CQE is
//! popped. A cancellation CQE alone does not retire the target request. Drain all
//! user requests before deinit(); closing a ring is not a buffer-lifetime barrier.
//!
//! Capacity counts queued requests, in-flight requests, AND unpopped user CQEs.
//! Each accepted request produces exactly one CQE. Multishot, linked requests,
//! buffer selection, CQE suppression, fixed files, and zero-copy are excluded.
//! An additional SQ/CQ slot is reserved for a one-shot eventfd poll. initLogical
//! decouples logical capacity from physical depth and preallocates CQ retention
//! for submission backpressure. Nothing allocates user-space memory after init;
//! the kernel can allocate for requests and NODROP completion overflow.
//!
//! Conservative setup uses only CQSIZE (no SQPOLL, IOPOLL, taskrun, or issuer flags).
//! NODROP and an opcode probe are mandatory; SINGLE_MMAP and EXT_ARG are optional.
//! FAST_POLL and SUBMIT_STABLE are unnecessary for this lifetime contract. A finite
//! blocking wait without EXT_ARG returns TimeoutUnsupported. Interrupted calls
//! return to the owner rather than restarting a relative deadline.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("uring_abi.zig");

pub const is_supported = builtin.os.tag == .linux and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);
pub const Sqe = abi.Sqe;
pub const Cqe = abi.Cqe;
pub const wake_token = std.math.maxInt(u64);
pub const max_capacity: u32 = 32767;

pub const Error = error{
    Unsupported,
    BackendUnavailable,
    TimeoutUnsupported,
    InvalidCapacity,
    InvalidArgument,
    ReservedToken,
    QueueFull,
    WouldBlock,
    Interrupted,
    ResourceLimit,
    SystemResources,
    InvalidDescriptor,
    Closed,
    Unexpected,
    CompletionLost,
};

pub const Ring = if (is_supported) NativeRing else Unsupported;

/// The public surface is available on other OSes without importing Linux syscalls.
pub const Unsupported = struct {
    pub fn init(_: u32) Error!Unsupported {
        return error.Unsupported;
    }

    pub fn initLogical(_: std.mem.Allocator, _: u32) (Error || std.mem.Allocator.Error)!Unsupported {
        return error.Unsupported;
    }

    pub fn deinit(_: *Unsupported) void {}

    pub fn enqueue(_: *Unsupported, _: Sqe) Error!void {
        return error.Unsupported;
    }

    pub fn flush(_: *Unsupported) Error!void {
        return error.Unsupported;
    }

    pub fn wait(_: *Unsupported, _: ?u64) Error!bool {
        return error.Unsupported;
    }

    pub fn pop(_: *Unsupported) Error!?Cqe {
        return error.Unsupported;
    }

    pub fn wake(_: *const Unsupported) Error!void {
        return error.Unsupported;
    }

    pub fn capacity(_: *const Unsupported) u32 {
        return 0;
    }

    pub fn outstanding(_: *const Unsupported) u32 {
        return 0;
    }

    pub fn supportsTimeout(_: *const Unsupported) bool {
        return false;
    }
};

const RingSizing = struct {
    entries: u32,
    retained_count: usize,
};

// Logical capacity reserves one retained CQE for the wake poll. Physical SQ/CQ
// depth is capped at Linux's 32768 SQ entries, including that reserved slot.
fn ringSizing(entry_capacity: u32) Error!RingSizing {
    if (entry_capacity == 0 or entry_capacity == std.math.maxInt(u32))
        return error.InvalidCapacity;
    var entries: u32 = 1;
    // @min can infer a narrow integer from the constant bound. Widen before
    // adding the wake slot so 32767 + 1 is evaluated as u32, never as u15.
    const required_entries = @as(u32, @min(entry_capacity, max_capacity)) + 1;
    while (entries < required_entries) {
        entries *= 2;
    }
    return .{
        .entries = entries,
        .retained_count = @as(usize, entry_capacity) + 1,
    };
}

const NativeRing = if (is_supported) struct {
    const Self = @This();
    const s = @import("linux_abi.zig");

    fd: i32 = -1,
    wake_fd: i32 = -1,
    sq_map: []u8 = &.{},
    cq_map: []u8 = &.{},
    sqes_map: []u8 = &.{},
    sq_head: *u32 = undefined,
    sq_tail: *u32 = undefined,
    cq_head: *u32 = undefined,
    cq_tail: *u32 = undefined,
    sq_array: [*]u32 = undefined,
    sqes: [*]Sqe = undefined,
    cqes: [*]Cqe = undefined,
    sq_mask: u32 = 0,
    cq_mask: u32 = 0,
    sq_capacity: u32 = 0,
    cq_capacity: u32 = 0,
    local_tail: u32 = 0,
    user_capacity: u32 = 0,
    user_outstanding: u32 = 0,
    extended_wait: bool = false,
    sq_flags: *u32 = undefined,
    cq_overflow: *u32 = undefined,
    retained_allocator: ?std.mem.Allocator = null,
    retained: []Cqe = &.{},
    retained_head: usize = 0,
    retained_count: usize = 0,

    /// Capacity is 1..32767 user requests including retained completions. All
    /// partial fd/mapping acquisition is unwound on failure. No allocator needed.
    pub fn init(entry_capacity: u32) Error!Self {
        if (entry_capacity == 0 or entry_capacity > max_capacity) {
            return error.InvalidCapacity;
        }
        return initCapacity(entry_capacity);
    }

    /// Separates logical in-flight capacity from physical SQ/CQ depth. NODROP
    /// retains kernel overflow; bounded preallocated storage drains CQ pressure
    /// while submitting more requests, without retiring caller-owned requests.
    pub fn initLogical(
        allocator: std.mem.Allocator,
        entry_capacity: u32,
    ) (Error || std.mem.Allocator.Error)!Self {
        const sizing = try ringSizing(entry_capacity);
        const retained = try allocator.alloc(Cqe, sizing.retained_count);
        errdefer allocator.free(retained);
        var self = try initCapacity(entry_capacity);
        self.retained_allocator = allocator;
        self.retained = retained;
        return self;
    }

    fn initCapacity(entry_capacity: u32) Error!Self {
        const entries = (try ringSizing(entry_capacity)).entries;
        var parameters: abi.Parameters = .{
            .cq_entries = entries,
            .flags = abi.setup_cqsize,
        };
        const descriptor = s.uringSetup(entries, &parameters);
        if (s.errno(descriptor) != 0) {
            return setupError(s.errno(descriptor));
        }
        var self: Self = .{
            .fd = @intCast(descriptor),
            .user_capacity = entry_capacity,
        };
        errdefer self.deinit();

        if (parameters.features & abi.feature_nodrop == 0) {
            return error.BackendUnavailable;
        }
        // Never silently accept a clamped, malformed, or unexpectedly large ring.
        if (parameters.sq_entries != entries or !powerOfTwo(parameters.cq_entries) or
            parameters.cq_entries < entries or parameters.cq_entries > 65536)
        {
            return error.BackendUnavailable;
        }
        try self.probe();
        self.extended_wait = parameters.features & abi.feature_ext_arg != 0;
        self.sq_capacity = parameters.sq_entries;
        self.cq_capacity = parameters.cq_entries;

        const sq_bytes = @as(usize, parameters.sq.array) + @as(usize, entries) * 4;
        const cq_bytes = @as(usize, parameters.cq.completions) +
            @as(usize, parameters.cq_entries) * @sizeOf(Cqe);
        const single_map = parameters.features & abi.feature_single_mmap != 0;
        self.sq_map = try self.map(
            if (single_map) @max(sq_bytes, cq_bytes) else sq_bytes,
            abi.offset_sq_ring,
        );
        if (!single_map) {
            self.cq_map = try self.map(cq_bytes, abi.offset_cq_ring);
        }
        const cq = if (single_map) self.sq_map else self.cq_map;
        self.sqes_map = try self.map(@as(usize, entries) * @sizeOf(Sqe), abi.offset_sqes);

        self.sq_head = try pointer(u32, self.sq_map, parameters.sq.head, 1);
        self.sq_tail = try pointer(u32, self.sq_map, parameters.sq.tail, 1);
        self.sq_flags = try pointer(u32, self.sq_map, parameters.sq.flags, 1);
        self.cq_overflow = try pointer(u32, cq, parameters.cq.overflow, 1);
        self.cq_head = try pointer(u32, cq, parameters.cq.head, 1);
        self.cq_tail = try pointer(u32, cq, parameters.cq.tail, 1);
        self.sq_array = @ptrCast(try pointer(u32, self.sq_map, parameters.sq.array, entries));
        self.sqes = @ptrCast(try pointer(Sqe, self.sqes_map, 0, entries));
        self.cqes = @ptrCast(try pointer(Cqe, cq, parameters.cq.completions, self.cq_capacity));
        self.sq_mask = (try pointer(u32, self.sq_map, parameters.sq.mask, 1)).*;
        self.cq_mask = (try pointer(u32, cq, parameters.cq.mask, 1)).*;
        if (self.sq_mask != entries - 1 or self.cq_mask != self.cq_capacity - 1 or
            (try pointer(u32, self.sq_map, parameters.sq.entries, 1)).* != entries or
            (try pointer(u32, cq, parameters.cq.entries, 1)).* != self.cq_capacity)
        {
            return error.BackendUnavailable;
        }
        self.local_tail = @atomicLoad(u32, self.sq_tail, .acquire);
        if (self.local_tail != @atomicLoad(u32, self.sq_head, .acquire) or
            @atomicLoad(u32, self.cq_head, .monotonic) !=
                @atomicLoad(u32, self.cq_tail, .acquire))
        {
            return error.Unexpected;
        }

        const wake_descriptor = s.eventfd();
        if (s.errno(wake_descriptor) != 0) {
            return syscallError(s.errno(wake_descriptor));
        }
        self.wake_fd = @intCast(wake_descriptor);
        try self.armWake();
        try self.flush();
        return self;
    }

    /// Idempotent; requires all user requests drained and every wake caller joined.
    pub fn deinit(self: *Self) void {
        if (self.fd >= 0) {
            // Linux close must not be retried after EINTR (the fd can be reused).
            _ = s.close(self.fd);
        }
        if (self.wake_fd >= 0) {
            _ = s.close(self.wake_fd);
        }
        for ([_][]u8{ self.sqes_map, self.cq_map, self.sq_map }) |bytes| {
            if (bytes.len != 0) {
                _ = s.munmap(bytes);
            }
        }
        if (self.retained_allocator) |allocator| allocator.free(self.retained);
        self.* = .{};
    }

    /// Copies a single-shot NOP/ACCEPT/CONNECT/RECV/SEND/ASYNC_CANCEL. No SQE flags,
    /// personalities, fixed buffers, priority, or auxiliary fields are accepted.
    /// Tokens must identify live requests uniquely; wake_token is reserved.
    /// ASYNC_CANCEL matches address as user_data, with operation_flags=0; it
    /// consumes its own capacity/CQE and cannot target the internal wake source.
    pub fn enqueue(self: *Self, entry: Sqe) Error!void {
        try self.checkOpen();
        if (entry.user_data == wake_token or
            (entry.opcode == abi.op_async_cancel and entry.address == wake_token))
        {
            return error.ReservedToken;
        }
        try validateEntry(entry);
        if (self.user_outstanding == self.user_capacity) {
            return error.QueueFull;
        }
        // Flush before accepting this entry. A flush failure cannot leave the
        // new request accepted, so caller submission rollback remains safe.
        if (self.local_tail -% @atomicLoad(u32, self.sq_head, .acquire) >=
            self.sq_capacity - 1) try self.flush();
        try self.queue(entry);
        self.user_outstanding += 1;
    }

    /// Release-publishes prepared SQEs. On partial acceptance the next enter uses
    /// the acquired kernel SQ head, never replaying an already accepted prefix.
    /// Errors retain published SQEs; retry flush without enqueueing replacements.
    pub fn flush(self: *Self) Error!void {
        try self.checkOpen();
        @atomicStore(u32, self.sq_tail, self.local_tail, .release);
        while (true) {
            const pending = self.local_tail -% @atomicLoad(u32, self.sq_head, .acquire);
            if (pending == 0) {
                return;
            }
            if (pending > self.sq_capacity) {
                return error.Unexpected;
            }
            const result = s.uringEnter(self.fd, pending, 0, 0, null);
            if (s.errno(result) != 0) {
                const err = syscallError(s.errno(result));
                // CQ overflow can block submission. Retain actual CQEs before
                // retrying; their logical capacity is returned only by pop().
                if (err == error.WouldBlock and try self.retainCompletions()) continue;
                return err;
            }
            if (result == 0) {
                if (try self.retainCompletions()) continue;
                return error.WouldBlock;
            }
            if (result > pending) {
                return error.Unexpected;
            }
        }
    }

    /// Publishes submissions and waits for a CQE without consuming it.
    /// null blocks indefinitely, zero polls, positive values are relative ns.
    /// Partial submissions use the kernel SQ head and the original deadline.
    /// EINTR returns Interrupted; errors never roll back published submissions.
    pub fn wait(self: *Self, timeout_ns: ?u64) Error!bool {
        try self.checkOpen();
        const finite = timeout_ns != null and timeout_ns.? != 0;
        // With no deferred-taskrun setup flags, an empty poll needs no enter.
        // Existing CQEs must not prevent publishing newly queued requests.
        if ((timeout_ns != null and timeout_ns.? == 0) or try self.hasCompletion()) {
            try self.flush();
            return self.hasCompletion();
        }
        if (finite and !self.extended_wait) {
            try self.flush();
            if (try self.hasCompletion()) return true;
            return error.TimeoutUnsupported;
        }
        const deadline = if (finite) (try waitClockNs()) + timeout_ns.? else 0;
        @atomicStore(u32, self.sq_tail, self.local_tail, .release);
        while (true) {
            const pending = self.local_tail -% @atomicLoad(u32, self.sq_head, .acquire);
            if (pending > self.sq_capacity) return error.Unexpected;
            var timeout: abi.Timespec = .{ .seconds = 0, .nanoseconds = 0 };
            var arguments: abi.WaitArguments = .{};
            if (finite) {
                const now = try waitClockNs();
                if (now >= deadline) {
                    try self.flush();
                    return self.hasCompletion();
                }
                const remaining = deadline - now;
                timeout = .{
                    .seconds = @intCast(remaining / std.time.ns_per_s),
                    .nanoseconds = @intCast(remaining % std.time.ns_per_s),
                };
                arguments.timeout = @intFromPtr(&timeout);
            }
            // The common path publishes and blocks in one syscall. Neither a
            // short submission nor CQ overflow may replay the accepted prefix.
            const result = s.uringEnter(
                self.fd,
                pending,
                1,
                abi.enter_getevents | (if (finite) abi.enter_ext_arg else @as(u32, 0)),
                if (finite) &arguments else null,
            );
            const code = s.errno(result);
            if (code == 62) { // ETIME can still leave published SQEs to submit.
                try self.flush();
                return self.hasCompletion();
            }
            if (code != 0) {
                const err = syscallError(code);
                if (err == error.WouldBlock and try self.retainCompletions()) {
                    try self.flush();
                    return self.hasCompletion();
                }
                return err;
            }
            if (result > pending) return error.Unexpected;
            if (try self.hasCompletion()) {
                try self.flush();
                return true;
            }
            const remaining = self.local_tail -% @atomicLoad(u32, self.sq_head, .acquire);
            // enter can report the accepted submission count while its wait was
            // interrupted. No CQE means keep waiting with the original deadline,
            // including when the kernel has consumed every published SQE.
            if (remaining != 0 and result == 0) return error.WouldBlock;
        }
    }

    fn waitClockNs() Error!u128 {
        return s.monotonicNs() catch |err| switch (err) {
            error.Interrupted => error.Interrupted,
            error.ClockUnavailable => error.Unexpected,
        };
    }

    /// Copies exactly one CQE and release-publishes its CQ slot only on success.
    /// Repeated wait/flush calls do not discard events. Negative result is the raw
    /// request errno, not a ring API error. A wake CQE uses wake_token; pop drains
    /// its coalesced eventfd count and prepares the next one-shot poll for flush.
    pub fn pop(self: *Self) Error!?Cqe {
        try self.checkOpen();
        if (!try self.hasCompletion()) {
            return null;
        }
        const retained = self.retained_count != 0;
        const head = @atomicLoad(u32, self.cq_head, .monotonic);
        const completion = if (retained)
            self.retained[self.retained_head]
        else
            self.cqes[head & self.cq_mask];
        if (completion.flags & abi.cqe_more != 0) {
            return error.Unexpected;
        }
        if (completion.user_data == wake_token) {
            if (completion.result < 0) {
                return syscallError(-completion.result);
            }
            try self.consumeWake();
            try self.armWake();
        } else {
            if (self.user_outstanding == 0) {
                return error.Unexpected;
            }
            self.user_outstanding -= 1;
        }
        if (retained) {
            self.retained_head = (self.retained_head + 1) % self.retained.len;
            self.retained_count -= 1;
        } else {
            @atomicStore(u32, self.cq_head, head +% 1, .release);
        }
        return completion;
    }

    /// Thread-safe while alive; enqueue synchronized commands before calling.
    /// Coalesces writes; saturation already means readable and counts as success.
    /// This syscall does not itself synchronize a caller's application queue.
    pub fn wake(self: *const Self) Error!void {
        try self.checkOpen();
        const increment: u64 = 1;
        while (true) {
            const result = s.write(self.wake_fd, std.mem.asBytes(&increment));
            switch (s.errno(result)) {
                0 => {
                    if (result != @sizeOf(u64)) {
                        return error.Unexpected;
                    }
                    return;
                },
                4 => continue,
                11 => return,
                else => |code| return syscallError(code),
            }
        }
    }

    pub fn capacity(self: *const Self) u32 {
        return self.user_capacity;
    }

    pub fn outstanding(self: *const Self) u32 {
        return self.user_outstanding;
    }

    pub fn supportsTimeout(self: *const Self) bool {
        return self.extended_wait;
    }

    fn checkOpen(self: *const Self) Error!void {
        if (self.fd < 0) {
            return error.Closed;
        }
    }

    fn hasCompletion(self: *Self) Error!bool {
        try self.checkOverflow();
        if (self.retained_count != 0) return true;
        if (try self.completionCount() != 0) return true;
        // GETEVENTS moves NODROP overflow into newly freed CQ slots.
        if (@atomicLoad(u32, self.sq_flags, .acquire) & (1 << 1) != 0) {
            const result = s.uringEnter(self.fd, 0, 0, abi.enter_getevents, null);
            if (s.errno(result) != 0) return syscallError(s.errno(result));
            try self.checkOverflow();
        }
        return try self.completionCount() != 0;
    }

    fn completionCount(self: *Self) Error!u32 {
        const head = @atomicLoad(u32, self.cq_head, .monotonic);
        const count = @atomicLoad(u32, self.cq_tail, .acquire) -% head;
        if (count > self.cq_capacity) return error.Unexpected;
        return count;
    }

    fn checkOverflow(self: *Self) Error!void {
        // NODROP normally queues overflow internally. Allocation failure can
        // still lose a CQE; expose a fatal error rather than release its buffers.
        if (@atomicLoad(u32, self.cq_overflow, .acquire) != 0)
            return error.CompletionLost;
    }

    fn retainCompletions(self: *Self) Error!bool {
        try self.checkOverflow();
        if (self.retained.len == 0) return false;
        var count = try self.completionCount();
        if (count == 0 and @atomicLoad(u32, self.sq_flags, .acquire) & (1 << 1) != 0) {
            const result = s.uringEnter(self.fd, 0, 0, abi.enter_getevents, null);
            if (s.errno(result) != 0) return syscallError(s.errno(result));
            try self.checkOverflow();
            count = try self.completionCount();
        }
        if (count == 0) return false;
        if (count > self.retained.len - self.retained_count) return error.Unexpected;
        const head = @atomicLoad(u32, self.cq_head, .monotonic);
        for (0..count) |offset| {
            const index = (self.retained_head + self.retained_count) % self.retained.len;
            self.retained[index] = self.cqes[(head +% @as(u32, @intCast(offset))) & self.cq_mask];
            self.retained_count += 1;
        }
        @atomicStore(u32, self.cq_head, head +% count, .release);
        return true;
    }

    fn queue(self: *Self, entry: Sqe) Error!void {
        const used = self.local_tail -% @atomicLoad(u32, self.sq_head, .acquire);
        if (used >= self.sq_capacity) {
            return error.QueueFull;
        }
        const index = self.local_tail & self.sq_mask;
        self.sqes[index] = entry;
        self.sq_array[index] = index;
        self.local_tail +%= 1;
    }

    fn armWake(self: *Self) Error!void {
        try self.queue(.{
            .opcode = abi.op_poll_add,
            .fd = self.wake_fd,
            .operation_flags = 1, // POLLIN, single-shot (length=0).
            .user_data = wake_token,
        });
    }

    fn consumeWake(self: *Self) Error!void {
        var count: u64 = undefined;
        while (true) {
            const result = s.read(self.wake_fd, std.mem.asBytes(&count));
            switch (s.errno(result)) {
                0 => {
                    if (result != @sizeOf(u64)) {
                        return error.Unexpected;
                    }
                    return;
                },
                4 => continue,
                11 => return,
                else => |code| return syscallError(code),
            }
        }
    }

    fn probe(self: *Self) Error!void {
        var data: abi.Probe = .{};
        const result = s.uringRegister(self.fd, abi.register_probe, &data, data.operations.len);
        if (s.errno(result) != 0) {
            return setupError(s.errno(result));
        }
        if (data.length > data.operations.len) {
            return error.BackendUnavailable;
        }
        for ([_]u8{
            abi.op_nop,
            abi.op_poll_add,
            abi.op_accept,
            abi.op_async_cancel,
            abi.op_connect,
            abi.op_recv,
            abi.op_send,
        }) |opcode| {
            var supported = false;
            for (data.operations[0..data.length]) |operation| {
                if (operation.opcode == opcode and operation.flags & abi.probe_op_supported != 0) {
                    supported = true;
                    break;
                }
            }
            if (!supported) {
                return error.BackendUnavailable;
            }
        }
    }

    fn map(self: *Self, length: usize, offset: usize) Error![]u8 {
        // mmap/munmap round byte lengths themselves; do not assume 4 KiB pages.
        const result = s.mmap(null, length, 3, 1, self.fd, offset); // READ|WRITE, SHARED.
        if (s.errno(result) != 0) {
            return syscallError(s.errno(result));
        }
        const bytes: [*]u8 = @ptrFromInt(@as(usize, @bitCast(result)));
        return bytes[0..length];
    }

    fn pointer(comptime T: type, bytes: []u8, offset: u32, count: u32) Error!*T {
        const start: usize = offset;
        const length = @as(usize, count) * @sizeOf(T);
        if (start > bytes.len or length > bytes.len - start or
            (@intFromPtr(bytes.ptr) + start) % @alignOf(T) != 0)
        {
            return error.BackendUnavailable;
        }
        return @ptrCast(@alignCast(bytes.ptr + start));
    }
} else Unsupported;

fn powerOfTwo(value: u32) bool {
    return value != 0 and value & (value - 1) == 0;
}

fn validateEntry(entry: Sqe) Error!void {
    if (entry.flags != 0 or entry.priority != 0 or entry.buffer_index != 0 or
        entry.personality != 0 or entry.splice_fd != 0 or entry.address3 != 0 or
        entry.reserved != 0)
    {
        return error.InvalidArgument;
    }
    switch (entry.opcode) {
        abi.op_nop => {
            if (entry.operation_flags != 0 or entry.length != 0) {
                return error.InvalidArgument;
            }
        },
        abi.op_accept, abi.op_recv, abi.op_send => {},
        abi.op_connect => {
            if (entry.operation_flags != 0 or entry.length != 0 or
                entry.address == 0 or (entry.offset != 16 and entry.offset != 28))
            {
                return error.InvalidArgument;
            }
        },
        abi.op_async_cancel => {
            if (entry.operation_flags != 0 or entry.length != 0) {
                return error.InvalidArgument;
            }
        },
        else => return error.InvalidArgument,
    }
}

fn setupError(code: i32) Error {
    return switch (code) {
        // EPERM/EACCES include seccomp and io_uring_disabled policy denial.
        // EINVAL here means the conservative setup/probe contract is unsupported.
        1, 13, 22, 38, 95 => error.BackendUnavailable,
        else => syscallError(code),
    };
}

fn syscallError(code: i32) Error {
    return switch (code) {
        1, 13, 38, 95 => error.BackendUnavailable,
        4 => error.Interrupted,
        9 => error.InvalidDescriptor,
        11, 16 => error.WouldBlock,
        12, 28 => error.SystemResources,
        23, 24 => error.ResourceLimit,
        22 => error.InvalidArgument,
        else => error.Unexpected,
    };
}

fn testRing(capacity: u32) !Ring {
    return Ring.init(capacity) catch |err| switch (err) {
        // A disabled/filtered kernel is a missing capability, not a passing test.
        error.BackendUnavailable => error.SkipZigTest,
        else => return err,
    };
}

test "ring sizing caps physical depth and reserves wake completion capacity" {
    const Case = struct { logical: u32, physical: u32 };
    const cases = [_]Case{
        .{ .logical = 1, .physical = 2 },
        .{ .logical = 16_383, .physical = 16_384 },
        .{ .logical = 16_384, .physical = 32_768 },
        .{ .logical = 20_000, .physical = 32_768 },
        .{ .logical = 32_766, .physical = 32_768 },
        .{ .logical = 32_767, .physical = 32_768 },
        .{ .logical = 32_768, .physical = 32_768 },
        .{ .logical = 65_000, .physical = 32_768 },
        .{ .logical = 65_535, .physical = 32_768 },
        .{ .logical = 1_000_000, .physical = 32_768 },
        .{ .logical = std.math.maxInt(u32) - 1, .physical = 32_768 },
    };
    for (cases) |case| {
        const sizing = try ringSizing(case.logical);
        try std.testing.expectEqual(case.physical, sizing.entries);
        try std.testing.expectEqual(@as(usize, case.logical) + 1, sizing.retained_count);
    }
}

test "ring sizing rejects capacities without room for wake completion reservation" {
    try std.testing.expectError(error.InvalidCapacity, ringSizing(0));
    try std.testing.expectError(error.InvalidCapacity, ringSizing(std.math.maxInt(u32)));
}

test "unsupported targets expose the complete ring surface" {
    if (comptime is_supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectError(error.Unsupported, Ring.init(1));
    try std.testing.expectError(error.Unsupported, Ring.initLogical(std.testing.allocator, 65_000));
    var ring: Ring = .{};
    defer ring.deinit();

    try std.testing.expectError(error.Unsupported, ring.enqueue(.{}));
    try std.testing.expectError(error.Unsupported, ring.flush());
    try std.testing.expectError(error.Unsupported, ring.wait(0));
    try std.testing.expectError(error.Unsupported, ring.pop());
    try std.testing.expectError(error.Unsupported, ring.wake());
    try std.testing.expectEqual(@as(u32, 0), ring.capacity());
    try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
    try std.testing.expect(!ring.supportsTimeout());
}

test "Linux rejects invalid capacities before acquiring resources" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectError(error.InvalidCapacity, Ring.init(0));
    try std.testing.expectError(error.InvalidCapacity, Ring.init(max_capacity + 1));
}

test "Linux kernel NOP CQE survives repeated waits until popped" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var ring = try testRing(1);
    defer ring.deinit();
    try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 123 });
    try ring.flush();

    try std.testing.expect(try ring.wait(1_000_000_000));
    try std.testing.expect(try ring.wait(0));
    try std.testing.expectEqual(@as(u32, 1), ring.outstanding());
    const completion = (try ring.pop()).?;
    try std.testing.expectEqual(@as(u64, 123), completion.user_data);
    try std.testing.expectEqual(@as(i32, 0), completion.result);
    try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
    try std.testing.expectEqual(@as(?Cqe, null), try ring.pop());
}

test "Linux capacity includes retained completions and becomes reusable after pop" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var ring = try testRing(1);
    defer ring.deinit();
    const request: Sqe = .{ .opcode = abi.op_nop, .user_data = 1 };
    try ring.enqueue(request);
    try std.testing.expectError(error.QueueFull, ring.enqueue(request));
    try std.testing.expect(try ring.wait(1_000_000_000));
    try std.testing.expectError(error.QueueFull, ring.enqueue(request));
    _ = (try ring.pop()).?;

    try ring.enqueue(request);
    try std.testing.expect(try ring.wait(1_000_000_000));
    try std.testing.expectEqual(@as(i32, 0), (try ring.pop()).?.result);
    try std.testing.expectEqual(@as(u32, 1), ring.capacity());
}

test "Linux zero-timeout polls submit pending SQEs without consuming CQEs" {
    if (comptime !is_supported) return error.SkipZigTest;
    var ring = try testRing(2);
    defer ring.deinit();
    try std.testing.expect(!try ring.wait(0));
    try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 101 });
    _ = try ring.wait(0);
    try std.testing.expectEqual(ring.local_tail, @atomicLoad(u32, ring.sq_head, .acquire));
    try std.testing.expect(try ring.wait(null));
    try std.testing.expectEqual(@as(u32, 1), ring.outstanding());

    // An existing CQE must not hide the second submission or retire capacity.
    try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 102 });
    try std.testing.expect(try ring.wait(null));
    try std.testing.expectEqual(ring.local_tail, @atomicLoad(u32, ring.sq_head, .acquire));
    try std.testing.expectEqual(@as(u32, 2), ring.outstanding());
    try std.testing.expectEqual(@as(u64, 101), (try ring.pop()).?.user_data);
    try std.testing.expect(try ring.wait(null));
    try std.testing.expectEqual(@as(u64, 102), (try ring.pop()).?.user_data);
    try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
    try std.testing.expect(!try ring.wait(0));
}

test "Linux eventfd wake coalesces and re-arms without using user capacity" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var ring = try testRing(1);
    defer ring.deinit();
    try ring.wake();
    try ring.wake();
    try std.testing.expect(try ring.wait(1_000_000_000));
    try std.testing.expectEqual(wake_token, (try ring.pop()).?.user_data);
    try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
    try std.testing.expect(!try ring.wait(0));

    try ring.wake();
    try std.testing.expect(try ring.wait(1_000_000_000));
    try std.testing.expectEqual(wake_token, (try ring.pop()).?.user_data);
    try std.testing.expect(!try ring.wait(0));
}

test "Linux finite waits time out or explicitly report the missing EXT_ARG feature" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var ring = try testRing(1);
    defer ring.deinit();
    if (ring.supportsTimeout()) {
        try std.testing.expect(!try ring.wait(1_000_000));
    } else {
        try std.testing.expectError(error.TimeoutUnsupported, ring.wait(1_000_000));
    }
    try std.testing.expect(!try ring.wait(0));
}

test "Linux rejects multishot and reserved identities and reports closed state" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var ring = try testRing(1);
    defer ring.deinit();
    try std.testing.expectError(error.ReservedToken, ring.enqueue(.{ .user_data = wake_token }));
    try std.testing.expectError(error.ReservedToken, ring.enqueue(.{
        .opcode = abi.op_async_cancel,
        .address = wake_token,
    }));
    try std.testing.expectError(error.InvalidArgument, ring.enqueue(.{
        .opcode = abi.op_recv,
        .priority = 2,
    }));
    try std.testing.expectError(error.InvalidArgument, ring.enqueue(.{ .flags = 64 }));

    ring.deinit();
    try std.testing.expectError(error.Closed, ring.enqueue(.{}));
    try std.testing.expectError(error.Closed, ring.flush());
    try std.testing.expectError(error.Closed, ring.wait(0));
    try std.testing.expectError(error.Closed, ring.pop());
    try std.testing.expectError(error.Closed, ring.wake());
}

test "capability errors remain distinct from descriptor and memory resource limits" {
    try std.testing.expectEqual(error.BackendUnavailable, setupError(1));
    try std.testing.expectEqual(error.BackendUnavailable, setupError(13));
    try std.testing.expectEqual(error.BackendUnavailable, setupError(38));
    try std.testing.expectEqual(error.ResourceLimit, setupError(24));
    try std.testing.expectEqual(error.SystemResources, setupError(12));
}

test "Linux logical capacity exceeds SQ and CQ depth without losing retained completions" {
    if (comptime !is_supported) return error.SkipZigTest;
    const capacity = 65_000;
    var ring = try Ring.initLogical(std.testing.allocator, capacity);
    defer ring.deinit();
    try std.testing.expectEqual(@as(u32, capacity), ring.capacity());
    try std.testing.expect(ring.sq_capacity < capacity);
    try std.testing.expect(ring.cq_capacity < capacity);

    for (0..capacity) |index| {
        try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = index });
    }
    try std.testing.expectError(error.QueueFull, ring.enqueue(.{ .opcode = abi.op_nop }));
    try ring.flush();
    try std.testing.expectEqual(@as(u32, capacity), ring.outstanding());
    try std.testing.expect(try ring.wait(1_000_000_000));
    try std.testing.expect(try ring.retainCompletions());
    try std.testing.expectEqual(@as(u32, capacity), ring.outstanding());
    try std.testing.expect(ring.retained_count != 0);

    const seen = try std.testing.allocator.alloc(bool, capacity);
    defer std.testing.allocator.free(seen);
    @memset(seen, false);
    for (0..capacity) |_| {
        try std.testing.expect(try ring.wait(1_000_000_000));
        const completion = (try ring.pop()).?;
        try std.testing.expect(completion.user_data < capacity);
        try std.testing.expect(!seen[completion.user_data]);
        seen[completion.user_data] = true;
        try std.testing.expectEqual(@as(i32, 0), completion.result);
    }
    try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
    try std.testing.expectEqual(@as(?Cqe, null), try ring.pop());
    try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = capacity });
    try std.testing.expect(try ring.wait(1_000_000_000));
    try std.testing.expectEqual(@as(u64, capacity), (try ring.pop()).?.user_data);
}

test "Linux logical capacity validates bounds and unwinds allocation failure" {
    if (comptime !is_supported) return error.SkipZigTest;
    try std.testing.expectError(error.InvalidCapacity, Ring.initLogical(std.testing.allocator, 0));
    try std.testing.expectError(
        error.InvalidCapacity,
        Ring.initLogical(std.testing.allocator, std.math.maxInt(u32)),
    );
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, Ring.initLogical(failing.allocator(), 65_000));
}
