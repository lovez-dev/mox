//! Bounded single-owner TCP completion loop backed exclusively by Linux io_uring.
//!
//! Every accepted operation retains its buffers and sockaddr storage until release.
//! Cancellation is best effort: only the target CQE retires kernel access, and both
//! target and cancel CQEs must retire before the public completion can be released.
//! Socket close invalidates the public handle immediately but defers descriptor and
//! slot reuse until all target requests retire. Except wake(), calls require one
//! serialized owner. Join wake callers before deinit; never copy an initialized loop.
//!
//! Reads use IORING_RECVSEND_POLL_FIRST and require Linux 5.19 or newer. Older
//! kernels may reject the RECV SQE with EINVAL; no alternate backend is selected.

const std = @import("std");
const instance_id = @import("instance_id.zig");
const operation = @import("operation.zig");
const tcp = @import("backends/linux_tcp.zig");
const uring = @import("backends/io_uring.zig");
const abi = @import("backends/uring_abi.zig");
const linux = @import("backends/linux_abi.zig");

pub const is_supported = uring.is_supported;
pub const Address = tcp.Address;
pub const ListenOptions = tcp.ListenOptions;
pub const Socket = struct { instance: u64, slot: u32, generation: u32 };
pub const Listener = Socket;
pub const Stream = Socket;
pub const ReadResult = union(enum) { bytes: usize, eof };
pub const Result = union(enum) {
    accepted: struct { stream: Stream, peer: Address },
    connected: Stream,
    read: ReadResult,
    write: usize,
    cancelled,
    failure: tcp.Error,
};
const OperationTable = operation.OperationTable(Result);
pub const OperationId = operation.Id;
pub const Completion = OperationTable.Completion;
pub const Options = struct {
    max_sockets: usize = 1024,
    /// Logical capacity; each operation reserves an additional cancellation.
    /// Physical SQ/CQ depth is capped independently and does not limit sockets.
    max_operations: usize = 4096,
    event_batch: usize = 128,
    /// Opt in to deferred single-issuer task work, with cooperative/conservative
    /// setup retries on unsupported flags. All calls except wake() must remain
    /// on the initializing OS thread through deinit; no owner migration.
    same_thread: bool = false,
    /// Network waits avoid storage iowait accounting when Linux 6.15+ advertises
    /// NO_IOWAIT. Independent of same_thread; older kernels keep their behavior.
    avoid_iowait: bool = true,
};
pub const Error = tcp.Error || uring.Error || error{
    CapacityExceeded,
    EmptyBuffer,
    InvalidHandle,
    InvalidOptions,
    OpenSockets,
    OperationPending,
    OutstandingOperations,
    SizeOverflow,
};
pub const InitError = Error || std.mem.Allocator.Error || instance_id.Error ||
    OperationTable.InitError;
pub const Loop = if (is_supported) UringLoop else UnsupportedLoop;

pub const UnsupportedLoop = struct {
    pub fn init(_: std.mem.Allocator, _: Options) InitError!UnsupportedLoop {
        return error.Unsupported;
    }

    pub fn deinit(_: *UnsupportedLoop) Error!void {
        return error.Unsupported;
    }

    pub fn listen(_: *UnsupportedLoop, _: Address, _: ListenOptions) Error!Listener {
        return error.Unsupported;
    }

    pub fn localAddress(_: *UnsupportedLoop, _: Socket) Error!Address {
        return error.Unsupported;
    }

    pub fn submitAccept(_: *UnsupportedLoop, _: Listener, _: usize) Error!OperationId {
        return error.Unsupported;
    }

    pub fn submitConnect(_: *UnsupportedLoop, _: Address, _: usize) Error!OperationId {
        return error.Unsupported;
    }

    pub fn submitRead(_: *UnsupportedLoop, _: Stream, _: []u8, _: usize) Error!OperationId {
        return error.Unsupported;
    }

    pub fn submitWrite(_: *UnsupportedLoop, _: Stream, _: []const u8, _: usize) Error!OperationId {
        return error.Unsupported;
    }

    pub fn cancel(_: *UnsupportedLoop, _: OperationId) Error!void {
        return error.Unsupported;
    }

    pub fn close(_: *UnsupportedLoop, _: Socket) Error!void {
        return error.Unsupported;
    }

    pub fn wake(_: *UnsupportedLoop) Error!void {
        return error.Unsupported;
    }

    pub fn runOnce(_: *UnsupportedLoop, _: ?u64) Error!usize {
        return error.Unsupported;
    }

    pub fn takeCompleted(_: *UnsupportedLoop) Error!?Completion {
        return error.Unsupported;
    }

    pub fn release(_: *UnsupportedLoop, _: OperationId) Error!void {
        return error.Unsupported;
    }
};

const SocketState = enum { free, reserved, listener, connecting, stream, closing, retired };
const SocketSlot = struct {
    state: SocketState = .free,
    generation: u32 = 1,
    next_free: ?u32 = null,
    fd: i32 = -1,
    accept: ?OperationId = null,
    connect: ?OperationId = null,
    read: ?OperationId = null,
    write: ?OperationId = null,
};
const Kind = enum { accept, connect, read, write };

const UringLoop = if (is_supported) LoopWithRing(uring.Ring) else struct {};

// Keep the CQE boundary injectable without changing the public native API.
fn LoopWithRing(comptime RingType: type) type {
    return struct {
        const Self = @This();
        const Meta = struct {
            id: ?OperationId = null,
            kind: Kind = .read,
            socket: u32 = 0,
            reserved_stream: ?u32 = null,
            target_done: bool = false,
            cancel_pending: bool = false,
            cancel_requested: bool = false,
            cancel_retry_due: bool = false,
            cancel_failures: u8 = 0,
            completed: bool = false,
            result: Result = undefined,
            address: linux.SockStorage = .{},
            address_len: linux.SockLen = @sizeOf(linux.SockStorage),

            // Reset only after both target and cancel CQEs retire, or before enqueue.
            // Address bytes are scratch: accept overwrites its returned length, and
            // connect fully encodes its address. result is unread until retireTarget.
            fn reset(self: *Meta) void {
                self.id = null;
                self.kind = .read;
                self.socket = 0;
                self.reserved_stream = null;
                self.target_done = false;
                self.cancel_pending = false;
                self.cancel_requested = false;
                self.cancel_retry_due = false;
                self.cancel_failures = 0;
                self.completed = false;
                self.address_len = @sizeOf(linux.SockStorage);
            }
        };

        allocator: std.mem.Allocator,
        identity: u64,
        options: Options,
        ring: RingType,
        cancellation_retries: usize = 0,
        sockets: []SocketSlot,
        operations: OperationTable,
        metadata: []Meta,
        free_socket: ?u32 = 0,
        active_sockets: usize = 0,

        /// Allocates all bounded storage up front. Missing io_uring or EXT_ARG support
        /// is a visible initialization failure; there is no readiness fallback.
        pub fn init(allocator: std.mem.Allocator, options: Options) InitError!Self {
            if (options.max_sockets == 0 or options.max_sockets > std.math.maxInt(u32) - 1 or
                options.max_operations == 0 or
                options.max_operations > (std.math.maxInt(u32) - 1) / 2 or
                options.event_batch == 0 or options.event_batch > std.math.maxInt(i32))
            {
                return error.InvalidOptions;
            }
            const identity = try instance_id.next();
            const sockets = try allocator.alloc(SocketSlot, options.max_sockets);
            errdefer allocator.free(sockets);
            for (sockets, 0..) |*slot, index| {
                slot.* = .{ .next_free = if (index + 1 < sockets.len) @intCast(index + 1) else null };
            }
            const metadata = try allocator.alloc(Meta, options.max_operations);
            errdefer allocator.free(metadata);
            @memset(metadata, .{});
            var operations = try OperationTable.init(allocator, options.max_operations);
            errdefer operations.deinit() catch unreachable;
            // Reserve logical target + cancel capacity even beyond physical ring
            // depth. SQ staging flushes as needed; retained CQEs never free logical
            // capacity until popped, so cancelling every live operation remains safe.
            var ring = try RingType.initLogicalWithOptions(
                allocator,
                @intCast(options.max_operations * 2),
                .{
                    .same_thread = options.same_thread,
                    .avoid_iowait = options.avoid_iowait,
                },
            );
            errdefer ring.deinit();
            if (!ring.supportsTimeout()) return error.TimeoutUnsupported;
            return .{
                .allocator = allocator,
                .identity = identity,
                .options = options,
                .ring = ring,
                .sockets = sockets,
                .operations = operations,
                .metadata = metadata,
            };
        }

        pub fn deinit(self: *Self) Error!void {
            if (self.identity == 0) return;
            if (self.active_sockets != 0) return error.OpenSockets;
            if (self.operations.hasOutstanding() or self.ring.outstanding() != 0)
                return error.OutstandingOperations;
            try self.operations.deinit();
            self.ring.deinit();
            self.allocator.free(self.sockets);
            self.allocator.free(self.metadata);
            self.sockets = &.{};
            self.metadata = &.{};
            self.identity = 0;
        }

        pub fn listen(self: *Self, address: Address, options: ListenOptions) Error!Listener {
            const index = try self.allocateSocket();
            errdefer self.recycleSocket(index);
            const fd = try tcp.listen(address, options);
            self.sockets[index].fd = fd;
            self.sockets[index].state = .listener;
            self.active_sockets += 1;
            return self.handleFor(index);
        }

        pub fn localAddress(self: *Self, socket: Socket) Error!Address {
            return tcp.localAddress((try self.validateSocket(socket, null)).fd);
        }

        /// Reserves accepted-stream capacity before the kernel can accept a descriptor.
        pub fn submitAccept(self: *Self, listener: Listener, user_data: usize) Error!OperationId {
            const slot = try self.validateSocket(listener, .listener);
            if (slot.accept != null) return error.OperationPending;
            const reserved = try self.allocateSocket();
            errdefer self.recycleSocket(reserved);
            const id = try self.reserveOperation(.accept, listener.slot, user_data);
            errdefer self.rejectOperation(id);
            const meta = &self.metadata[id.slot];
            meta.reserved_stream = reserved;
            try self.ring.enqueue(.{
                .opcode = abi.op_accept,
                .fd = slot.fd,
                .address = @intFromPtr(&meta.address),
                .offset = @intFromPtr(&meta.address_len),
                .operation_flags = 0x80000 | 0x800, // SOCK_CLOEXEC | SOCK_NONBLOCK.
                .user_data = targetToken(id),
            });
            slot.accept = id;
            return id;
        }

        /// The connecting socket remains internal until a successful target CQE.
        pub fn submitConnect(self: *Self, address: Address, user_data: usize) Error!OperationId {
            const index = try self.allocateSocket();
            errdefer self.recycleSocket(index);
            const fd = try tcp.createSocket(if (address == .ip4) .ip4 else .ip6);
            var owned_fd = fd;
            errdefer tcp.close(&owned_fd) catch {};
            const id = try self.reserveOperation(.connect, index, user_data);
            errdefer self.rejectOperation(id);
            const encoded = linux.encode(address);
            const meta = &self.metadata[id.slot];
            meta.address = encoded.storage;
            meta.address_len = encoded.len;
            try self.ring.enqueue(.{
                .opcode = abi.op_connect,
                .fd = fd,
                .address = @intFromPtr(&meta.address),
                .offset = encoded.len,
                .user_data = targetToken(id),
            });
            self.sockets[index].state = .connecting;
            self.sockets[index].fd = fd;
            self.sockets[index].connect = id;
            self.active_sockets += 1;
            return id;
        }

        /// Buffers stay borrowed until completion release, including during cancellation.
        pub fn submitRead(self: *Self, stream: Stream, buffer: []u8, user_data: usize) Error!OperationId {
            if (buffer.len == 0) return error.EmptyBuffer;
            const slot = try self.validateSocket(stream, .stream);
            if (slot.read != null) return error.OperationPending;
            const id = try self.reserveOperation(.read, stream.slot, user_data);
            errdefer self.rejectOperation(id);
            try self.ring.enqueue(.{
                .opcode = abi.op_recv,
                // Read-ahead commonly finds an empty socket. Poll first skips the
                // speculative recv without changing one-shot completion or ownership.
                .priority = abi.recvsend_poll_first,
                .fd = slot.fd,
                .address = @intFromPtr(buffer.ptr),
                .length = @intCast(@min(buffer.len, std.math.maxInt(i32))),
                .user_data = targetToken(id),
            });
            slot.read = id;
            return id;
        }

        /// A short write is terminal; callers may resubmit the remaining suffix.
        pub fn submitWrite(self: *Self, stream: Stream, bytes: []const u8, user_data: usize) Error!OperationId {
            if (bytes.len == 0) return error.EmptyBuffer;
            const slot = try self.validateSocket(stream, .stream);
            if (slot.write != null) return error.OperationPending;
            const id = try self.reserveOperation(.write, stream.slot, user_data);
            errdefer self.rejectOperation(id);
            try self.ring.enqueue(.{
                .opcode = abi.op_send,
                .fd = slot.fd,
                .address = @intFromPtr(bytes.ptr),
                .length = @intCast(@min(bytes.len, std.math.maxInt(i32))),
                .operation_flags = 0x4000, // MSG_NOSIGNAL.
                .user_data = targetToken(id),
            });
            slot.write = id;
            return id;
        }

        /// Requests cancellation without manufacturing a terminal result. Once queued,
        /// this loop owns retries of failed cancel CQEs; callers need not retain a timer.
        /// Transient failures retry at most twice, then report an error. Permanent
        /// failures report immediately; later drives drain CQEs without blocking.
        /// Neither failure permits releasing target storage before terminal completion.
        pub fn cancel(self: *Self, id: OperationId) Error!void {
            const meta = self.metaFor(id) orelse return error.InvalidHandle;
            if (meta.completed or meta.target_done) return error.InvalidHandle;
            if (meta.cancel_requested) return;
            try self.enqueueCancellation(id, meta);
            meta.cancel_requested = true;
        }

        fn enqueueCancellation(self: *Self, id: OperationId, meta: *Meta) Error!void {
            try self.ring.enqueue(.{
                .opcode = abi.op_async_cancel,
                .address = targetToken(id),
                .user_data = targetToken(id) | 1,
            });
            meta.cancel_pending = true;
            if (meta.cancel_retry_due) {
                meta.cancel_retry_due = false;
                self.cancellation_retries -= 1;
            }
        }

        fn retryCancellations(self: *Self) Error!void {
            if (self.cancellation_retries == 0) return;
            var first_error: ?Error = null;
            for (self.metadata) |*meta| {
                if (!meta.cancel_retry_due) continue;
                if (meta.cancel_failures >= 3) {
                    first_error = first_error orelse error.Unexpected;
                    continue;
                }
                self.enqueueCancellation(meta.id.?, meta) catch |err| {
                    first_error = first_error orelse err;
                };
            }
            if (first_error) |err| return err;
        }

        /// The public handle becomes stale immediately. Descriptor reuse waits for all
        /// kernel targets, because closing an fd alone does not cancel io_uring reads.
        pub fn close(self: *Self, socket: Socket) Error!void {
            const slot = try self.validateSocket(socket, null);
            // Capacity is reserved for each cancel; queueing cannot exhaust a healthy
            // ring. Keep the handle valid if an unexpected enqueue failure occurs.
            for ([_]?OperationId{ slot.accept, slot.connect, slot.read, slot.write }) |maybe_id| {
                if (maybe_id) |id| {
                    const meta = self.metaFor(id) orelse return error.InvalidHandle;
                    if (!meta.target_done) try self.cancel(id);
                }
            }
            slot.state = .closing;
            try self.finishClosing(socket.slot);
        }

        pub fn wake(self: *Self) Error!void {
            try self.ring.wake();
        }

        /// Processes a bounded batch of actual CQEs. Already deliverable completions
        /// prevent an infinite wait, but never prevent publishing newly queued SQEs.
        pub fn runOnce(self: *Self, timeout_ns: ?u64) Error!usize {
            if (self.identity == 0) return error.Closed;
            // Retry before any potentially indefinite wait, including the early
            // deliverable-completion path. A permanent error still drains ready CQEs
            // nonblockingly, so a late target success can release retained storage.
            var first_error: ?Error = null;
            self.retryCancellations() catch |err| {
                first_error = err;
            };
            if (self.operations.counts().completed != 0) {
                try self.ring.flush();
                if (first_error) |err| return err;
                return 0;
            }
            _ = try self.ring.wait(if (first_error != null) 0 else timeout_ns);
            const before = self.operations.counts().completed;
            for (0..self.options.event_batch) |_| {
                const cqe = try self.ring.pop() orelse break;
                if (cqe.user_data == uring.wake_token) continue;
                const index = cqe.user_data >> 1;
                if (index >= self.metadata.len) return error.InvalidHandle;
                const meta = &self.metadata[@intCast(index)];
                const id = meta.id orelse return error.InvalidHandle;
                if (cqe.user_data & 1 != 0) {
                    if (!meta.cancel_pending) return error.InvalidHandle;
                    // ENOENT and EALREADY are ordinary target/cancel races. This CQE
                    // retires only cancellation storage, never the target's buffers.
                    meta.cancel_pending = false;
                    if (cqe.result < 0 and cqe.result != -2 and cqe.result != -114) {
                        if (!meta.target_done) {
                            // The cancellation SQE was accepted but its CQE failed.
                            // Retain intent before exposing the error to an adapter.
                            meta.cancel_failures += 1;
                            meta.cancel_retry_due = true;
                            self.cancellation_retries += 1;
                            const transient = cqe.result == -4 or cqe.result == -11 or
                                cqe.result == -12 or cqe.result == -16;
                            if (!transient) meta.cancel_failures = 3;
                            if (!transient or meta.cancel_failures >= 3) {
                                first_error = first_error orelse error.Unexpected;
                            }
                        }
                    }
                } else {
                    if (meta.target_done) return error.InvalidHandle;
                    try self.retireTarget(id, cqe.result);
                }
                if (meta.target_done and !meta.cancel_pending and !meta.completed) {
                    self.operations.complete(id, meta.result) catch return error.InvalidHandle;
                    meta.completed = true;
                }
            }
            if (first_error) |err| return err;
            return self.operations.counts().completed - before;
        }

        pub fn takeCompleted(self: *Self) Error!?Completion {
            return self.operations.takeCompleted();
        }

        pub fn release(self: *Self, id: OperationId) Error!void {
            const meta = self.metaFor(id) orelse return error.InvalidHandle;
            if (!meta.completed or !meta.target_done or meta.cancel_pending) return error.InvalidHandle;
            self.operations.release(id) catch return error.InvalidHandle;
            meta.reset();
        }

        fn retireTarget(self: *Self, id: OperationId, result: i32) Error!void {
            const meta = &self.metadata[id.slot];
            const slot = &self.sockets[meta.socket];
            const closing = slot.state == .closing;
            meta.target_done = true;
            if (meta.cancel_retry_due) {
                meta.cancel_retry_due = false;
                self.cancellation_retries -= 1;
            }
            meta.result = if (result == -125) .cancelled else if (result < 0)
                .{ .failure = if (meta.kind == .accept)
                    linux.mapAcceptError(-result)
                else
                    linux.mapSocketError(-result) }
            else switch (meta.kind) {
                .read => .{ .read = if (result == 0) .eof else .{ .bytes = @intCast(result) } },
                .write => .{ .write = @intCast(result) },
                .accept, .connect => undefined,
            };
            switch (meta.kind) {
                .accept => {
                    slot.accept = null;
                    const reserved = meta.reserved_stream.?;
                    meta.reserved_stream = null;
                    if (result >= 0) {
                        var accepted_fd = result;
                        if (closing) {
                            tcp.close(&accepted_fd) catch {};
                            self.recycleSocket(reserved);
                            meta.result = .cancelled;
                        } else if (linux.decode(&meta.address, meta.address_len)) |peer| {
                            self.sockets[reserved].state = .stream;
                            self.sockets[reserved].fd = accepted_fd;
                            self.active_sockets += 1;
                            meta.result = .{ .accepted = .{ .stream = self.handleFor(reserved), .peer = peer } };
                        } else |err| {
                            tcp.close(&accepted_fd) catch {};
                            self.recycleSocket(reserved);
                            meta.result = .{ .failure = err };
                        }
                    } else {
                        self.recycleSocket(reserved);
                    }
                },
                .connect => {
                    slot.connect = null;
                    if (result >= 0 and !closing) {
                        slot.state = .stream;
                        meta.result = .{ .connected = self.handleFor(meta.socket) };
                    } else {
                        if (closing and result >= 0) meta.result = .cancelled;
                        slot.state = .closing;
                    }
                },
                .read => slot.read = null,
                .write => slot.write = null,
            }
            self.finishClosing(meta.socket) catch |err| {
                // A consumed descriptor close error must not strand an already popped
                // target CQE. Preserve successful I/O; attach errors to cancellation.
                switch (meta.result) {
                    .cancelled => meta.result = .{ .failure = err },
                    else => {},
                }
            };
        }

        fn finishClosing(self: *Self, index: u32) tcp.Error!void {
            const slot = &self.sockets[index];
            if (slot.state != .closing or slot.accept != null or slot.connect != null or
                slot.read != null or slot.write != null) return;
            // Linux close consumes the descriptor even on EINTR. Recycle exactly once.
            var close_error: ?tcp.Error = null;
            tcp.close(&slot.fd) catch |err| {
                close_error = err;
            };
            self.active_sockets -= 1;
            self.recycleSocket(index);
            if (close_error) |err| return err;
        }

        fn reserveOperation(self: *Self, kind: Kind, socket: u32, user_data: usize) Error!OperationId {
            const id = try self.operations.submit(user_data);
            const meta = &self.metadata[id.slot];
            meta.reset();
            meta.id = id;
            meta.kind = kind;
            meta.socket = socket;
            return id;
        }

        fn rejectOperation(self: *Self, id: OperationId) void {
            self.operations.rejectSubmission(id) catch unreachable;
            self.metadata[id.slot].reset();
        }

        fn metaFor(self: *Self, id: OperationId) ?*Meta {
            if (id.slot >= self.metadata.len) return null;
            const meta = &self.metadata[id.slot];
            if (meta.id == null or !std.meta.eql(meta.id.?, id)) return null;
            return meta;
        }

        fn allocateSocket(self: *Self) Error!u32 {
            if (self.identity == 0) return error.Closed;
            const index = self.free_socket orelse return error.CapacityExceeded;
            const slot = &self.sockets[index];
            self.free_socket = slot.next_free;
            slot.* = .{ .state = .reserved, .generation = slot.generation };
            return index;
        }

        fn recycleSocket(self: *Self, index: u32) void {
            const slot = &self.sockets[index];
            if (slot.generation == std.math.maxInt(u32)) {
                slot.* = .{ .state = .retired, .generation = slot.generation };
                return;
            }
            slot.* = .{
                .generation = slot.generation + 1,
                .next_free = self.free_socket,
            };
            self.free_socket = index;
        }

        fn handleFor(self: *const Self, index: u32) Socket {
            return .{ .instance = self.identity, .slot = index, .generation = self.sockets[index].generation };
        }

        fn validateSocket(self: *Self, socket: Socket, expected: ?SocketState) Error!*SocketSlot {
            if (socket.instance != self.identity or socket.slot >= self.sockets.len) return error.InvalidHandle;
            const slot = &self.sockets[socket.slot];
            if (socket.generation != slot.generation or
                (slot.state != .listener and slot.state != .stream) or
                (expected != null and slot.state != expected.?)) return error.InvalidHandle;
            return slot;
        }
    };
}

// Tokens are unique while an operation is live. Slot reuse occurs only after both
// the target and its optional cancellation have retired, so old cancels cannot
// match a newer request in the same operation slot.
fn targetToken(id: OperationId) u64 {
    return @as(u64, @intCast(id.slot)) << 1;
}

// Models submission acceptance separately from later cancel CQEs. The real loop
// owns metadata, result delivery and retries; only the kernel queue is replaced.
const CancellationTestRing = struct {
    completions: [16]uring.Cqe = undefined,
    head: usize = 0,
    tail: usize = 0,
    logical_capacity: u32,
    outstanding_count: u32 = 0,
    cancel_submissions: usize = 0,
    flushes: usize = 0,
    waits: usize = 0,
    last_wait: ?u64 = 0,
    fail_enqueue: bool = false,

    fn initLogicalWithOptions(_: std.mem.Allocator, capacity: u32, _: uring.Options) InitError!CancellationTestRing {
        return .{ .logical_capacity = capacity };
    }

    fn deinit(_: *CancellationTestRing) void {}

    fn supportsTimeout(_: *const CancellationTestRing) bool {
        return true;
    }

    fn outstanding(self: *const CancellationTestRing) u32 {
        return self.outstanding_count;
    }

    fn enqueue(self: *CancellationTestRing, sqe: uring.Sqe) Error!void {
        if (self.fail_enqueue) return error.SystemResources;
        if (self.outstanding_count == self.logical_capacity) return error.QueueFull;
        self.outstanding_count += 1;
        if (sqe.opcode == abi.op_async_cancel) self.cancel_submissions += 1;
    }

    fn flush(self: *CancellationTestRing) Error!void {
        self.flushes += 1;
    }

    fn wait(self: *CancellationTestRing, timeout_ns: ?u64) Error!bool {
        self.waits += 1;
        self.last_wait = timeout_ns;
        try self.flush();
        return self.head != self.tail;
    }

    fn pop(self: *CancellationTestRing) Error!?uring.Cqe {
        if (self.head == self.tail) return null;
        const cqe = self.completions[self.head];
        self.head += 1;
        self.outstanding_count -= 1;
        return cqe;
    }

    pub fn complete(self: *CancellationTestRing, id: OperationId, cancel_cqe: bool, result: i32) void {
        self.completions[self.tail] = .{
            .user_data = targetToken(id) | @intFromBool(cancel_cqe),
            .result = result,
            .flags = 0,
        };
        self.tail += 1;
    }
};

/// Test-only CQE injection; absent from normal builds and native API contracts.
pub const cancellation_testing = if (@import("builtin").is_test) struct {
    pub const Loop = LoopWithRing(CancellationTestRing);
} else struct {};

const CancellationTestOwner = struct {
    const TestLoop = LoopWithRing(CancellationTestRing);
    loop: TestLoop,
    stream: Stream,

    fn init(event_batch: usize) !CancellationTestOwner {
        var loop = try TestLoop.init(std.testing.allocator, .{
            .max_sockets = 1,
            .max_operations = 2,
            .event_batch = event_batch,
        });
        // No native descriptor is used by the injected CQE boundary.
        loop.sockets[0].state = .stream;
        loop.free_socket = null;
        return .{ .loop = loop, .stream = loop.handleFor(0) };
    }

    fn deinit(self: *CancellationTestOwner) void {
        self.loop.deinit() catch @panic("Injected operations did not drain");
    }
};

test "accepted cancellation retries after failed CQE before an indefinite wait" {
    for ([_]bool{ false, true }) |target_first| {
        var owner = try CancellationTestOwner.init(1);
        defer owner.deinit();
        const loop = &owner.loop;
        var buffer: [8]u8 = @splat(0xa5);
        const id = try loop.submitRead(owner.stream, &buffer, 91);
        try loop.cancel(id);
        try std.testing.expectEqual(@as(usize, 1), loop.ring.cancel_submissions);
        try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());

        // enqueue succeeded; only the later CQE reports the kernel failure.
        loop.ring.complete(id, true, -12);
        _ = try loop.runOnce(0);
        try std.testing.expect(loop.metadata[id.slot].cancel_retry_due);
        try std.testing.expectError(error.InvalidHandle, loop.release(id));
        try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0xa5)), &buffer);

        _ = try loop.runOnce(null);
        try std.testing.expectEqual(@as(usize, 2), loop.ring.cancel_submissions);
        try std.testing.expectEqual(@as(?u64, null), loop.ring.last_wait);
        try std.testing.expect(loop.metadata[id.slot].cancel_pending);
        loop.ring.complete(id, !target_first, if (target_first) 3 else -2);
        _ = try loop.runOnce(0);
        try std.testing.expectError(error.InvalidHandle, loop.release(id));
        try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
        loop.ring.complete(id, target_first, if (target_first) -2 else 3);
        _ = try loop.runOnce(0);
        const completion = (try loop.takeCompleted()).?;
        try std.testing.expectEqual(id, completion.id);
        try std.testing.expectEqual(@as(usize, 3), completion.result.read.bytes);
        try std.testing.expectEqual(@as(usize, 91), completion.user_data);
        try loop.release(id);
        try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
        try std.testing.expectEqual(@as(u32, 0), loop.ring.outstanding());
        try std.testing.expectEqual(@as(usize, 0), loop.cancellation_retries);
    }
}

test "failed cancel retries are published with an already deliverable target" {
    var owner = try CancellationTestOwner.init(2);
    defer owner.deinit();
    const loop = &owner.loop;
    var buffer: [8]u8 = undefined;
    const read_id = try loop.submitRead(owner.stream, &buffer, 1);
    const write_id = try loop.submitWrite(owner.stream, "data", 2);
    try loop.cancel(read_id);
    loop.ring.complete(write_id, false, 4);
    loop.ring.complete(read_id, true, -11);
    _ = try loop.runOnce(0);
    const waits = loop.ring.waits;
    const flushes = loop.ring.flushes;
    _ = try loop.runOnce(null);
    try std.testing.expectEqual(waits, loop.ring.waits);
    try std.testing.expectEqual(flushes + 1, loop.ring.flushes);
    try std.testing.expectEqual(@as(usize, 2), loop.ring.cancel_submissions);
    try std.testing.expectEqual(write_id, (try loop.takeCompleted()).?.id);
    try loop.release(write_id);

    // Close invalidates admission but does not enqueue a duplicate cancellation.
    try loop.close(owner.stream);
    try std.testing.expectEqual(@as(usize, 2), loop.ring.cancel_submissions);
    loop.active_sockets = 1;
    loop.sockets[0].state = .stream; // Retire the synthetic descriptor without syscalls.
    loop.ring.complete(read_id, false, -125);
    loop.ring.complete(read_id, true, 0);
    _ = try loop.runOnce(null);
    const completion = (try loop.takeCompleted()).?;
    try std.testing.expectEqual(Result.cancelled, completion.result);
    try loop.release(read_id);
    loop.active_sockets = 0;
}

test "persistent cancel CQE failure is bounded and still drains a late target" {
    var owner = try CancellationTestOwner.init(1);
    defer owner.deinit();
    const loop = &owner.loop;
    var buffer: [8]u8 = undefined;
    const id = try loop.submitRead(owner.stream, &buffer, 0);
    try loop.cancel(id);
    for (0..3) |attempt| {
        loop.ring.complete(id, true, -11);
        if (attempt < 2) {
            _ = try loop.runOnce(null);
        } else {
            try std.testing.expectError(error.Unexpected, loop.runOnce(null));
        }
        try std.testing.expectError(error.InvalidHandle, loop.release(id));
    }
    try std.testing.expectEqual(@as(usize, 3), loop.ring.cancel_submissions);
    for (0..3) |_| {
        try std.testing.expectError(error.Unexpected, loop.runOnce(null));
        try std.testing.expectEqual(@as(?u64, 0), loop.ring.last_wait);
    }
    try std.testing.expectEqual(@as(usize, 3), loop.ring.cancel_submissions);
    loop.ring.complete(id, false, 1);
    try std.testing.expectError(error.Unexpected, loop.runOnce(null));
    try std.testing.expectEqual(@as(usize, 1), (try loop.takeCompleted()).?.result.read.bytes);
    try loop.release(id);
    _ = try loop.runOnce(0);
    try std.testing.expectEqual(@as(usize, 0), loop.cancellation_retries);
}

test "permanent cancel failure stops submission retries but permits terminal recovery" {
    var owner = try CancellationTestOwner.init(2);
    defer owner.deinit();
    const loop = &owner.loop;
    var buffer: [8]u8 = undefined;
    const id = try loop.submitRead(owner.stream, &buffer, 0);
    try loop.cancel(id);
    loop.ring.complete(id, true, -22);
    try std.testing.expectError(error.Unexpected, loop.runOnce(null));
    try std.testing.expectError(error.Unexpected, loop.runOnce(null));
    try std.testing.expectEqual(@as(usize, 1), loop.ring.cancel_submissions);
    try std.testing.expectEqual(@as(?u64, 0), loop.ring.last_wait);
    loop.ring.complete(id, false, -125);
    try std.testing.expectError(error.Unexpected, loop.runOnce(null));
    try std.testing.expectEqual(Result.cancelled, (try loop.takeCompleted()).?.result);
    try loop.release(id);
    _ = try loop.runOnce(0);
}

test "failed retry enqueue preserves intent and a queued target wins before retry CQE" {
    var owner = try CancellationTestOwner.init(2);
    defer owner.deinit();
    const loop = &owner.loop;
    var buffer: [8]u8 = undefined;
    const id = try loop.submitRead(owner.stream, &buffer, 0);
    try loop.cancel(id);
    loop.ring.complete(id, true, -16);
    _ = try loop.runOnce(0);
    loop.ring.fail_enqueue = true;
    try std.testing.expectError(error.SystemResources, loop.runOnce(null));
    try std.testing.expectEqual(@as(?u64, 0), loop.ring.last_wait);
    try std.testing.expect(loop.metadata[id.slot].cancel_retry_due);
    try std.testing.expectError(error.InvalidHandle, loop.release(id));
    loop.ring.fail_enqueue = false;
    // Target success is already queued when the next drive publishes its retry.
    loop.ring.complete(id, false, 2);
    _ = try loop.runOnce(null);
    try std.testing.expectError(error.InvalidHandle, loop.release(id));
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    loop.ring.complete(id, true, -12);
    _ = try loop.runOnce(null);
    try std.testing.expectEqual(@as(usize, 2), (try loop.takeCompleted()).?.result.read.bytes);
    try loop.release(id);
    try std.testing.expectEqual(@as(usize, 0), loop.cancellation_retries);
}

fn waitCompletion(loop: *Loop) !Completion {
    for (0..1000) |_| {
        if (try loop.takeCompleted()) |completion| return completion;
        _ = try loop.runOnce(10_000_000);
    }
    return error.TestTimeout;
}

const Pair = struct { listener: Listener, client: Stream, server: Stream };

fn connectedPair(loop: *Loop) !Pair {
    const listener = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    const accept_id = try loop.submitAccept(listener, 11);
    const connect_id = try loop.submitConnect(try loop.localAddress(listener), 22);
    var client: ?Stream = null;
    var server: ?Stream = null;
    for (0..2) |_| {
        const completion = try waitCompletion(loop);
        if (std.meta.eql(completion.id, accept_id)) {
            server = completion.result.accepted.stream;
            try std.testing.expectEqual(@as(usize, 11), completion.user_data);
        } else {
            try std.testing.expectEqual(connect_id, completion.id);
            client = completion.result.connected;
            try std.testing.expectEqual(@as(usize, 22), completion.user_data);
        }
        try loop.release(completion.id);
    }
    return .{ .listener = listener, .client = client.?, .server = server.? };
}

test "uring TCP accepts connects transfers data and reports peer EOF" {
    if (comptime !is_supported) return error.SkipZigTest;
    // Initialization is deliberately required: disabled io_uring fails Linux tests.
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 4, .max_operations = 4 });
    defer loop.deinit() catch unreachable;
    const pair = try connectedPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.client) catch unreachable;
    defer loop.close(pair.server) catch unreachable;

    var buffer: [64]u8 = undefined;
    const read_id = try loop.submitRead(pair.server, &buffer, 33);
    const write_id = try loop.submitWrite(pair.client, "uring TCP", 44);
    try std.testing.expectError(error.InvalidHandle, loop.release(read_id));
    for (0..2) |_| {
        const completion = try waitCompletion(&loop);
        if (std.meta.eql(completion.id, read_id)) {
            try std.testing.expectEqual(@as(usize, 9), completion.result.read.bytes);
            try std.testing.expectEqualSlices(u8, "uring TCP", buffer[0..9]);
        } else {
            try std.testing.expectEqual(write_id, completion.id);
            try std.testing.expectEqual(@as(usize, 9), completion.result.write);
        }
        try loop.release(completion.id);
    }
    try tcp.shutdown(loop.sockets[pair.client.slot].fd, .send);
    _ = try loop.submitRead(pair.server, &buffer, 55);
    const eof = try waitCompletion(&loop);
    try std.testing.expectEqual(ReadResult.eof, eof.result.read);
    try loop.release(eof.id);
}

test "uring single operation slot resets canceled state and sockaddr capacity across reuse" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 4,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;
    var peer = try Loop.init(std.testing.allocator, .{
        .max_sockets = 4,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer peer.deinit() catch unreachable;
    const listener = try loop.listen(try tcp.parseAddress("::1", 0), .{});
    defer loop.close(listener) catch unreachable;
    const peer_listener = try peer.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    defer peer.close(peer_listener) catch unreachable;

    for (0..3) |_| {
        // Keep each iteration within the configured socket table capacity.
        {
            // IPv4 connect leaves a shorter sockaddr than the subsequent IPv6 accept
            // requires. A stale input length would truncate the returned peer address.
            const connect_id = try loop.submitConnect(try peer.localAddress(peer_listener), 101);
            const connected = try waitCompletion(&loop);
            try loop.release(connected.id);
            const outgoing = connected.result.connected;
            defer loop.close(outgoing) catch unreachable;
            try std.testing.expectEqual(connect_id, connected.id);
            try std.testing.expectEqual(@as(usize, 101), connected.user_data);
            const peer_accept_id = try peer.submitAccept(peer_listener, 102);
            const peer_accepted = try waitCompletion(&peer);
            try peer.release(peer_accepted.id);
            const outgoing_peer = peer_accepted.result.accepted.stream;
            defer peer.close(outgoing_peer) catch unreachable;
            try std.testing.expectEqual(peer_accept_id, peer_accepted.id);

            const canceled_accept_id = try loop.submitAccept(listener, 103);
            try loop.cancel(canceled_accept_id);
            const canceled_accept = try waitCompletion(&loop);
            try loop.release(canceled_accept.id);
            try std.testing.expectEqual(canceled_accept_id, canceled_accept.id);
            try std.testing.expectEqual(Result.cancelled, canceled_accept.result);
            try std.testing.expectEqual(@as(usize, 103), canceled_accept.user_data);

            const peer_connect_id = try peer.submitConnect(try loop.localAddress(listener), 104);
            const peer_connected = try waitCompletion(&peer);
            try peer.release(peer_connected.id);
            const incoming_peer = peer_connected.result.connected;
            defer peer.close(incoming_peer) catch unreachable;
            try std.testing.expectEqual(peer_connect_id, peer_connected.id);
            const accept_id = try loop.submitAccept(listener, 105);
            const accepted = try waitCompletion(&loop);
            try loop.release(accepted.id);
            const incoming = accepted.result.accepted.stream;
            defer loop.close(incoming) catch unreachable;
            try std.testing.expectEqual(accept_id, accepted.id);
            try std.testing.expectEqual(@as(usize, 105), accepted.user_data);
            try std.testing.expect(std.meta.eql(
                try peer.localAddress(incoming_peer),
                accepted.result.accepted.peer,
            ));
            try std.testing.expectError(error.InvalidHandle, loop.cancel(canceled_accept_id));

            var buffer: [8]u8 = @splat(0xa5);
            const canceled_read_id = try loop.submitRead(incoming, &buffer, 106);
            try loop.cancel(canceled_read_id);
            const canceled_read = try waitCompletion(&loop);
            try loop.release(canceled_read.id);
            try std.testing.expectEqual(canceled_read_id, canceled_read.id);
            try std.testing.expectEqual(Result.cancelled, canceled_read.result);
            for (buffer) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);

            const read_id = try loop.submitRead(incoming, &buffer, 107);
            const write_id = try peer.submitWrite(incoming_peer, "reuse", 108);
            const written = try waitCompletion(&peer);
            try peer.release(written.id);
            try std.testing.expectEqual(write_id, written.id);
            try std.testing.expectEqual(@as(usize, 5), written.result.write);
            const received = try waitCompletion(&loop);
            try loop.release(received.id);
            try std.testing.expectEqual(read_id, received.id);
            try std.testing.expectEqual(@as(usize, 107), received.user_data);
            try std.testing.expectEqual(@as(usize, 5), received.result.read.bytes);
            try std.testing.expectEqualSlices(u8, "reuse", buffer[0..5]);
            for (buffer[5..]) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
            try std.testing.expectError(error.InvalidHandle, loop.cancel(canceled_read_id));
            try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
            try std.testing.expectEqual(@as(?Completion, null), try peer.takeCompleted());
        }
    }
}

test "uring poll-first reads buffered short data before EOF and preserves guard bytes" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 3, .max_operations = 2 });
    defer loop.deinit() catch unreachable;
    const pair = try connectedPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.client) catch unreachable;
    defer loop.close(pair.server) catch unreachable;

    // Queue data and FIN before any RECV. Poll-first must observe existing
    // readiness, drain the short payload, then report EOF on the next request.
    const write = try loop.submitWrite(pair.client, "ready", 61);
    const sent = try waitCompletion(&loop);
    try std.testing.expectEqual(write, sent.id);
    try std.testing.expectEqual(@as(usize, 5), sent.result.write);
    try loop.release(write);
    try tcp.shutdown(loop.sockets[pair.client.slot].fd, .send);

    var guarded: [18]u8 = @splat(0xa5);
    const read = try loop.submitRead(pair.server, guarded[1..17], 62);
    try std.testing.expectError(error.InvalidHandle, loop.release(read));
    const received = try waitCompletion(&loop);
    try std.testing.expectEqual(read, received.id);
    try std.testing.expectEqual(@as(usize, 62), received.user_data);
    try std.testing.expectEqual(@as(usize, 5), received.result.read.bytes);
    try std.testing.expectEqualSlices(u8, "ready", guarded[1..6]);
    try std.testing.expectEqual(@as(u8, 0xa5), guarded[0]);
    for (guarded[6..]) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try loop.release(read);

    const eof_read = try loop.submitRead(pair.server, guarded[1..17], 63);
    const eof = try waitCompletion(&loop);
    try std.testing.expectEqual(eof_read, eof.id);
    try std.testing.expectEqual(ReadResult.eof, eof.result.read);
    try loop.release(eof_read);
    try std.testing.expectEqual(@as(u32, 0), loop.ring.outstanding());
}

test "uring poll-first cancellation retires the read before buffer reuse" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 3, .max_operations = 2 });
    defer loop.deinit() catch unreachable;
    const pair = try connectedPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.client) catch unreachable;
    defer loop.close(pair.server) catch unreachable;

    var buffer: [16]u8 = @splat(0xa5);
    const read = try loop.submitRead(pair.server, &buffer, 64);
    // An empty socket must stay pending after poll is armed, retaining its buffer.
    try std.testing.expectEqual(@as(usize, 0), try loop.runOnce(1_000_000));
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try loop.cancel(read);
    try std.testing.expectError(error.InvalidHandle, loop.release(read));
    const canceled = try waitCompletion(&loop);
    try std.testing.expectEqual(read, canceled.id);
    try std.testing.expectEqual(Result.cancelled, canceled.result);
    try std.testing.expectEqual(@as(u32, 0), loop.ring.outstanding());
    for (buffer) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
    try loop.release(read);

    // Reuse only after both target and cancellation CQEs have retired. A newly
    // arriving byte belongs to the replacement read, not the canceled request.
    const replacement = try loop.submitRead(pair.server, &buffer, 65);
    const write = try loop.submitWrite(pair.client, "r", 66);
    for (0..2) |_| {
        const completion = try waitCompletion(&loop);
        if (std.meta.eql(completion.id, replacement)) {
            try std.testing.expectEqual(@as(usize, 1), completion.result.read.bytes);
            try std.testing.expectEqual(@as(u8, 'r'), buffer[0]);
        } else {
            try std.testing.expectEqual(write, completion.id);
            try std.testing.expectEqual(@as(usize, 1), completion.result.write);
        }
        try loop.release(completion.id);
    }
    for (buffer[1..]) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
    try std.testing.expectEqual(@as(u32, 0), loop.ring.outstanding());
}

test "uring full operation capacity still permits cancellation and retains delivered slots" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 4, .max_operations = 2, .event_batch = 1 });
    defer loop.deinit() catch unreachable;
    const pair = try connectedPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.client) catch unreachable;
    defer loop.close(pair.server) catch unreachable;
    var client_buffer: [1]u8 = undefined;
    var server_buffer: [1]u8 = undefined;
    const first = try loop.submitRead(pair.server, &server_buffer, 1);
    const second = try loop.submitRead(pair.client, &client_buffer, 2);
    try std.testing.expectError(error.CapacityExceeded, loop.submitWrite(pair.client, "x", 3));
    try loop.cancel(first);
    try loop.cancel(first);
    try loop.cancel(second);
    try std.testing.expectError(error.InvalidHandle, loop.release(first));
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    const completed_first = try waitCompletion(&loop);
    try std.testing.expectEqual(Result.cancelled, completed_first.result);
    try std.testing.expectError(error.CapacityExceeded, loop.submitWrite(pair.client, "x", 3));
    const completed_second = try waitCompletion(&loop);
    try std.testing.expectEqual(Result.cancelled, completed_second.result);
    try std.testing.expectEqual(@as(u32, 0), loop.ring.outstanding());
    try loop.release(completed_first.id);
    try loop.release(completed_second.id);
    try std.testing.expectError(error.InvalidHandle, loop.cancel(first));
    try std.testing.expectError(error.InvalidHandle, loop.release(first));
}

test "uring successful target wins cancellation race and cancel CQE cannot retire target" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 4, .max_operations = 2, .event_batch = 1 });
    defer loop.deinit() catch unreachable;
    const pair = try connectedPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.client) catch unreachable;
    defer loop.close(pair.server) catch unreachable;

    const id = try loop.submitWrite(pair.client, "race", 7);
    // Wait for a real retained kernel CQE without popping it through the loop.
    try std.testing.expect(try loop.ring.wait(1_000_000_000));
    try loop.cancel(id);
    try std.testing.expectError(error.InvalidHandle, loop.release(id));
    const completion = try waitCompletion(&loop);
    try std.testing.expectEqual(@as(usize, 4), completion.result.write);
    try std.testing.expectEqual(@as(u32, 0), loop.ring.outstanding());
    try loop.release(id);
}

test "uring closing pending sockets defers reuse and cancels reserved accepts" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 2, .max_operations = 1, .event_batch = 1 });
    defer loop.deinit() catch unreachable;
    const address = try tcp.parseAddress("127.0.0.1", 0);
    const listener = try loop.listen(address, .{});
    const accept_id = try loop.submitAccept(listener, 9);
    try loop.close(listener);
    try std.testing.expectError(error.InvalidHandle, loop.localAddress(listener));
    try std.testing.expectError(error.CapacityExceeded, loop.listen(address, .{}));
    try std.testing.expectError(error.OpenSockets, loop.deinit());
    const completion = try waitCompletion(&loop);
    try std.testing.expectEqual(accept_id, completion.id);
    try std.testing.expectEqual(Result.cancelled, completion.result);
    try loop.release(completion.id);
    const replacement = try loop.listen(address, .{});
    try std.testing.expect(!std.meta.eql(listener, replacement));
    try std.testing.expectError(error.InvalidHandle, loop.close(listener));
    try loop.close(replacement);
}

test "uring connect cancellation either transfers success or reclaims its internal socket" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 2, .max_operations = 1 });
    defer loop.deinit() catch unreachable;
    const listener = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    defer loop.close(listener) catch unreachable;
    const id = try loop.submitConnect(try loop.localAddress(listener), 1);
    try loop.cancel(id);
    const completion = try waitCompletion(&loop);
    switch (completion.result) {
        .connected => |stream| try loop.close(stream),
        .cancelled => {},
        else => return error.UnexpectedConnectResult,
    }
    try loop.release(id);
    try std.testing.expectEqual(@as(usize, 1), loop.active_sockets);
    try std.testing.expectEqual(@as(u32, 0), loop.ring.outstanding());
}

test "uring closing a stream with a pending read reclaims capacity after retirement" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 3, .max_operations = 2, .event_batch = 1 });
    defer loop.deinit() catch unreachable;
    const pair = try connectedPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.client) catch unreachable;
    var buffer: [8]u8 = undefined;
    const id = try loop.submitRead(pair.server, &buffer, 8);
    _ = try loop.runOnce(0);
    try loop.close(pair.server);
    try std.testing.expectError(error.InvalidHandle, loop.localAddress(pair.server));
    try std.testing.expectError(error.InvalidHandle, loop.close(pair.server));
    try std.testing.expectError(error.CapacityExceeded, loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{}));
    const completion = try waitCompletion(&loop);
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(Result.cancelled, completion.result);
    try loop.release(id);
    const replacement = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    try std.testing.expectEqual(pair.server.slot, replacement.slot);
    try std.testing.expect(pair.server.generation != replacement.generation);
    try loop.close(replacement);
}

test "uring wake and pending-completion guard never consume queued results" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 3, .max_operations = 2 });
    defer loop.deinit() catch unreachable;
    const pair = try connectedPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.client) catch unreachable;
    defer loop.close(pair.server) catch unreachable;
    try loop.wake();
    _ = try loop.runOnce(null);
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    const id = try loop.submitWrite(pair.client, "x", 1);
    for (0..1000) |_| {
        _ = try loop.runOnce(10_000_000);
        if (loop.operations.counts().completed != 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), loop.operations.counts().completed);
    // A deliverable write must not prevent publishing a newly queued read.
    var buffer: [1]u8 = undefined;
    const read = try loop.submitRead(pair.server, &buffer, 2);
    try std.testing.expectEqual(@as(usize, 0), try loop.runOnce(null));
    try std.testing.expectEqual(
        loop.ring.local_tail,
        @atomicLoad(u32, loop.ring.sq_head, .acquire),
    );
    const completion = (try loop.takeCompleted()).?;
    try std.testing.expectEqual(id, completion.id);
    try loop.release(id);
    _ = try loop.runOnce(0);
    const received = (try loop.takeCompleted()) orelse try waitCompletion(&loop);
    try std.testing.expectEqual(read, received.id);
    try std.testing.expectEqual(@as(usize, 1), received.result.read.bytes);
    try std.testing.expectEqual(@as(u8, 'x'), buffer[0]);
    try loop.release(read);
}

test "uring finite waits publish pending reads without releasing borrowed storage" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 3, .max_operations = 2 });
    defer loop.deinit() catch unreachable;
    const pair = try connectedPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.client) catch unreachable;
    defer loop.close(pair.server) catch unreachable;

    var buffer: [1]u8 = undefined;
    const id = try loop.submitRead(pair.server, &buffer, 7);
    try std.testing.expectEqual(@as(usize, 0), try loop.runOnce(1_000_000));
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try std.testing.expectEqual(@as(u32, 1), loop.ring.outstanding());
    try std.testing.expectEqual(
        loop.ring.local_tail,
        @atomicLoad(u32, loop.ring.sq_head, .acquire),
    );
    try std.testing.expectError(error.InvalidHandle, loop.release(id));

    // A wait deadline does not cancel the read or return the caller's buffer.
    // Both target and cancel CQEs must retire before the operation is releasable.
    try loop.cancel(id);
    const completion = try waitCompletion(&loop);
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(Result.cancelled, completion.result);
    try std.testing.expectEqual(@as(u32, 0), loop.ring.outstanding());
    try loop.release(id);
}

test "uring TCP can opt out of network iowait policy independently of same-thread mode" {
    if (comptime !is_supported) return error.SkipZigTest;
    try std.testing.expect(@as(Options, .{}).avoid_iowait);
    for ([_]bool{ false, true }) |same_thread| {
        var loop = try Loop.init(std.testing.allocator, .{
            .max_sockets = 1,
            .max_operations = 1,
            .same_thread = same_thread,
            .avoid_iowait = false,
        });
        defer loop.deinit() catch unreachable;
        try std.testing.expect(!loop.options.avoid_iowait);
        try std.testing.expect(!loop.ring.avoid_iowait);
    }
}

test "uring same-thread zero polling drives socket read cancellation wake and finite waits" {
    try testSocketWaitPolicy(false, false);
}

test "uring deferred task work drives delayed socket completion cancellation and zero polls" {
    try testSocketWaitPolicy(true, false);
}

test "uring NO_IOWAIT socket waits preserve timeout cancellation and wake when advertised" {
    try testSocketWaitPolicy(false, true);
}

fn testSocketWaitPolicy(require_deferred: bool, require_no_iowait: bool) !void {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 3,
        .max_operations = 2,
        .same_thread = !require_no_iowait,
    });
    defer loop.deinit() catch unreachable;
    const cooperative = abi.setup_cqsize | abi.setup_coop_taskrun | abi.setup_taskrun_flag;
    const deferred = cooperative | abi.setup_single_issuer | abi.setup_defer_taskrun;
    try std.testing.expect(loop.ring.accepted_setup_flags == abi.setup_cqsize or
        loop.ring.accepted_setup_flags == cooperative or loop.ring.accepted_setup_flags == deferred);
    if (require_deferred and loop.ring.accepted_setup_flags != deferred) return error.SkipZigTest;
    if (require_no_iowait and loop.ring.setup_features & abi.feature_no_iowait == 0) {
        return error.SkipZigTest;
    }
    try std.testing.expect(loop.options.avoid_iowait);
    try std.testing.expect(loop.ring.avoid_iowait);
    const pair = try connectedPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.client) catch unreachable;
    defer loop.close(pair.server) catch unreachable;
    try std.testing.expectEqual(!require_no_iowait, loop.options.same_thread);
    try std.testing.expectEqual(@as(?uring.Cqe, null), try loop.ring.pop());

    var buffer: [1]u8 = undefined;
    const read = try loop.submitRead(pair.server, &buffer, 71);
    try loop.ring.flush();
    try std.testing.expectEqual(@as(?uring.Cqe, null), try loop.ring.pop());
    try std.testing.expectEqual(@as(usize, 0), try loop.runOnce(1_000_000));
    try std.testing.expectError(error.InvalidHandle, loop.release(read));
    const write = try loop.submitWrite(pair.client, "c", 72);
    var seen_read = false;
    var seen_write = false;
    const limit = try linux.monotonicNs() + 5 * std.time.ns_per_s;
    while (!seen_read or !seen_write) {
        _ = try loop.runOnce(0);
        while (try loop.takeCompleted()) |completion| {
            if (std.meta.eql(completion.id, read)) {
                try std.testing.expect(!seen_read);
                try std.testing.expectEqual(@as(usize, 1), completion.result.read.bytes);
                try std.testing.expectEqual(@as(u8, 'c'), buffer[0]);
                seen_read = true;
            } else {
                try std.testing.expectEqual(write, completion.id);
                try std.testing.expect(!seen_write);
                try std.testing.expectEqual(@as(usize, 1), completion.result.write);
                seen_write = true;
            }
            try loop.release(completion.id);
        }
        if (try linux.monotonicNs() >= limit) return error.TestTimeout;
    }

    const canceled = try loop.submitRead(pair.server, &buffer, 73);
    _ = try loop.runOnce(0);
    try loop.ring.flush();
    try loop.cancel(canceled);
    var retired = false;
    while (!retired) {
        _ = try loop.runOnce(if (require_no_iowait) 1_000_000 else 0);
        if (try loop.takeCompleted()) |completion| {
            try std.testing.expectEqual(canceled, completion.id);
            try std.testing.expectEqual(Result.cancelled, completion.result);
            try std.testing.expectEqual(@as(u32, 0), loop.ring.outstanding());
            try loop.release(canceled);
            retired = true;
        }
        if (try linux.monotonicNs() >= limit) return error.TestTimeout;
    }
    try loop.wake();
    try std.testing.expectEqual(@as(usize, 0), try loop.runOnce(1_000_000_000));
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try std.testing.expectEqual(@as(usize, 0), try loop.runOnce(1_000_000));
}

test "uring performs no user-space allocations after initialization" {
    if (comptime !is_supported) return error.SkipZigTest;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var loop = try Loop.init(failing.allocator(), .{ .max_sockets = 3, .max_operations = 2 });
    defer loop.deinit() catch unreachable;
    failing.fail_index = failing.alloc_index;
    const pair = try connectedPair(&loop);
    var buffer: [1]u8 = undefined;
    const id = try loop.submitRead(pair.server, &buffer, 1);
    try loop.cancel(id);
    const completion = try waitCompletion(&loop);
    try std.testing.expectEqual(Result.cancelled, completion.result);
    try loop.release(id);
    try loop.close(pair.server);
    try loop.close(pair.client);
    try loop.close(pair.listener);
    try std.testing.expect(!failing.has_induced_failure);
}

test "uring large logical capacity preserves cancellation and completion slot lifetimes" {
    if (comptime !is_supported) return error.SkipZigTest;
    for ([_]usize{ 20_000, 65_000 }) |capacity| {
        var loop = try Loop.init(std.testing.allocator, .{
            .max_sockets = 3,
            .max_operations = capacity,
            .event_batch = 1024,
        });
        defer loop.deinit() catch unreachable;
        const pair = try connectedPair(&loop);
        defer loop.close(pair.listener) catch unreachable;
        defer loop.close(pair.client) catch unreachable;
        defer loop.close(pair.server) catch unreachable;

        // Real single-shot NOPs exercise the same token/CQE/cancel lifecycle
        // without requiring tens of thousands of descriptors from the CI host.
        const ids = try std.testing.allocator.alloc(OperationId, capacity);
        defer std.testing.allocator.free(ids);
        for (ids, 0..) |*id, index| {
            if (index == loop.ring.sq_capacity - 1) {
                // Force a flush failure before this new target is accepted. The
                // published old SQEs remain live, but the new logical reservation
                // must roll back and must never produce an extra completion.
                const descriptor = loop.ring.fd;
                loop.ring.fd = std.math.maxInt(i32);
                const outstanding = loop.ring.outstanding();
                const available = loop.operations.counts().available;
                const rejected = loop.submitWrite(pair.client, "rejected", capacity);
                loop.ring.fd = descriptor;
                try std.testing.expectError(error.InvalidDescriptor, rejected);
                try std.testing.expectEqual(outstanding, loop.ring.outstanding());
                try std.testing.expectEqual(available, loop.operations.counts().available);
            }
            id.* = try loop.reserveOperation(.write, pair.client.slot, index);
            try loop.ring.enqueue(.{ .opcode = abi.op_nop, .user_data = targetToken(id.*) });
        }
        try std.testing.expectError(error.CapacityExceeded, loop.submitWrite(pair.client, "x", 0));
        for (ids) |id| try loop.cancel(id);
        try std.testing.expectEqual(@as(u32, @intCast(capacity * 2)), loop.ring.outstanding());
        try std.testing.expectError(error.InvalidHandle, loop.release(ids[0]));

        const seen = try std.testing.allocator.alloc(bool, capacity);
        defer std.testing.allocator.free(seen);
        @memset(seen, false);
        for (0..capacity) |_| {
            const completion = try waitCompletion(&loop);
            try std.testing.expect(completion.user_data < capacity);
            try std.testing.expect(!seen[completion.user_data]);
            seen[completion.user_data] = true;
            try std.testing.expectEqual(ids[completion.user_data], completion.id);
            switch (completion.result) {
                .write => |count| try std.testing.expectEqual(@as(usize, 0), count),
                .cancelled => {},
                else => return error.UnexpectedNopResult,
            }
            const meta = loop.metaFor(completion.id).?;
            try std.testing.expect(meta.target_done and !meta.cancel_pending);
        }
        // Delivered completions retain every logical slot until explicit release.
        try std.testing.expectError(error.CapacityExceeded, loop.submitWrite(pair.client, "x", 0));
        try std.testing.expectEqual(@as(u32, 0), loop.ring.outstanding());
        for (ids) |id| try loop.release(id);
        try std.testing.expectEqual(capacity, loop.operations.counts().available);
        const replacement = try loop.submitWrite(pair.client, "x", 0);
        const completion = try waitCompletion(&loop);
        try std.testing.expectEqual(replacement, completion.id);
        try std.testing.expectEqual(@as(usize, 1), completion.result.write);
        try loop.release(replacement);
    }
}
