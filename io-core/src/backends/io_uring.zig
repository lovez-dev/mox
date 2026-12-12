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
//! Default setup uses only CQSIZE and permits serialized owner migration. Explicit
//! same_thread mode prefers SINGLE_ISSUER | DEFER_TASKRUN with COOP_TASKRUN and
//! TASKRUN_FLAG, requiring the same OS thread from init through deinit, including
//! every submit, poll, and wait. Only wake() is exempt. EINVAL retries cooperative
//! task work, then CQSIZE alone; no readiness fallback is used. Nonblocking drives
//! explicitly enter GETEVENTS when TASKRUN_FLAG signals deferred work. SQPOLL and
//! IOPOLL are never enabled. NODROP and an opcode probe are mandatory; SINGLE_MMAP
//! and EXT_ARG are optional.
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

const cooperative_setup_flags = abi.setup_cqsize | abi.setup_coop_taskrun | abi.setup_taskrun_flag;
const deferred_setup_flags = cooperative_setup_flags | abi.setup_single_issuer | abi.setup_defer_taskrun;

/// The default permits serialized owner migration between OS threads. Opting in
/// requires initialization, submission, polling, waiting, and destruction on one
/// OS thread for the entire ring lifetime; only wake() may run on other threads.
/// Older kernels retry cooperative task work, then conservative io_uring on EINVAL.
pub const Options = struct {
    same_thread: bool = false,
    /// Suppress storage iowait accounting for blocking CQ waits on Linux 6.15+.
    /// Ignored unless setup advertises NO_IOWAIT; scheduling and deadlines remain.
    avoid_iowait: bool = false,
};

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

    pub fn initLogicalWithOptions(
        _: std.mem.Allocator,
        _: u32,
        _: Options,
    ) (Error || std.mem.Allocator.Error)!Unsupported {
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

const NativeRing = if (is_supported) RingWithSyscalls(@import("linux_abi.zig")) else Unsupported;

// The syscall boundary is a compile-time parameter so tests can exercise the
// actual owner methods with deterministic kernel CQ/backpressure behavior.
fn RingWithSyscalls(comptime s: type) type {
    return struct {
        const Self = @This();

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
        /// Setup flags accepted by the kernel, including a conservative retry.
        accepted_setup_flags: u32 = 0,
        /// Feature bits returned by the successful setup, including unknown bits.
        setup_features: u32 = 0,
        avoid_iowait: bool = false,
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
            return initCapacity(entry_capacity, .{});
        }

        /// Separates logical in-flight capacity from physical SQ/CQ depth. NODROP
        /// retains kernel overflow; bounded preallocated storage drains CQ pressure
        /// while submitting more requests, without retiring caller-owned requests.
        pub fn initLogical(
            allocator: std.mem.Allocator,
            entry_capacity: u32,
        ) (Error || std.mem.Allocator.Error)!Self {
            return initLogicalWithOptions(allocator, entry_capacity, .{});
        }

        /// Explicit opt-in to the OS-thread lifetime contract described by Options.
        pub fn initLogicalWithOptions(
            allocator: std.mem.Allocator,
            entry_capacity: u32,
            options: Options,
        ) (Error || std.mem.Allocator.Error)!Self {
            const sizing = try ringSizing(entry_capacity);
            const retained = try allocator.alloc(Cqe, sizing.retained_count);
            errdefer allocator.free(retained);
            var self = try initCapacity(entry_capacity, options);
            self.retained_allocator = allocator;
            self.retained = retained;
            return self;
        }

        fn initCapacity(entry_capacity: u32, options: Options) Error!Self {
            const entries = (try ringSizing(entry_capacity)).entries;
            var parameters: abi.Parameters = undefined;
            const descriptor = try setupRing(entries, options, &parameters, s.uringSetup);
            var self: Self = .{
                .fd = @intCast(descriptor),
                .user_capacity = entry_capacity,
                .accepted_setup_flags = parameters.flags,
                .setup_features = parameters.features,
                .avoid_iowait = options.avoid_iowait,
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

        /// Copies a single-shot NOP/ACCEPT/CONNECT/RECV/SEND/ASYNC_CANCEL. RECV accepts
        /// only recvsend_poll_first in priority (Linux 5.19+); all other priority,
        /// SQE flags, personalities, fixed buffers, and auxiliary fields are rejected.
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
                    try self.progressCompletions();
                    return;
                }
                if (pending > self.sq_capacity) {
                    return error.Unexpected;
                }
                const flags: u32 = if (try self.needsCompletionProgress()) abi.enter_getevents else 0;
                const result = s.uringEnter(self.fd, pending, 0, flags, null);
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
            // Publish pending SQEs with task work or recoverable CQ overflow in
            // one nonblocking enter before probing CQEs. Otherwise keep submission
            // and the blocking wait combined below, without an extra flush syscall.
            const pending_at_entry = self.local_tail -%
                @atomicLoad(u32, self.sq_head, .acquire);
            if (pending_at_entry != 0 and try self.needsCompletionProgress()) {
                try self.checkOverflow();
                try self.flush();
            }
            // Zero polls also progress cooperative task work. Existing or retained
            // CQEs must not prevent publishing newly queued requests.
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
                // NO_IOWAIT is negotiated only for this potentially blocking wait.
                // Submission and nonblocking task work retain their original flags.
                const result = s.uringEnter(
                    self.fd,
                    pending,
                    1,
                    abi.enter_getevents | (if (finite) abi.enter_ext_arg else @as(u32, 0)) |
                        (if (self.avoid_iowait and self.setup_features & abi.feature_no_iowait != 0)
                            abi.enter_no_iowait
                        else
                            @as(u32, 0)),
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
            try self.progressCompletions();
            if (self.retained_count != 0) return true;
            return try self.completionCount() != 0;
        }

        fn needsCompletionProgress(self: *Self) Error!bool {
            const flags = @atomicLoad(u32, self.sq_flags, .acquire);
            // Cooperative task work must run promptly, even with retained CQEs or
            // a full CQ. Overflow alone cannot make progress without a free CQ slot.
            if (flags & abi.sq_taskrun != 0) return true;
            return flags & abi.sq_cq_overflow != 0 and
                try self.completionCount() < self.cq_capacity;
        }

        fn progressCompletions(self: *Self) Error!void {
            try self.checkOverflow();
            // Retained results do not free kernel CQ slots. Consume or retain visible
            // CQEs before trying to flush a full NODROP overflow queue again.
            if (!try self.needsCompletionProgress()) return;
            const result = s.uringEnter(self.fd, 0, 0, abi.enter_getevents, null);
            if (s.errno(result) != 0) {
                const err = syscallError(s.errno(result));
                // Task work can fill the CQ during enter; preserve its visible CQEs.
                if (err != error.WouldBlock or try self.completionCount() == 0) return err;
            }
            try self.checkOverflow();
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
            if (count == 0) {
                try self.progressCompletions();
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
    };
}

// A deterministic kernel boundary drives the actual wait/flush/pop methods.
// It owns overflow delivery; no test-side copy of the progress decision is used.
const CompletionTestKernel = struct {
    var head: u32 = 0;
    var tail: u32 = 2;
    var flags: u32 = 0;
    var overflow: u32 = 0;
    var sq_head: u32 = 0;
    var sq_tail: u32 = 0;
    var cqes: [2]Cqe = undefined;
    var getevents_calls: usize = 0;
    var blocked_calls: usize = 0;
    var overflow_delivered: bool = false;

    const errno = @import("linux_abi.zig").errno;

    fn reset(taskrun: bool) void {
        head = 0;
        tail = 2;
        flags = abi.sq_cq_overflow | (if (taskrun) abi.sq_taskrun else @as(u32, 0));
        overflow = 0;
        sq_head = 0;
        sq_tail = 0;
        cqes = .{
            .{ .user_data = 14, .result = 0, .flags = 0 },
            .{ .user_data = 15, .result = 0, .flags = 0 },
        };
        getevents_calls = 0;
        blocked_calls = 0;
        overflow_delivered = false;
    }

    fn uringEnter(_: i32, submit: u32, minimum: u32, enter_flags: u32, _: ?*const anyopaque) isize {
        if (minimum != 0 or enter_flags & abi.enter_no_iowait != 0) return -999;
        if (enter_flags & abi.enter_getevents != 0) {
            getevents_calls += 1;
            flags &= ~abi.sq_taskrun;
            if (flags & abi.sq_cq_overflow != 0) {
                if (tail -% head == cqes.len) {
                    blocked_calls += 1;
                    return -16;
                }
                cqes[tail & 1] = .{ .user_data = 16, .result = 0, .flags = 0 };
                tail +%= 1;
                flags &= ~abi.sq_cq_overflow;
                overflow_delivered = true;
            }
        }
        sq_head +%= submit;
        return @intCast(submit);
    }

    fn monotonicNs() error{ Interrupted, ClockUnavailable }!u128 {
        return 0;
    }

    fn read(_: i32, _: []u8) isize {
        return -11;
    }
};

test "retained results with a full overflowing CQ do not repeatedly enter without progress" {
    const Kernel = CompletionTestKernel;
    const TestRing = RingWithSyscalls(Kernel);
    for ([_]bool{ false, true }) |taskrun| {
        Kernel.reset(taskrun);
        var retained: [4]Cqe = undefined;
        for (&retained, 10..) |*completion, token| {
            completion.* = .{ .user_data = token, .result = 0, .flags = 0 };
        }
        var sqes: [2]Sqe = undefined;
        var sq_array: [2]u32 = undefined;
        var ring: TestRing = .{
            .fd = 1,
            .sq_head = &Kernel.sq_head,
            .sq_tail = &Kernel.sq_tail,
            .sq_flags = &Kernel.flags,
            .cq_overflow = &Kernel.overflow,
            .cq_head = &Kernel.head,
            .cq_tail = &Kernel.tail,
            .cqes = &Kernel.cqes,
            .cq_capacity = 2,
            .cq_mask = 1,
            .sqes = &sqes,
            .sq_array = &sq_array,
            .sq_capacity = 2,
            .sq_mask = 1,
            .retained = &retained,
            .retained_count = retained.len,
            .user_capacity = 7,
            .user_outstanding = 7,
            .setup_features = abi.feature_no_iowait,
            .avoid_iowait = true,
        };
        const taskrun_calls: usize = if (taskrun) 1 else 0;
        for (10..14) |token| {
            try std.testing.expect(try ring.wait(0));
            try ring.flush();
            try std.testing.expectEqual(@as(u64, token), (try ring.pop()).?.user_data);
            try std.testing.expectEqual(@as(u32, 0), Kernel.head);
            try std.testing.expectEqual(taskrun_calls, Kernel.getevents_calls);
            try std.testing.expect(!Kernel.overflow_delivered);
        }
        try std.testing.expectEqual(@as(u64, 14), (try ring.pop()).?.user_data);
        try std.testing.expectEqual(@as(u32, 1), Kernel.head);
        try std.testing.expect(try ring.wait(0));
        try std.testing.expect(Kernel.overflow_delivered);
        try std.testing.expectEqual(taskrun_calls + 1, Kernel.getevents_calls);
        try std.testing.expectEqual(taskrun_calls, Kernel.blocked_calls);
        try std.testing.expectEqual(@as(u64, 15), (try ring.pop()).?.user_data);
        try std.testing.expectEqual(@as(u64, 16), (try ring.pop()).?.user_data);
        try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
        try std.testing.expect(!try ring.wait(0));
        try std.testing.expectEqual(@as(?Cqe, null), try ring.pop());
        try std.testing.expectEqual(taskrun_calls + 1, Kernel.getevents_calls);
    }
}

test "wait retains a full overflowing CQ while submitting pending SQEs with task work" {
    const Kernel = CompletionTestKernel;
    const TestRing = RingWithSyscalls(Kernel);
    Kernel.reset(true);
    var retained: [4]Cqe = undefined;
    var sqes: [2]Sqe = undefined;
    var sq_array: [2]u32 = undefined;
    var ring: TestRing = .{
        .fd = 1,
        .sq_head = &Kernel.sq_head,
        .sq_tail = &Kernel.sq_tail,
        .sq_flags = &Kernel.flags,
        .cq_overflow = &Kernel.overflow,
        .cq_head = &Kernel.head,
        .cq_tail = &Kernel.tail,
        .cqes = &Kernel.cqes,
        .cq_capacity = 2,
        .cq_mask = 1,
        .sqes = &sqes,
        .sq_array = &sq_array,
        .sq_capacity = 2,
        .sq_mask = 1,
        .retained = &retained,
        .user_capacity = 4,
        .user_outstanding = 3,
        .setup_features = abi.feature_no_iowait,
        .avoid_iowait = true,
    };
    try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 30 });

    try std.testing.expect(try ring.wait(0));

    try std.testing.expectEqual(@as(usize, 2), Kernel.getevents_calls);
    try std.testing.expectEqual(@as(usize, 1), Kernel.blocked_calls);
    try std.testing.expect(Kernel.overflow_delivered);
    try std.testing.expectEqual(@as(u32, 1), Kernel.sq_head);
    try std.testing.expectEqual(@as(usize, 2), ring.retained_count);
    for ([_]u64{ 14, 15, 16 }) |token| {
        try std.testing.expectEqual(token, (try ring.pop()).?.user_data);
    }
    try std.testing.expectEqual(@as(u32, 1), ring.outstanding());
    try std.testing.expectEqual(@as(?Cqe, null), try ring.pop());
    try std.testing.expectEqual(@as(usize, 2), Kernel.getevents_calls);
}

// Models submission acceptance and task-work progression independently so wait
// tests catch an unnecessary progress-only enter before publishing pending SQEs.
const WaitSubmissionTestKernel = struct {
    const EnterCall = struct {
        submit: u32,
        minimum: u32,
        flags: u32,
        arguments: ?abi.WaitArguments,
        timeout: ?abi.Timespec,
    };
    const Acceptance = enum {
        all,
        short_first,
        busy_first,
        interrupted_first,
        timed_out_first,
        invalid_first,
    };

    var sq_head: u32 = 0;
    var sq_tail: u32 = 0;
    var cq_head: u32 = 0;
    var cq_tail: u32 = 0;
    var flags: u32 = 0;
    var overflow: u32 = 0;
    var sqes: [4]Sqe = undefined;
    var sq_array: [4]u32 = undefined;
    var cqes: [4]Cqe = undefined;
    var retained: [4]Cqe = undefined;
    var calls: [8]EnterCall = undefined;
    var call_count: usize = 0;
    var clock_reads: usize = 0;
    var acceptance: Acceptance = .all;

    const errno = @import("linux_abi.zig").errno;

    fn reset(taskrun: bool, existing_cqe: bool, mode: Acceptance) void {
        sq_head = 0;
        sq_tail = 0;
        cq_head = 0;
        cq_tail = if (existing_cqe) 1 else 0;
        flags = if (taskrun) abi.sq_taskrun else 0;
        overflow = 0;
        cqes[0] = .{ .user_data = 10, .result = 17, .flags = 0 };
        retained[0] = .{ .user_data = 9, .result = 19, .flags = 0 };
        call_count = 0;
        clock_reads = 0;
        acceptance = mode;
    }

    fn makeRing() RingWithSyscalls(@This()) {
        return .{
            .fd = 1,
            .sq_head = &sq_head,
            .sq_tail = &sq_tail,
            .sq_flags = &flags,
            .cq_overflow = &overflow,
            .cq_head = &cq_head,
            .cq_tail = &cq_tail,
            .cqes = &cqes,
            .cq_capacity = 4,
            .cq_mask = 3,
            .sqes = &sqes,
            .sq_array = &sq_array,
            .sq_capacity = 4,
            .sq_mask = 3,
            .retained = &retained,
            .user_capacity = 8,
            .user_outstanding = cq_tail -% cq_head,
            .extended_wait = true,
            .setup_features = abi.feature_no_iowait,
            .avoid_iowait = true,
        };
    }

    fn uringEnter(
        _: i32,
        submit: u32,
        minimum: u32,
        enter_flags: u32,
        arguments: ?*const anyopaque,
    ) isize {
        if (call_count == calls.len or submit != sq_tail -% sq_head) return -999;
        const wait_arguments: ?*const abi.WaitArguments = if (arguments) |value|
            @ptrCast(@alignCast(value))
        else
            null;
        calls[call_count] = .{
            .submit = submit,
            .minimum = minimum,
            .flags = enter_flags,
            .arguments = if (wait_arguments) |value| value.* else null,
            .timeout = if (wait_arguments) |value|
                @as(*const abi.Timespec, @ptrFromInt(value.timeout)).*
            else
                null,
        };
        call_count += 1;
        if (enter_flags & abi.enter_getevents != 0) flags &= ~abi.sq_taskrun;
        if (acceptance == .busy_first and call_count == 1) return -16;
        if (acceptance == .interrupted_first and call_count == 1) return -4;
        if (acceptance == .timed_out_first and call_count == 1) return -62;
        if (acceptance == .invalid_first and call_count == 1) return -22;

        const accepted = if (acceptance == .short_first and call_count == 1)
            @min(submit, 1)
        else
            submit;
        sq_head +%= accepted;
        // Only a blocking enter creates a new result. Nonblocking submission
        // must preserve the CQE that was already visible at wait entry.
        if (minimum != 0 and cq_head == cq_tail) {
            cqes[cq_tail & 3] = .{ .user_data = 30, .result = 0, .flags = 0 };
            cq_tail +%= 1;
        }
        return @intCast(accepted);
    }

    fn monotonicNs() error{ Interrupted, ClockUnavailable }!u128 {
        clock_reads += 1;
        return clock_reads;
    }

    fn read(_: i32, _: []u8) isize {
        return -11;
    }
};

test "wait shares pending submission and task work while preserving visible and retained CQEs" {
    const Kernel = WaitSubmissionTestKernel;
    for ([_]?u64{ 0, 1000, null }) |timeout_ns| {
        for ([_]bool{ false, true }) |with_retained| {
            Kernel.reset(true, true, .all);
            var ring = Kernel.makeRing();
            if (with_retained) {
                ring.retained_count = 1;
                ring.user_outstanding += 1;
            }
            try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 30 });

            try std.testing.expect(try ring.wait(timeout_ns));

            try std.testing.expectEqual(@as(usize, 1), Kernel.call_count);
            try std.testing.expectEqual(@as(u32, 1), Kernel.calls[0].submit);
            try std.testing.expectEqual(@as(u32, 0), Kernel.calls[0].minimum);
            try std.testing.expectEqual(abi.enter_getevents, Kernel.calls[0].flags);
            try std.testing.expectEqual(@as(u32, 1), Kernel.sq_head);
            try std.testing.expectEqual(@as(usize, 0), Kernel.clock_reads);
            if (with_retained) {
                const completion = (try ring.pop()).?;
                try std.testing.expectEqual(@as(u64, 9), completion.user_data);
                try std.testing.expectEqual(@as(i32, 19), completion.result);
            }
            const completion = (try ring.pop()).?;
            try std.testing.expectEqual(@as(u64, 10), completion.user_data);
            try std.testing.expectEqual(@as(i32, 17), completion.result);
            try std.testing.expectEqual(@as(u32, 1), ring.outstanding());
            try std.testing.expectEqual(@as(?Cqe, null), try ring.pop());
            try std.testing.expectEqual(@as(usize, 1), Kernel.call_count);
        }
    }
}

test "wait shared task work submission retries only the unaccepted suffix after short or busy enter" {
    const Kernel = WaitSubmissionTestKernel;
    for ([_]?u64{ 0, 1000, null }) |timeout_ns| {
        for ([_]Kernel.Acceptance{ .short_first, .busy_first }) |mode| {
            Kernel.reset(true, true, mode);
            var ring = Kernel.makeRing();
            try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 30 });
            try ring.enqueue(.{
                .opcode = abi.op_async_cancel,
                .address = 30,
                .user_data = 31,
            });

            try std.testing.expect(try ring.wait(timeout_ns));

            try std.testing.expectEqual(@as(usize, 2), Kernel.call_count);
            try std.testing.expectEqual(@as(u32, 2), Kernel.calls[0].submit);
            try std.testing.expectEqual(abi.enter_getevents, Kernel.calls[0].flags);
            try std.testing.expectEqual(
                @as(u32, if (mode == .short_first) 1 else 2),
                Kernel.calls[1].submit,
            );
            try std.testing.expectEqual(@as(u32, 0), Kernel.calls[1].flags);
            for (Kernel.calls[0..Kernel.call_count]) |call| {
                try std.testing.expectEqual(@as(u32, 0), call.minimum);
            }
            try std.testing.expectEqual(@as(u32, 2), Kernel.sq_head);
            const completion = (try ring.pop()).?;
            try std.testing.expectEqual(@as(u64, 10), completion.user_data);
            try std.testing.expectEqual(@as(i32, 17), completion.result);
            try std.testing.expectEqual(@as(u32, 2), ring.outstanding());
            try std.testing.expectEqual(@as(?Cqe, null), try ring.pop());
            try std.testing.expectEqual(@as(usize, 2), Kernel.call_count);
        }
    }
}

test "interrupted merged task work preserves published SQEs for the next drive" {
    const Kernel = WaitSubmissionTestKernel;
    Kernel.reset(true, false, .interrupted_first);
    var ring = Kernel.makeRing();
    try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 30 });

    try std.testing.expectError(error.Interrupted, ring.wait(1000));
    try std.testing.expectEqual(@as(usize, 1), Kernel.call_count);
    try std.testing.expectEqual(abi.enter_getevents, Kernel.calls[0].flags);
    try std.testing.expectEqual(@as(u32, 1), Kernel.sq_tail);
    try std.testing.expectEqual(@as(u32, 0), Kernel.sq_head);
    try std.testing.expectEqual(@as(u32, 1), ring.outstanding());

    try std.testing.expect(try ring.wait(1000));
    try std.testing.expectEqual(@as(usize, 2), Kernel.call_count);
    try std.testing.expectEqual(@as(u32, 1), Kernel.calls[1].submit);
    try std.testing.expectEqual(@as(u32, 1), Kernel.sq_head);
    try std.testing.expectEqual(@as(u64, 30), (try ring.pop()).?.user_data);
    try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
}

test "wait preserves published SQEs when shared task work submission remains busy" {
    const Kernel = WaitSubmissionTestKernel;
    Kernel.reset(true, false, .busy_first);
    var ring = Kernel.makeRing();
    try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 30 });

    try std.testing.expectError(error.WouldBlock, ring.wait(0));

    try std.testing.expectEqual(@as(usize, 1), Kernel.call_count);
    try std.testing.expectEqual(@as(u32, 1), Kernel.calls[0].submit);
    try std.testing.expectEqual(abi.enter_getevents, Kernel.calls[0].flags);
    try std.testing.expectEqual(@as(u32, 1), Kernel.sq_tail);
    try std.testing.expectEqual(@as(u32, 0), Kernel.sq_head);
    try std.testing.expectEqual(@as(u32, 1), ring.outstanding());

    try std.testing.expect(!try ring.wait(0));

    try std.testing.expectEqual(@as(usize, 2), Kernel.call_count);
    try std.testing.expectEqual(@as(u32, 1), Kernel.calls[1].submit);
    try std.testing.expectEqual(@as(u32, 0), Kernel.calls[1].minimum);
    try std.testing.expectEqual(@as(u32, 0), Kernel.calls[1].flags);
    try std.testing.expectEqual(@as(u32, 1), Kernel.sq_head);
    try std.testing.expectEqual(@as(u32, 1), ring.outstanding());
}

test "wait continues to block for completion after shared task work submits pending SQEs" {
    const Kernel = WaitSubmissionTestKernel;
    for ([_]?u64{ 0, 1000, null }) |timeout_ns| {
        Kernel.reset(true, false, .all);
        var ring = Kernel.makeRing();
        try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 30 });

        const ready = try ring.wait(timeout_ns);
        try std.testing.expectEqual(timeout_ns != null and timeout_ns.? == 0, !ready);
        try std.testing.expectEqual(@as(u32, 1), Kernel.sq_head);
        try std.testing.expectEqual(@as(u32, 1), ring.outstanding());

        if (timeout_ns != null and timeout_ns.? == 0) {
            try std.testing.expectEqual(@as(usize, 1), Kernel.call_count);
        } else {
            try std.testing.expectEqual(@as(usize, 2), Kernel.call_count);
            try std.testing.expectEqual(@as(u32, 0), Kernel.calls[1].submit);
            try std.testing.expectEqual(@as(u32, 1), Kernel.calls[1].minimum);
            const expected_flags = abi.enter_getevents | abi.enter_no_iowait |
                (if (timeout_ns != null) abi.enter_ext_arg else @as(u32, 0));
            try std.testing.expectEqual(expected_flags, Kernel.calls[1].flags);
            try std.testing.expectEqual(@as(u64, 30), (try ring.pop()).?.user_data);
            try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
        }
    }
}

test "wait without task work combines pending submission and blocking wait in one enter" {
    const Kernel = WaitSubmissionTestKernel;
    for ([_]?u64{ 1000, null }) |timeout_ns| {
        Kernel.reset(false, false, .all);
        var ring = Kernel.makeRing();
        try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 30 });

        try std.testing.expect(try ring.wait(timeout_ns));

        try std.testing.expectEqual(@as(usize, 1), Kernel.call_count);
        try std.testing.expectEqual(@as(u32, 1), Kernel.calls[0].submit);
        try std.testing.expectEqual(@as(u32, 1), Kernel.calls[0].minimum);
        const expected_flags = abi.enter_getevents | abi.enter_no_iowait |
            (if (timeout_ns != null) abi.enter_ext_arg else @as(u32, 0));
        try std.testing.expectEqual(expected_flags, Kernel.calls[0].flags);
        try std.testing.expectEqual(@as(u64, 30), (try ring.pop()).?.user_data);
        try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
    }
}

test "NO_IOWAIT requires opt in and advertised support only for blocking waits" {
    const Kernel = WaitSubmissionTestKernel;
    try std.testing.expect(!@as(Options, .{}).avoid_iowait);
    try std.testing.expectEqual(@as(u32, 1 << 7), abi.enter_no_iowait);
    try std.testing.expectEqual(@as(u32, 1 << 17), abi.feature_no_iowait);
    for ([_]bool{ false, true }) |opt_in| {
        for ([_]bool{ false, true }) |supported| {
            for ([_]?u64{ 0, 1000, null }) |timeout_ns| {
                Kernel.reset(false, false, .all);
                var ring = Kernel.makeRing();
                ring.avoid_iowait = opt_in;
                ring.setup_features = abi.feature_ext_arg |
                    (if (supported) abi.feature_no_iowait else @as(u32, 0));
                try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 30 });

                const blocking = timeout_ns == null or timeout_ns.? != 0;
                try std.testing.expectEqual(blocking, try ring.wait(timeout_ns));
                try std.testing.expectEqual(@as(usize, 1), Kernel.call_count);
                const call = Kernel.calls[0];
                const finite = timeout_ns != null and timeout_ns.? != 0;
                const expected_flags: u32 = if (blocking)
                    abi.enter_getevents | (if (finite) abi.enter_ext_arg else @as(u32, 0)) |
                        (if (opt_in and supported) abi.enter_no_iowait else @as(u32, 0))
                else
                    0;
                try std.testing.expectEqual(expected_flags, call.flags);
                try std.testing.expectEqual(@as(u32, @intFromBool(blocking)), call.minimum);
                try std.testing.expectEqual(@as(u32, 1), call.submit);
                if (finite) {
                    try std.testing.expectEqual(@as(u64, 0), call.arguments.?.signal_mask);
                    try std.testing.expectEqual(@as(u32, 0), call.arguments.?.signal_mask_size);
                    try std.testing.expect(call.arguments.?.timeout != 0);
                    try std.testing.expectEqualDeep(
                        abi.Timespec{ .seconds = 0, .nanoseconds = 999 },
                        call.timeout.?,
                    );
                } else {
                    try std.testing.expectEqual(@as(?abi.WaitArguments, null), call.arguments);
                    try std.testing.expectEqual(@as(?abi.Timespec, null), call.timeout);
                }
                if (blocking) {
                    try std.testing.expectEqual(@as(u64, 30), (try ring.pop()).?.user_data);
                    try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
                } else {
                    try std.testing.expectEqual(@as(u32, 1), ring.outstanding());
                }
            }
        }
    }
}

test "NO_IOWAIT blocking errors retain published SQEs without replay or EINVAL retry" {
    const Kernel = WaitSubmissionTestKernel;
    for ([_]Kernel.Acceptance{ .interrupted_first, .busy_first, .invalid_first, .timed_out_first }) |mode| {
        Kernel.reset(false, false, mode);
        var ring = Kernel.makeRing();
        try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 30 });
        try ring.enqueue(.{ .opcode = abi.op_async_cancel, .address = 30, .user_data = 31 });

        switch (mode) {
            .interrupted_first => try std.testing.expectError(error.Interrupted, ring.wait(1000)),
            .busy_first => try std.testing.expectError(error.WouldBlock, ring.wait(1000)),
            .invalid_first => try std.testing.expectError(error.InvalidArgument, ring.wait(1000)),
            .timed_out_first => try std.testing.expect(!try ring.wait(1000)),
            else => unreachable,
        }
        try std.testing.expectEqual(
            abi.enter_getevents | abi.enter_ext_arg | abi.enter_no_iowait,
            Kernel.calls[0].flags,
        );
        try std.testing.expectEqual(@as(u32, 1), Kernel.calls[0].minimum);
        try std.testing.expectEqual(@as(u32, 2), Kernel.calls[0].submit);
        try std.testing.expectEqual(@as(u32, 2), Kernel.sq_tail);
        try std.testing.expectEqual(@as(u32, 2), ring.outstanding());
        if (mode == .timed_out_first) {
            // ETIME keeps the original nonblocking flush of the unaccepted SQEs.
            try std.testing.expectEqual(@as(usize, 2), Kernel.call_count);
            try std.testing.expectEqual(@as(u32, 2), Kernel.calls[1].submit);
            try std.testing.expectEqual(@as(u32, 0), Kernel.calls[1].minimum);
            try std.testing.expectEqual(@as(u32, 0), Kernel.calls[1].flags);
            try std.testing.expectEqual(@as(u32, 2), Kernel.sq_head);
        } else {
            try std.testing.expectEqual(@as(usize, 1), Kernel.call_count);
            try std.testing.expectEqual(@as(u32, 0), Kernel.sq_head);
        }
    }
}

test "NO_IOWAIT short blocking submission flushes only the unaccepted cancel suffix" {
    const Kernel = WaitSubmissionTestKernel;
    Kernel.reset(false, false, .short_first);
    var ring = Kernel.makeRing();
    try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 30 });
    try ring.enqueue(.{ .opcode = abi.op_async_cancel, .address = 30, .user_data = 31 });

    try std.testing.expect(try ring.wait(null));
    try std.testing.expectEqual(@as(usize, 2), Kernel.call_count);
    try std.testing.expectEqual(@as(u32, 2), Kernel.calls[0].submit);
    try std.testing.expectEqual(abi.enter_getevents | abi.enter_no_iowait, Kernel.calls[0].flags);
    try std.testing.expectEqual(@as(u32, 1), Kernel.calls[1].submit);
    try std.testing.expectEqual(@as(u32, 0), Kernel.calls[1].minimum);
    try std.testing.expectEqual(@as(u32, 0), Kernel.calls[1].flags);
    try std.testing.expectEqual(@as(u32, 2), Kernel.sq_head);
    try std.testing.expectEqual(@as(u32, 2), ring.outstanding());
    try std.testing.expectEqual(@as(u64, 30), (try ring.pop()).?.user_data);
    try std.testing.expectEqual(@as(u32, 1), ring.outstanding());
}

test "Linux same-thread owner blocked in enter is woken from another thread" {
    try testOwnerWake(false, false);
}

test "Linux deferred owner blocked in enter is woken from another thread" {
    try testOwnerWake(true, false);
}

test "Linux NO_IOWAIT waits time out and wake from another thread when advertised" {
    try testOwnerWake(false, true);
}

fn testOwnerWake(require_deferred: bool, require_no_iowait: bool) !void {
    if (comptime !is_supported) return error.SkipZigTest;
    var ring = try Ring.initLogicalWithOptions(std.testing.allocator, 1, .{
        .same_thread = !require_no_iowait,
        .avoid_iowait = require_no_iowait,
    });
    defer ring.deinit();
    try std.testing.expect(ring.accepted_setup_flags == abi.setup_cqsize or
        ring.accepted_setup_flags == cooperative_setup_flags or
        ring.accepted_setup_flags == deferred_setup_flags);
    if (require_deferred and ring.accepted_setup_flags != deferred_setup_flags) {
        return error.SkipZigTest;
    }
    if (!ring.supportsTimeout()) return error.SkipZigTest;
    if (require_no_iowait) {
        if (ring.setup_features & abi.feature_no_iowait == 0) return error.SkipZigTest;
        try std.testing.expect(ring.avoid_iowait);
        try std.testing.expect(!try ring.wait(1_000_000));
    }

    const Observer = struct {
        ring: *const Ring,
        owner_tid: std.os.linux.pid_t,
        observed_blocked_enter: bool = false,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.observeAndWake() catch |err| {
                self.failure = err;
                // Ensure a failed observation also releases the finite owner wait.
                self.ring.wake() catch {};
            };
        }

        fn observeAndWake(self: *@This()) !void {
            const linux = std.os.linux;
            const syscalls = @import("linux_abi.zig");
            var path_buffer: [96]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(
                &path_buffer,
                "/proc/self/task/{d}/syscall",
                .{self.owner_tid},
                0,
            );
            const deadline = (try syscalls.monotonicNs()) + 2 * std.time.ns_per_s;
            while (try syscalls.monotonicNs() < deadline) {
                // Observe the actual blocking syscall, not a sleep or a signal
                // sent immediately before wait (which could wake before blocking).
                const opened = linux.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true }, 0);
                if (syscalls.errno(@bitCast(opened)) != 0) return error.ProcSyscallUnavailable;
                const fd: i32 = @intCast(opened);
                var buffer: [512]u8 = undefined;
                const read_result = linux.read(fd, &buffer, buffer.len);
                _ = linux.close(fd);
                if (syscalls.errno(@bitCast(read_result)) != 0) return error.ProcSyscallUnavailable;
                var fields = std.mem.tokenizeScalar(u8, buffer[0..read_result], ' ');
                const number = std.fmt.parseInt(usize, fields.next() orelse "", 10) catch {
                    std.Thread.yield() catch {};
                    continue;
                };
                if (number == @backingInt(linux.SYS.io_uring_enter)) {
                    self.observed_blocked_enter = true;
                    try self.ring.wake();
                    return;
                }
                std.Thread.yield() catch {};
            }
            return error.OwnerDidNotBlock;
        }
    };
    var observer: Observer = .{ .ring = &ring, .owner_tid = std.os.linux.gettid() };
    const result = result: {
        const thread = try std.Thread.spawn(.{}, Observer.run, .{&observer});
        defer thread.join();
        break :result ring.wait(5 * std.time.ns_per_s);
    };
    if (observer.failure) |err| return err;
    try std.testing.expect(observer.observed_blocked_enter);
    try std.testing.expect(try result);
    try std.testing.expectEqual(wake_token, (try ring.pop()).?.user_data);
    try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
    try std.testing.expect(!try ring.wait(0));
}

// Keep retries independent of kernel-written output, including offsets/features.
// Only unsupported optional setup flags (EINVAL) permit a conservative retry.
fn setupRing(
    entries: u32,
    options: Options,
    parameters: *abi.Parameters,
    comptime setup: anytype,
) Error!isize {
    const tiers = [_]u32{ deferred_setup_flags, cooperative_setup_flags, abi.setup_cqsize };
    const first: usize = if (options.same_thread) 0 else tiers.len - 1;
    for (tiers[first..], first..) |flags, tier| {
        parameters.* = std.mem.zeroes(abi.Parameters);
        parameters.cq_entries = entries;
        parameters.flags = flags;
        const descriptor = setup(entries, parameters);
        if (descriptor >= 0) return descriptor;
        if (descriptor != -22 or tier == tiers.len - 1) {
            return setupError(@intCast(-descriptor));
        }
    }
    unreachable;
}

fn powerOfTwo(value: u32) bool {
    return value != 0 and value & (value - 1) == 0;
}

fn validateEntry(entry: Sqe) Error!void {
    // ioprio modifiers must not enable multishot, buffer selection, or send modes.
    const allowed_priority: u16 = if (entry.opcode == abi.op_recv) abi.recvsend_poll_first else 0;
    if (entry.flags != 0 or entry.priority & ~allowed_priority != 0 or entry.buffer_index != 0 or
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

test "SQE validation permits only POLL_FIRST on one-shot RECV" {
    try validateEntry(.{ .opcode = abi.op_recv });
    try validateEntry(.{ .opcode = abi.op_recv, .priority = abi.recvsend_poll_first });

    // Reject every other ioprio bit, including MULTISHOT and FIXED_BUF, alone
    // and combined with POLL_FIRST. One accepted SQE must still mean one CQE.
    for (1..16) |bit| {
        const unsupported = @as(u16, 1) << @as(u4, @intCast(bit));
        for ([_]u16{ unsupported, unsupported | abi.recvsend_poll_first }) |priority| {
            try std.testing.expectError(error.InvalidArgument, validateEntry(.{
                .opcode = abi.op_recv,
                .priority = priority,
            }));
        }
    }
    for ([_]u8{
        abi.op_nop,
        abi.op_accept,
        abi.op_connect,
        abi.op_send,
        abi.op_async_cancel,
    }) |opcode| {
        var entry: Sqe = .{ .opcode = opcode };
        if (opcode == abi.op_connect) {
            entry.address = 1;
            entry.offset = 16;
        }
        try validateEntry(entry);
        entry.priority = abi.recvsend_poll_first;
        try std.testing.expectError(error.InvalidArgument, validateEntry(entry));
    }
    try std.testing.expectError(error.InvalidArgument, validateEntry(.{
        .opcode = abi.op_recv,
        .priority = abi.recvsend_poll_first,
        .flags = 1 << 5, // IOSQE_BUFFER_SELECT remains unsupported.
    }));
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
    try std.testing.expectError(
        error.Unsupported,
        Ring.initLogicalWithOptions(std.testing.allocator, 1, .{ .same_thread = true }),
    );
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

test "setup negotiates deferred cooperative and conservative tiers with clean parameters" {
    const Fake = struct {
        var calls: usize = 0;
        var accepted_tier: usize = 0;

        fn setup(entries: u32, parameters: *abi.Parameters) isize {
            const tiers = [_]u32{
                // Check the project-owned UAPI bits independently of their declarations.
                (1 << 3) | (1 << 8) | (1 << 9) | (1 << 12) | (1 << 13),
                (1 << 3) | (1 << 8) | (1 << 9),
                1 << 3,
            };
            if (calls >= tiers.len or entries != 8) return -999;
            const expected: abi.Parameters = .{ .cq_entries = entries, .flags = tiers[calls] };
            std.testing.expectEqualDeep(expected, parameters.*) catch return -999;
            const tier = calls;
            calls += 1;
            if (tier == accepted_tier) return 11;
            // A failed setup may overwrite every output field, even cq_entries.
            @memset(std.mem.asBytes(parameters), 0xa5);
            return -22;
        }
    };
    const tiers = [_]u32{ deferred_setup_flags, cooperative_setup_flags, abi.setup_cqsize };
    for (tiers, 0..) |flags, tier| {
        Fake.calls = 0;
        Fake.accepted_tier = tier;
        var parameters: abi.Parameters = undefined;
        try std.testing.expectEqual(
            @as(isize, 11),
            try setupRing(8, .{ .same_thread = true }, &parameters, Fake.setup),
        );
        try std.testing.expectEqual(tier + 1, Fake.calls);
        try std.testing.expectEqual(flags, parameters.flags);
    }
}

test "setup propagates every tier failure except EINVAL without retry" {
    const Fake = struct {
        var calls: usize = 0;
        var failed_tier: usize = 0;
        var result: isize = 0;

        fn setup(_: u32, _: *abi.Parameters) isize {
            const tier = calls;
            calls += 1;
            return if (tier < failed_tier) -22 else result;
        }
    };
    var parameters: abi.Parameters = undefined;
    for (0..3) |tier| {
        for ([_]isize{ -1, -4, -13, -38, -12, -24, -16 }) |result| {
            Fake.calls = 0;
            Fake.failed_tier = tier;
            Fake.result = result;
            try std.testing.expectError(
                setupError(@intCast(-result)),
                setupRing(8, .{ .same_thread = true }, &parameters, Fake.setup),
            );
            try std.testing.expectEqual(tier + 1, Fake.calls);
        }
    }
    Fake.calls = 0;
    Fake.failed_tier = 0;
    Fake.result = -22;
    try std.testing.expectError(
        error.BackendUnavailable,
        setupRing(8, .{ .same_thread = true }, &parameters, Fake.setup),
    );
    try std.testing.expectEqual(@as(usize, 3), Fake.calls);
}

test "default setup uses only CQSIZE and never retries" {
    const Fake = struct {
        var calls: usize = 0;
        var result: isize = 0;

        fn setup(entries: u32, parameters: *abi.Parameters) isize {
            calls += 1;
            const expected: abi.Parameters = .{ .cq_entries = entries, .flags = 1 << 3 };
            std.testing.expectEqualDeep(expected, parameters.*) catch return -999;
            return result;
        }
    };
    for ([_]isize{ 7, -22, -1, -4, -13, -38, -12, -24, -16 }) |result| {
        Fake.calls = 0;
        Fake.result = result;
        var parameters: abi.Parameters = undefined;
        if (result >= 0) {
            try std.testing.expectEqual(result, try setupRing(8, .{}, &parameters, Fake.setup));
        } else {
            try std.testing.expectError(
                setupError(@intCast(-result)),
                setupRing(8, .{}, &parameters, Fake.setup),
            );
        }
        try std.testing.expectEqual(@as(usize, 1), Fake.calls);
    }
}

test "Linux deferred socket completions progress through flush pop and zero polling" {
    if (comptime !is_supported) return error.SkipZigTest;
    const linux = std.os.linux;
    const syscalls = @import("linux_abi.zig");
    var ring = try Ring.initLogicalWithOptions(std.testing.allocator, 2, .{ .same_thread = true });
    defer ring.deinit();
    try std.testing.expect(ring.accepted_setup_flags == abi.setup_cqsize or
        ring.accepted_setup_flags == cooperative_setup_flags or
        ring.accepted_setup_flags == deferred_setup_flags);
    if (ring.accepted_setup_flags != deferred_setup_flags) return error.SkipZigTest;

    var pair: [2]linux.fd_t = undefined;
    const result = linux.socketpair(
        linux.AF.UNIX,
        linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC,
        0,
        &pair,
    );
    try std.testing.expectEqual(@as(i32, 0), syscalls.errno(@bitCast(result)));
    defer _ = linux.close(pair[0]);
    defer _ = linux.close(pair[1]);
    var buffer: [1]u8 = undefined;
    const deadline = (try NativeRing.waitClockNs()) + 5 * std.time.ns_per_s;
    for ([_]bool{ false, true }) |flush_first| {
        try ring.enqueue(.{
            .opcode = abi.op_recv,
            .fd = pair[0],
            .address = @intFromPtr(&buffer),
            .length = buffer.len,
            .priority = abi.recvsend_poll_first,
            .user_data = 20,
        });
        try ring.flush();
        try std.testing.expectEqual(@as(?Cqe, null), try ring.pop());
        try std.testing.expectEqual(@as(u32, 1), ring.outstanding());

        // Deliver after RECV is published and observed pending. The writer does
        // not enter the ring. Check pop-only progress as well as explicit flush.
        try std.testing.expectEqual(@as(usize, 1), linux.write(pair[1], "d", 1));
        while (true) {
            if (flush_first) try ring.flush();
            if (try ring.pop()) |completion| {
                try std.testing.expectEqual(@as(u64, 20), completion.user_data);
                try std.testing.expectEqual(@as(i32, 1), completion.result);
                try std.testing.expectEqual(@as(u8, 'd'), buffer[0]);
                break;
            }
            if (try NativeRing.waitClockNs() >= deadline) return error.TestTimeout;
        }
        try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
    }

    try ring.enqueue(.{
        .opcode = abi.op_recv,
        .fd = pair[0],
        .address = @intFromPtr(&buffer),
        .length = buffer.len,
        .priority = abi.recvsend_poll_first,
        .user_data = 21,
    });
    try ring.flush();
    try std.testing.expectEqual(@as(?Cqe, null), try ring.pop());
    try ring.enqueue(.{ .opcode = abi.op_async_cancel, .address = 21, .user_data = 22 });
    var target_retired = false;
    var cancel_retired = false;
    while (!target_retired or !cancel_retired) {
        _ = try ring.wait(0);
        while (try ring.pop()) |completion| {
            if (completion.user_data == 21) {
                try std.testing.expect(!target_retired);
                try std.testing.expectEqual(@as(i32, -125), completion.result);
                target_retired = true;
            } else {
                try std.testing.expectEqual(@as(u64, 22), completion.user_data);
                try std.testing.expect(!cancel_retired);
                try std.testing.expectEqual(@as(i32, 0), completion.result);
                cancel_retired = true;
            }
        }
        if (try NativeRing.waitClockNs() >= deadline) return error.TestTimeout;
    }
    try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
    try std.testing.expect(!try ring.wait(0));
}

test "Linux same-thread zero polls progress wake taskwork and preserve old CQEs with new SQEs" {
    if (comptime !is_supported) return error.SkipZigTest;
    var ring = try Ring.initLogicalWithOptions(std.testing.allocator, 4, .{ .same_thread = true });
    defer ring.deinit();
    try std.testing.expect(ring.accepted_setup_flags == abi.setup_cqsize or
        ring.accepted_setup_flags == cooperative_setup_flags or
        ring.accepted_setup_flags == deferred_setup_flags);
    try std.testing.expect(!try ring.wait(0));
    try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 100 });
    const limit = (try NativeRing.waitClockNs()) + 5 * std.time.ns_per_s;
    while (!try ring.wait(0)) {
        if (try NativeRing.waitClockNs() >= limit) return error.TestTimeout;
    }
    try std.testing.expect(try ring.retainCompletions());
    try std.testing.expect(ring.retained_count != 0);
    try ring.enqueue(.{ .opcode = abi.op_nop, .user_data = 101 });
    try std.testing.expect(try ring.wait(0));
    try std.testing.expectEqual(ring.local_tail, @atomicLoad(u32, ring.sq_head, .acquire));
    try std.testing.expectEqual(@as(u64, 100), (try ring.pop()).?.user_data);
    while (!try ring.wait(0)) {
        if (try NativeRing.waitClockNs() >= limit) return error.TestTimeout;
    }
    try std.testing.expectEqual(@as(u64, 101), (try ring.pop()).?.user_data);

    for (0..2) |_| {
        try ring.wake();
        while (!try ring.wait(0)) {
            if (try NativeRing.waitClockNs() >= limit) return error.TestTimeout;
        }
        try std.testing.expectEqual(wake_token, (try ring.pop()).?.user_data);
        try ring.flush();
        try std.testing.expect(!try ring.wait(0));
    }
    try std.testing.expectEqual(@as(u32, 0), ring.outstanding());
    if (ring.supportsTimeout()) {
        try std.testing.expect(!try ring.wait(1_000_000));
    } else {
        try std.testing.expectError(error.TimeoutUnsupported, ring.wait(1_000_000));
    }
}

test "Linux logical capacity exceeds SQ and CQ depth without losing retained completions" {
    if (comptime !is_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |same_thread| {
        const capacity = 65_000;
        var ring = try Ring.initLogicalWithOptions(std.testing.allocator, capacity, .{
            .same_thread = same_thread,
        });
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
