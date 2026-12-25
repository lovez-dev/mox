//! Bounded, single-owner macOS/FreeBSD TCP readiness loop.
//!
//! All methods except wake() are serialized by one owner. No threads are started and
//! no user-space allocations occur after init. Read/write buffers remain borrowed
//! through completion release, including cancellation. A successful accept/connect
//! completion transfers a stream which the caller must close independently of release.
//! Close every socket, cancel pending connects, and release every completion before
//! deinit. Do not copy an initialized loop. Stop all wake callers before destruction.
//!
//! Each submission attempts one nonblocking syscall before waiting for readiness.
//! Short transfers are terminal. Resubmission attempts I/O immediately, so stopping
//! after a short transfer does not lose EV_CLEAR readiness. EOF is observed via recv
//! after buffered bytes. Relative poll timeouts do not impose operation deadlines;
//! the runtime can enforce deadlines with cancel() and interrupt polling with wake().

const std = @import("std");
const instance_id = @import("instance_id.zig");
const operation = @import("operation.zig");
const bsd_tcp = @import("backends/bsd_tcp.zig");
const kqueue = @import("backends/kqueue.zig");

pub const is_supported = bsd_tcp.is_supported and kqueue.is_supported;
pub const Address = bsd_tcp.Address;
pub const ListenOptions = bsd_tcp.ListenOptions;
pub const Socket = struct {
    instance: u64,
    slot: u32,
    generation: u32,
};
pub const Listener = Socket;
pub const Stream = Socket;

pub const ReadResult = union(enum) {
    bytes: usize,
    eof,
};

pub const Result = union(enum) {
    accepted: struct {
        stream: Stream,
        peer: Address,
    },
    connected: Stream,
    read: ReadResult,
    write: usize,
    cancelled,
    failure: bsd_tcp.Error,
};

const OperationTable = operation.OperationTable(Result);
pub const OperationId = operation.Id;
pub const Completion = OperationTable.Completion;

pub const Options = struct {
    max_sockets: usize = 1024,
    max_operations: usize = 4096,
    event_batch: usize = 128,
};

pub const Error = bsd_tcp.Error || kqueue.Error || error{
    Closed,
    CapacityExceeded,
    EmptyBuffer,
    InvalidHandle,
    InvalidOptions,
    OpenSockets,
    OperationPending,
    OutstandingOperations,
    SizeOverflow,
    Unsupported,
};

pub const InitError = Error || std.mem.Allocator.Error || instance_id.Error ||
    OperationTable.InitError || kqueue.InitError;
pub const Loop = if (is_supported) BsdLoop else UnsupportedLoop;

/// The unsupported-target type preserves the public method surface without importing native
/// operating-system behavior into callers' code.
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

    pub fn submitAccept(
        _: *UnsupportedLoop,
        _: Listener,
        _: usize,
    ) Error!OperationId {
        return error.Unsupported;
    }

    pub fn submitConnect(_: *UnsupportedLoop, _: Address, _: usize) Error!OperationId {
        return error.Unsupported;
    }

    pub fn wake(_: *UnsupportedLoop) Error!void {
        return error.Unsupported;
    }

    pub fn submitRead(
        _: *UnsupportedLoop,
        _: Stream,
        _: []u8,
        _: usize,
    ) Error!OperationId {
        return error.Unsupported;
    }

    pub fn submitWrite(
        _: *UnsupportedLoop,
        _: Stream,
        _: []const u8,
        _: usize,
    ) Error!OperationId {
        return error.Unsupported;
    }

    pub fn cancel(_: *UnsupportedLoop, _: OperationId) Error!void {
        return error.Unsupported;
    }

    pub fn close(_: *UnsupportedLoop, _: Socket) Error!void {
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

const SocketState = enum { free, reserved, listener, connecting, stream, retired };
const OperationKind = enum { free, accept, connect, read, write };

const SocketSlot = struct {
    state: SocketState = .free,
    generation: u32 = 1,
    next_free: ?u32 = null,
    fd: i32 = bsd_tcp.invalid_fd,
    registered: bool = false,
    connect_operation: ?OperationId = null,
    accept_operation: ?OperationId = null,
    reserved_stream: ?u32 = null,
    read_operation: ?OperationId = null,
    write_operation: ?OperationId = null,
};

const OperationMeta = struct {
    id: ?OperationId = null,
    kind: OperationKind = .free,
    pending: bool = false,
    socket_slot: u32 = 0,
    socket_generation: u32 = 0,
    reserved_stream: ?u32 = null,
    read_buffer: ?[*]u8 = null,
    read_len: usize = 0,
    write_buffer: ?[*]const u8 = null,
    write_len: usize = 0,
};

const BsdLoop = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    identity: u64,
    options: Options,
    sockets: []SocketSlot,
    operations: OperationTable,
    operation_meta: []OperationMeta,
    poller: kqueue.Poller,
    events: []kqueue.Event,
    free_socket: ?u32,
    active_sockets: usize = 0,
    poisoned: bool = false,

    /// Initializes fixed-capacity socket, operation, completion, and event storage.
    /// The allocator must outlive the loop. The initialized value must not be copied.
    pub fn init(allocator: std.mem.Allocator, options: Options) InitError!Self {
        const socket_limit = @min(max_token_part, std.math.maxInt(u32) / 4);
        if (options.max_sockets == 0 or options.max_sockets > socket_limit or
            options.max_operations == 0 or options.max_operations > std.math.maxInt(u32) or
            options.event_batch == 0 or options.event_batch > std.math.maxInt(i32))
        {
            return error.InvalidOptions;
        }
        _ = std.math.mul(usize, options.max_sockets, @sizeOf(SocketSlot)) catch {
            return error.SizeOverflow;
        };
        _ = std.math.mul(usize, options.max_operations, @sizeOf(OperationMeta)) catch {
            return error.SizeOverflow;
        };

        const identity = try instance_id.next();
        const sockets = try allocator.alloc(SocketSlot, options.max_sockets);
        errdefer allocator.free(sockets);
        for (sockets, 0..) |*slot, index| {
            slot.* = .{
                .next_free = if (index + 1 < sockets.len) @intCast(index + 1) else null,
            };
        }

        const operation_meta = try allocator.alloc(OperationMeta, options.max_operations);
        errdefer allocator.free(operation_meta);
        @memset(operation_meta, .{});

        // The poller cannot produce more events than its registration capacity.
        const batch_capacity = @min(options.event_batch, options.max_sockets);
        const events = try allocator.alloc(kqueue.Event, batch_capacity);
        errdefer allocator.free(events);

        var poller = try kqueue.Poller.init(allocator, options.max_sockets);
        errdefer poller.deinit();
        var operations = try OperationTable.init(allocator, options.max_operations);
        errdefer operations.deinit() catch unreachable;

        return .{
            .allocator = allocator,
            .identity = identity,
            .options = options,
            .sockets = sockets,
            .operations = operations,
            .operation_meta = operation_meta,
            .poller = poller,
            .events = events,
            .free_socket = 0,
        };
    }

    /// Rejects destruction while sockets or accepted operations remain outstanding.
    /// Close every listener/stream and release all delivered completions first.
    pub fn deinit(self: *Self) Error!void {
        if (self.identity == 0) {
            return;
        }
        if (self.active_sockets != 0) {
            return error.OpenSockets;
        }
        if (self.operations.hasOutstanding()) {
            return error.OutstandingOperations;
        }

        try self.operations.deinit();
        self.poller.deinit();
        self.allocator.free(self.events);
        self.allocator.free(self.operation_meta);
        self.allocator.free(self.sockets);
        self.events = &.{};
        self.operation_meta = &.{};
        self.sockets = &.{};
        self.identity = 0;
    }

    /// Creates a nonblocking listening socket and claims one bounded socket slot.
    pub fn listen(self: *Self, address: Address, options: ListenOptions) Error!Listener {
        const index = try self.allocateSocket();
        errdefer self.recycleSocket(index);

        const fd = try bsd_tcp.listen(address, options);
        const slot = &self.sockets[index];
        slot.state = .listener;
        slot.fd = fd;
        self.active_sockets += 1;
        return self.handleFor(index);
    }

    /// Returns the bound local address, including the assigned ephemeral port.
    pub fn localAddress(self: *Self, socket: Socket) Error!Address {
        const slot = try self.validateSocket(socket, null);
        return bsd_tcp.localAddress(slot.fd);
    }

    /// Reserves an operation slot and accepted-stream slot before attempting accept.
    /// WouldBlock retains the request and its reserved socket slot until readiness/cancel.
    pub fn submitAccept(
        self: *Self,
        listener: Listener,
        user_data: usize,
    ) Error!OperationId {
        const listener_slot = try self.validateSocket(listener, .listener);
        if (listener_slot.accept_operation != null) {
            return error.OperationPending;
        }
        const id = try self.submitOperation(user_data);
        const reserved_stream = self.allocateSocket() catch |err| {
            try self.rejectOperation(id);
            return err;
        };
        self.setMeta(id, .{
            .id = id,
            .kind = .accept,
            .pending = true,
            .socket_slot = listener.slot,
            .socket_generation = listener.generation,
            .reserved_stream = reserved_stream,
        });

        const accepted = bsd_tcp.accept(listener_slot.fd) catch |err| switch (err) {
            error.WouldBlock => {
                self.sockets[listener.slot].accept_operation = id;
                self.sockets[listener.slot].reserved_stream = reserved_stream;
                self.refreshSocket(listener.slot) catch |refresh_error| {
                    self.sockets[listener.slot].accept_operation = null;
                    self.sockets[listener.slot].reserved_stream = null;
                    self.recycleSocket(reserved_stream);
                    try self.rejectOperation(id);
                    return refresh_error;
                };
                return id;
            },
            else => {
                self.recycleSocket(reserved_stream);
                try self.finishOperation(id, .{ .failure = err });
                return id;
            },
        };

        self.activateAccepted(reserved_stream, accepted.fd);
        try self.finishOperation(id, .{ .accepted = .{
            .stream = self.handleFor(reserved_stream),
            .peer = accepted.peer,
        } });
        return id;
    }

    /// Reserves a private socket until connection completion. The completion's stream
    /// becomes caller-owned only on success; failure/cancellation closes it internally.
    pub fn submitConnect(self: *Self, address: Address, user_data: usize) Error!OperationId {
        const id = try self.submitOperation(user_data);
        const index = self.allocateSocket() catch |err| {
            try self.rejectOperation(id);
            return err;
        };
        var fd = bsd_tcp.createSocket(switch (address) {
            .ip4 => .ip4,
            .ip6 => .ip6,
        }) catch |err| {
            self.recycleSocket(index);
            try self.rejectOperation(id);
            return err;
        };
        const slot = &self.sockets[index];
        slot.state = .connecting;
        slot.fd = fd;
        slot.connect_operation = id;
        self.active_sockets += 1;
        self.setMeta(id, .{
            .id = id,
            .kind = .connect,
            .pending = true,
            .socket_slot = index,
            .socket_generation = slot.generation,
        });
        const status = bsd_tcp.connectStart(fd, address) catch |err| {
            try self.finishConnect(index, .{ .failure = err });
            return id;
        };
        if (status == .connected) {
            try self.finishConnect(index, .{ .connected = self.handleFor(index) });
            return id;
        }
        self.refreshSocket(index) catch |err| {
            slot.connect_operation = null;
            bsd_tcp.close(&fd) catch {};
            self.active_sockets -= 1;
            self.recycleSocket(index);
            try self.rejectOperation(id);
            return err;
        };
        return id;
    }

    /// May overlap owner operations except deinit. Wakeups coalesce and do not
    /// synchronize application command queues; callers must publish those separately.
    pub fn wake(self: *Self) Error!void {
        return self.poller.wake();
    }

    /// Attempts one immediate read. A nonempty buffer remains borrowed through
    /// terminal completion delivery and until release(id), including cancellation.
    pub fn submitRead(
        self: *Self,
        stream: Stream,
        buffer: []u8,
        user_data: usize,
    ) Error!OperationId {
        if (buffer.len == 0) {
            return error.EmptyBuffer;
        }
        const slot = try self.validateSocket(stream, .stream);
        if (slot.read_operation != null) {
            return error.OperationPending;
        }
        const id = try self.submitOperation(user_data);
        self.setMeta(id, .{
            .id = id,
            .kind = .read,
            .pending = true,
            .socket_slot = stream.slot,
            .socket_generation = stream.generation,
            .read_buffer = buffer.ptr,
            .read_len = buffer.len,
        });

        const count = bsd_tcp.recv(slot.fd, buffer) catch |err| switch (err) {
            error.WouldBlock => {
                self.sockets[stream.slot].read_operation = id;
                self.refreshSocket(stream.slot) catch |refresh_error| {
                    self.sockets[stream.slot].read_operation = null;
                    try self.rejectOperation(id);
                    return refresh_error;
                };
                return id;
            },
            else => {
                try self.finishOperation(id, .{ .failure = err });
                return id;
            },
        };
        try self.finishOperation(id, .{ .read = if (count == 0) .eof else .{ .bytes = count } });
        return id;
    }

    /// Attempts one immediate write. A short successful write is terminal and reports
    /// only the transferred prefix; the caller may submit the remaining suffix later.
    /// The byte slice remains borrowed through completion release.
    pub fn submitWrite(
        self: *Self,
        stream: Stream,
        bytes: []const u8,
        user_data: usize,
    ) Error!OperationId {
        if (bytes.len == 0) {
            return error.EmptyBuffer;
        }
        const slot = try self.validateSocket(stream, .stream);
        if (slot.write_operation != null) {
            return error.OperationPending;
        }
        const id = try self.submitOperation(user_data);
        self.setMeta(id, .{
            .id = id,
            .kind = .write,
            .pending = true,
            .socket_slot = stream.slot,
            .socket_generation = stream.generation,
            .write_buffer = bytes.ptr,
            .write_len = bytes.len,
        });

        const count = bsd_tcp.send(slot.fd, bytes) catch |err| switch (err) {
            error.WouldBlock => {
                self.sockets[stream.slot].write_operation = id;
                self.refreshSocket(stream.slot) catch |refresh_error| {
                    self.sockets[stream.slot].write_operation = null;
                    try self.rejectOperation(id);
                    return refresh_error;
                };
                return id;
            },
            else => {
                try self.finishOperation(id, .{ .failure = err });
                return id;
            },
        };
        try self.finishOperation(id, .{ .write = count });
        return id;
    }

    /// Cancels only readiness-waiting operations. Since no kernel operation retains
    /// buffers, cancellation is terminal once interests are removed successfully.
    pub fn cancel(self: *Self, id: OperationId) Error!void {
        const meta = try self.validatePendingMeta(id);
        const socket_index = meta.socket_slot;
        const slot = &self.sockets[socket_index];
        switch (meta.kind) {
            .connect => return self.finishConnect(socket_index, .cancelled),
            .accept => {
                const reserved = meta.reserved_stream orelse return error.InvalidHandle;
                slot.accept_operation = null;
                slot.reserved_stream = null;
                self.refreshSocket(socket_index) catch |err| {
                    slot.accept_operation = id;
                    slot.reserved_stream = reserved;
                    return err;
                };
                self.recycleSocket(reserved);
            },
            .read => {
                slot.read_operation = null;
                self.refreshSocket(socket_index) catch |err| {
                    slot.read_operation = id;
                    return err;
                };
            },
            .write => {
                slot.write_operation = null;
                self.refreshSocket(socket_index) catch |err| {
                    slot.write_operation = id;
                    return err;
                };
            },
            .free => return error.InvalidHandle,
        }
        try self.finishOperation(id, .cancelled);
    }

    /// Closes either a listener or stream. It unregisters first, then completes any
    /// readiness-waiting operations as cancelled before descriptor close and slot reuse.
    pub fn close(self: *Self, socket: Socket) Error!void {
        _ = try self.validateSocket(socket, null);
        const index = socket.slot;
        const slot = &self.sockets[index];
        var first_error: ?Error = null;
        if (slot.registered) {
            self.poller.unregister(slot.fd) catch |err| {
                first_error = err;
                self.poisoned = true;
            };
            slot.registered = false;
        }

        if (slot.accept_operation) |id| {
            const reserved = slot.reserved_stream.?;
            slot.accept_operation = null;
            slot.reserved_stream = null;
            self.recycleSocket(reserved);
            try self.finishOperation(id, .cancelled);
        }
        if (slot.read_operation) |id| {
            slot.read_operation = null;
            try self.finishOperation(id, .cancelled);
        }
        if (slot.write_operation) |id| {
            slot.write_operation = null;
            try self.finishOperation(id, .cancelled);
        }

        bsd_tcp.close(&slot.fd) catch |err| {
            if (first_error == null) {
                first_error = err;
            }
        };
        self.active_sockets -= 1;
        self.recycleSocket(index);
        if (first_error) |err| {
            return err;
        }
    }

    /// Waits for at most one bounded kqueue batch and processes every returned event.
    /// timeout_ns is a poll wait duration, not an operation deadline. If completions
    /// are queued, returns zero so the caller can drain them before polling again.
    pub fn runOnce(self: *Self, timeout_ns: ?u64) Error!usize {
        try self.checkUsable();
        const before = self.operations.counts().completed;
        if (before != 0) {
            return 0;
        }
        const count = try self.poller.poll(timeout_ns, self.events);
        const events = self.events[0..count];
        try self.processEvents(events);
        const after = self.operations.counts().completed;
        return after - before;
    }

    fn processEvents(self: *Self, events: []const kqueue.Event) Error!void {
        var processing_error: ?Error = null;
        for (events) |event| {
            if (event.wakeup) continue;
            const decoded = decodeToken(event.token) orelse continue;
            if (decoded.slot >= self.sockets.len) continue;
            const slot = &self.sockets[decoded.slot];
            if (slot.generation != decoded.generation or
                (slot.state != .listener and slot.state != .connecting and slot.state != .stream) or
                event.fd == null or event.fd.? != slot.fd)
            {
                continue;
            }
            switch (slot.state) {
                .connecting => self.processConnectEvent(decoded.slot, event) catch |err| {
                    if (processing_error == null) processing_error = err;
                },
                .listener => self.processListenerEvent(decoded.slot) catch |err| {
                    if (processing_error == null) processing_error = err;
                },
                .stream => self.processStreamEvent(decoded.slot, event) catch |err| {
                    if (processing_error == null) processing_error = err;
                },
                else => {},
            }
        }
        if (processing_error) |err| return err;
    }

    /// Delivers the next completion without returning capacity. The caller must call
    /// release(completion.id) after consuming result and any borrowed buffers.
    pub fn takeCompleted(self: *Self) Error!?Completion {
        return self.operations.takeCompleted();
    }

    /// Releases operation capacity and ends the buffer-borrow lifetime.
    pub fn release(self: *Self, id: OperationId) Error!void {
        const meta = self.metaFor(id) orelse return error.InvalidHandle;
        if (meta.pending) {
            return error.InvalidHandle;
        }
        self.operations.release(id) catch return error.InvalidHandle;
        self.operation_meta[id.slot] = .{};
    }

    fn submitOperation(self: *Self, user_data: usize) Error!OperationId {
        try self.checkUsable();
        return self.operations.submit(user_data) catch |err| switch (err) {
            error.CapacityExceeded => error.CapacityExceeded,
            error.Closed => error.Closed,
        };
    }

    fn rejectOperation(self: *Self, id: OperationId) Error!void {
        self.operations.rejectSubmission(id) catch return error.InvalidHandle;
        self.operation_meta[id.slot] = .{};
    }

    fn finishOperation(self: *Self, id: OperationId, result: Result) Error!void {
        const meta = self.metaFor(id) orelse return error.InvalidHandle;
        self.operations.complete(id, result) catch return error.InvalidHandle;
        meta.pending = false;
    }

    fn validatePendingMeta(self: *Self, id: OperationId) Error!*OperationMeta {
        const meta = self.metaFor(id) orelse return error.InvalidHandle;
        if (!meta.pending) {
            return error.InvalidHandle;
        }
        if (meta.socket_slot >= self.sockets.len) return error.InvalidHandle;
        const slot = &self.sockets[meta.socket_slot];
        if (slot.generation != meta.socket_generation or
            (slot.state != .listener and slot.state != .stream and slot.state != .connecting))
        {
            return error.InvalidHandle;
        }
        return meta;
    }

    fn metaFor(self: *Self, id: OperationId) ?*OperationMeta {
        if (id.slot >= self.operation_meta.len) {
            return null;
        }
        const meta = &self.operation_meta[id.slot];
        if (meta.id == null or !std.meta.eql(meta.id.?, id)) {
            return null;
        }
        return meta;
    }

    fn setMeta(self: *Self, id: OperationId, meta: OperationMeta) void {
        self.operation_meta[id.slot] = meta;
    }

    fn allocateSocket(self: *Self) Error!u32 {
        try self.checkUsable();
        const index = self.free_socket orelse return error.CapacityExceeded;
        const slot = &self.sockets[index];
        self.free_socket = slot.next_free;
        slot.* = .{ .state = .reserved, .generation = slot.generation };
        return index;
    }

    fn recycleSocket(self: *Self, index: u32) void {
        const slot = &self.sockets[index];
        if (slot.generation == max_token_part) {
            slot.* = .{ .state = .retired, .generation = slot.generation };
            return;
        }
        const generation = slot.generation + 1;
        slot.* = .{
            .state = .free,
            .generation = generation,
            .next_free = self.free_socket,
        };
        self.free_socket = index;
    }

    fn activateAccepted(self: *Self, index: u32, fd: i32) void {
        const slot = &self.sockets[index];
        slot.state = .stream;
        slot.fd = fd;
        self.active_sockets += 1;
    }

    fn handleFor(self: *const Self, index: u32) Socket {
        return .{
            .instance = self.identity,
            .slot = index,
            .generation = self.sockets[index].generation,
        };
    }

    fn validateSocket(
        self: *Self,
        socket: Socket,
        expected: ?SocketState,
    ) Error!*SocketSlot {
        if (socket.instance != self.identity or socket.slot >= self.sockets.len) {
            return error.InvalidHandle;
        }
        const slot = &self.sockets[socket.slot];
        if (slot.generation != socket.generation or
            (slot.state != .listener and slot.state != .stream) or
            (expected != null and slot.state != expected.?))
        {
            return error.InvalidHandle;
        }
        return slot;
    }

    fn refreshSocket(self: *Self, index: u32) kqueue.Error!void {
        // A rollback failure leaves the poller unusable. Retain close/drain/release
        // for cleanup, but never permit further submissions against uncertain filters.
        self.updateSocketInterest(index) catch |err| {
            if (err == error.Poisoned) self.poisoned = true;
            return err;
        };
    }

    fn updateSocketInterest(self: *Self, index: u32) kqueue.Error!void {
        const slot = &self.sockets[index];
        var interest: kqueue.Interest = .{};
        if (slot.state == .listener) {
            interest.readable = slot.accept_operation != null;
        } else if (slot.state == .connecting) {
            interest.writable = slot.connect_operation != null;
        } else {
            interest.readable = slot.read_operation != null;
            interest.writable = slot.write_operation != null;
        }
        const has_interest = interest.readable or interest.writable;
        if (has_interest) {
            const token = encodeToken(index, slot.generation);
            if (slot.registered) {
                try self.poller.modify(slot.fd, token, interest);
            } else {
                try self.poller.register(slot.fd, token, interest);
                slot.registered = true;
            }
        } else if (slot.registered) {
            try self.poller.unregister(slot.fd);
            slot.registered = false;
        }
    }

    fn processListenerEvent(self: *Self, index: u32) Error!void {
        const listener = &self.sockets[index];
        const id = listener.accept_operation orelse {
            try self.refreshSocket(index);
            return;
        };
        const reserved = listener.reserved_stream orelse return error.InvalidHandle;
        const accepted = bsd_tcp.accept(listener.fd) catch |err| switch (err) {
            error.WouldBlock => return,
            else => {
                listener.accept_operation = null;
                listener.reserved_stream = null;
                self.recycleSocket(reserved);
                try self.finishOperation(id, .{ .failure = err });
                try self.refreshSocket(index);
                return;
            },
        };

        listener.accept_operation = null;
        listener.reserved_stream = null;
        self.activateAccepted(reserved, accepted.fd);
        try self.finishOperation(id, .{ .accepted = .{
            .stream = self.handleFor(reserved),
            .peer = accepted.peer,
        } });
        try self.refreshSocket(index);
    }

    fn checkUsable(self: *const Self) Error!void {
        if (self.identity == 0) return error.Closed;
        if (self.poisoned) return error.Poisoned;
    }

    fn processConnectEvent(self: *Self, index: u32, event: kqueue.Event) Error!void {
        if (!event.writable and !event.eof and event.os_error == null) return;
        const slot = &self.sockets[index];
        const pending_error = bsd_tcp.pendingError(slot.fd) catch |err| {
            return self.finishConnect(index, .{ .failure = err });
        };
        if (pending_error) |err| return self.finishConnect(index, .{ .failure = err });
        if (event.os_error) |code| {
            return self.finishConnect(index, .{ .failure = bsd_tcp.errorFromCode(code) });
        }
        return self.finishConnect(index, .{ .connected = self.handleFor(index) });
    }

    fn finishConnect(self: *Self, index: u32, result: Result) Error!void {
        const slot = &self.sockets[index];
        const id = slot.connect_operation orelse return error.InvalidHandle;
        var unregister_error: ?Error = null;
        if (slot.registered) {
            self.poller.unregister(slot.fd) catch |err| {
                unregister_error = err;
                self.poisoned = true;
            };
            slot.registered = false;
        }
        slot.connect_operation = null;
        if (result == .connected and unregister_error == null) {
            slot.state = .stream;
            try self.finishOperation(id, result);
        } else {
            // The operation's only socket owner is still the loop on every failure.
            bsd_tcp.close(&slot.fd) catch {};
            self.active_sockets -= 1;
            self.recycleSocket(index);
            try self.finishOperation(id, if (unregister_error != null)
                .{ .failure = error.Unexpected }
            else
                result);
        }
        if (unregister_error) |err| return err;
    }

    fn processStreamEvent(self: *Self, index: u32, event: kqueue.Event) Error!void {
        const slot = &self.sockets[index];
        var changed = false;
        if (slot.read_operation) |id| {
            if (event.readable or event.eof or event.os_error != null) {
                const meta = self.metaFor(id) orelse return error.InvalidHandle;
                if (bsd_tcp.recv(slot.fd, meta.read_buffer.?[0..meta.read_len])) |count| {
                    slot.read_operation = null;
                    const result: Result = if (count != 0)
                        .{ .read = .{ .bytes = count } }
                    else if (event.os_error) |code|
                        .{ .failure = bsd_tcp.errorFromCode(code) }
                    else
                        .{ .read = .eof };
                    try self.finishOperation(id, result);
                    changed = true;
                } else |err| switch (err) {
                    error.WouldBlock => {
                        if (event.eof and event.readable and event.os_error == null) {
                            slot.read_operation = null;
                            try self.finishOperation(id, .{ .read = .eof });
                            changed = true;
                        }
                    },
                    else => {
                        slot.read_operation = null;
                        try self.finishOperation(id, .{ .failure = err });
                        changed = true;
                    },
                }
            }
        }
        if (slot.write_operation) |id| {
            if (event.writable or event.os_error != null) {
                const meta = self.metaFor(id) orelse return error.InvalidHandle;
                if (bsd_tcp.send(slot.fd, meta.write_buffer.?[0..meta.write_len])) |count| {
                    slot.write_operation = null;
                    try self.finishOperation(id, .{ .write = count });
                    changed = true;
                } else |err| switch (err) {
                    error.WouldBlock => {
                        if (event.eof and event.writable and event.os_error == null) {
                            slot.write_operation = null;
                            try self.finishOperation(id, .{ .failure = error.BrokenPipe });
                            changed = true;
                        }
                    },
                    else => {
                        slot.write_operation = null;
                        try self.finishOperation(id, .{ .failure = err });
                        changed = true;
                    },
                }
            }
        }
        if (event.os_error) |code| {
            // EV_EOF carries its own errno even if SO_ERROR was already consumed.
            const err = bsd_tcp.errorFromCode(code);
            if (slot.read_operation) |id| {
                slot.read_operation = null;
                try self.finishOperation(id, .{ .failure = err });
            }
            if (slot.write_operation) |id| {
                slot.write_operation = null;
                try self.finishOperation(id, .{ .failure = err });
            }
            changed = true;
        }
        if (changed) try self.refreshSocket(index);
    }
};

const DecodedToken = struct { slot: u32, generation: u32 };

const token_shift = @bitSizeOf(usize) / 2;
const max_token_part: u32 = @intCast(std.math.maxInt(usize) >> token_shift);

fn encodeToken(slot: u32, generation: u32) usize {
    return (@as(usize, generation) << token_shift) | (@as(usize, slot) + 1);
}

fn decodeToken(token: usize) ?DecodedToken {
    const encoded_slot: u32 = @intCast(token & max_token_part);
    const generation: u32 = @intCast(token >> token_shift);
    if (encoded_slot == 0 or generation == 0) return null;
    return .{ .slot = encoded_slot - 1, .generation = generation };
}

test "unsupported BSD loop preserves every callable method" {
    if (comptime is_supported) return error.SkipZigTest;
    try std.testing.expectError(error.Unsupported, Loop.init(std.testing.allocator, .{}));
    var loop: Loop = .{};
    const address: Address = .{ .ip4 = .loopback(0) };
    const socket: Socket = .{ .instance = 0, .slot = 0, .generation = 0 };
    const id: OperationId = .{ .instance = 0, .slot = 0, .generation = 0 };
    var buffer: [1]u8 = undefined;
    try std.testing.expectError(error.Unsupported, loop.listen(address, .{}));
    try std.testing.expectError(error.Unsupported, loop.localAddress(socket));
    try std.testing.expectError(error.Unsupported, loop.submitConnect(address, 0));
    try std.testing.expectError(error.Unsupported, loop.submitAccept(socket, 0));
    try std.testing.expectError(error.Unsupported, loop.submitRead(socket, &buffer, 0));
    try std.testing.expectError(error.Unsupported, loop.submitWrite(socket, "x", 0));
    try std.testing.expectError(error.Unsupported, loop.cancel(id));
    try std.testing.expectError(error.Unsupported, loop.close(socket));
    try std.testing.expectError(error.Unsupported, loop.wake());
    try std.testing.expectError(error.Unsupported, loop.runOnce(0));
    try std.testing.expectError(error.Unsupported, loop.takeCompleted());
    try std.testing.expectError(error.Unsupported, loop.release(id));
    try std.testing.expectError(error.Unsupported, loop.deinit());
}

fn nextTestCompletion(loop: *Loop) !Completion {
    for (0..16) |_| {
        if (try loop.takeCompleted()) |completion| return completion;
        _ = try loop.runOnce(100_000_000);
    }
    return error.MissingCompletion;
}

// Failure cleanup runs before deinit so resource assertions cannot hide the test's
// original error. Successful tests must still close and release everything explicitly.
fn cleanupFailedTestLoop(loop: *Loop) void {
    if (comptime !is_supported) return;
    for (loop.sockets, 0..) |slot, index| {
        switch (slot.state) {
            .connecting => loop.cancel(slot.connect_operation.?) catch {},
            .listener, .stream => loop.close(loop.handleFor(@intCast(index))) catch {},
            else => {},
        }
    }
    while (loop.takeCompleted() catch null) |completion| {
        loop.release(completion.id) catch {};
    }
    for (loop.operation_meta) |meta| {
        if (meta.id) |id| {
            if (!meta.pending) loop.release(id) catch {};
        }
    }
}

const TestPair = struct { listener: Listener, client: Stream, server: Stream };

fn testPair(loop: *Loop) !TestPair {
    const listener = try loop.listen(.{ .ip4 = .loopback(0) }, .{ .reuse_address = false });
    const accept_id = try loop.submitAccept(listener, 11);
    const connect_id = try loop.submitConnect(try loop.localAddress(listener), 12);
    var client: ?Stream = null;
    var server: ?Stream = null;
    for (0..2) |_| {
        const completion = try nextTestCompletion(loop);
        switch (completion.result) {
            .accepted => |accepted| {
                try std.testing.expectEqual(accept_id, completion.id);
                try std.testing.expectEqual(@as(usize, 11), completion.user_data);
                server = accepted.stream;
            },
            .connected => |connected| {
                try std.testing.expectEqual(connect_id, completion.id);
                try std.testing.expectEqual(@as(usize, 12), completion.user_data);
                client = connected;
            },
            else => return error.UnexpectedResult,
        }
        try loop.release(completion.id);
    }
    return .{ .listener = listener, .client = client.?, .server = server.? };
}

test "BSD active connect accepts and transfers bytes before EOF in bounded batches" {
    if (comptime !is_supported) return error.SkipZigTest;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var loop = try Loop.init(failing.allocator(), .{
        .max_sockets = 6,
        .max_operations = 8,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;
    // Exercise connect, registration changes, I/O, close, and completion release
    // while every further user-space allocation and resize is rejected.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    const pair = try testPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.server) catch unreachable;
    var client_open = true;
    defer if (client_open) loop.close(pair.client) catch unreachable;

    var buffer: [3]u8 = undefined;
    const read_id = try loop.submitRead(pair.server, &buffer, 21);
    const write_id = try loop.submitWrite(pair.client, "abcdef", 22);
    const written = try nextTestCompletion(&loop);
    try std.testing.expectEqual(write_id, written.id);
    try std.testing.expectEqual(@as(usize, 6), written.result.write);
    try loop.release(written.id);
    try loop.close(pair.client);
    client_open = false;

    const first = try nextTestCompletion(&loop);
    try std.testing.expectEqual(read_id, first.id);
    try std.testing.expectEqual(@as(usize, 3), first.result.read.bytes);
    try std.testing.expectEqualStrings("abc", &buffer);
    try loop.release(first.id);
    _ = try loop.submitRead(pair.server, &buffer, 23);
    const second = try nextTestCompletion(&loop);
    try std.testing.expectEqual(@as(usize, 3), second.result.read.bytes);
    try std.testing.expectEqualStrings("def", &buffer);
    try loop.release(second.id);
    _ = try loop.submitRead(pair.server, &buffer, 24);
    const eof = try nextTestCompletion(&loop);
    try std.testing.expect(eof.result.read == .eof);
    try loop.release(eof.id);

    // A queued wake must return control even without socket work.
    try loop.wake();
    try std.testing.expectEqual(@as(usize, 0), try loop.runOnce(0));
}

test "BSD cancellation and close retain completions until release" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 6,
        .max_operations = 2,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;
    const pair = try testPair(&loop);
    var buffer: [8]u8 = undefined;
    const read_id = try loop.submitRead(pair.server, &buffer, 31);
    try std.testing.expectError(error.OperationPending, loop.submitRead(pair.server, &buffer, 0));
    try std.testing.expectError(error.InvalidHandle, loop.release(read_id));
    try std.testing.expectError(error.OpenSockets, loop.deinit());
    try loop.cancel(read_id);
    try std.testing.expectError(error.InvalidHandle, loop.cancel(read_id));
    const cancelled = try nextTestCompletion(&loop);
    try std.testing.expectEqual(read_id, cancelled.id);
    try std.testing.expect(cancelled.result == .cancelled);

    const accept_id = try loop.submitAccept(pair.listener, 32);
    try loop.close(pair.listener);
    try loop.close(pair.client);
    try loop.close(pair.server);
    try std.testing.expectError(error.OutstandingOperations, loop.deinit());
    const closed = try nextTestCompletion(&loop);
    try std.testing.expectEqual(accept_id, closed.id);
    try std.testing.expect(closed.result == .cancelled);
    try loop.release(cancelled.id);
    try loop.release(closed.id);
    try std.testing.expectError(error.InvalidHandle, loop.release(closed.id));
}

test "BSD registration capacity follows socket capacity rather than batch size" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 4,
        .max_operations = 2,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;
    const first = try loop.listen(.{ .ip4 = .loopback(0) }, .{});
    const second = try loop.listen(.{ .ip4 = .loopback(0) }, .{});
    const first_id = try loop.submitAccept(first, 1);
    const second_id = try loop.submitAccept(second, 2);
    try std.testing.expectError(error.CapacityExceeded, loop.listen(.{ .ip4 = .loopback(0) }, .{}));
    try loop.cancel(first_id);
    try loop.cancel(second_id);
    for (0..2) |_| {
        const completion = try nextTestCompletion(&loop);
        try std.testing.expect(completion.result == .cancelled);
        try loop.release(completion.id);
    }
    try loop.close(first);
    const replacement = try loop.listen(.{ .ip4 = .loopback(0) }, .{});
    try std.testing.expectEqual(first.slot, replacement.slot);
    try std.testing.expect(first.generation != replacement.generation);
    try std.testing.expectError(error.InvalidHandle, loop.close(first));
    try std.testing.expectError(error.InvalidHandle, loop.localAddress(first));
    try std.testing.expectError(error.InvalidHandle, loop.submitAccept(first, 0));
    try loop.close(replacement);
    try loop.close(second);
}

test "BSD failed connect and pending connect cancellation recycle private sockets" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 2,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;
    errdefer cleanupFailedTestLoop(&loop);
    const listener = try loop.listen(.{ .ip4 = .loopback(0) }, .{});
    const address = try loop.localAddress(listener);
    // A loopback connect commonly stays pending until writable readiness. Immediate
    // success is also legal, so consume either terminal outcome without timing guesses.
    const id = try loop.submitConnect(address, 41);
    loop.cancel(id) catch |err| switch (err) {
        error.InvalidHandle => {},
        else => return err,
    };
    const completion = try nextTestCompletion(&loop);
    try std.testing.expectEqual(id, completion.id);
    switch (completion.result) {
        .cancelled => {},
        .connected => |stream| try loop.close(stream),
        else => return error.UnexpectedResult,
    }
    try loop.release(completion.id);
    try loop.close(listener);

    // An established connection reserves the port without a listening PCB. Darwin
    // drops SYNs for bound, unconnected sockets instead of refusing them. Keeping
    // both connected endpoints alive also prevents an ephemeral-port reuse race.
    var fixture = try Loop.init(std.testing.allocator, .{
        .max_sockets = 3,
        .max_operations = 2,
        .event_batch = 1,
    });
    defer fixture.deinit() catch unreachable;
    errdefer cleanupFailedTestLoop(&fixture);
    const pair = try testPair(&fixture);
    defer fixture.close(pair.client) catch unreachable;
    defer fixture.close(pair.server) catch unreachable;
    const refused_address = try fixture.localAddress(pair.listener);
    try fixture.close(pair.listener);

    var probe = try bsd_tcp.createSocket(.ip4);
    defer bsd_tcp.close(&probe) catch unreachable;
    try std.testing.expectError(error.AddressInUse, bsd_tcp.bind(probe, refused_address));

    for (0..4) |attempt| {
        const user_data = 42 + attempt;
        const failed_id = try loop.submitConnect(refused_address, user_data);
        const failed = try nextTestCompletion(&loop);
        try std.testing.expectEqual(failed_id, failed.id);
        try std.testing.expectEqual(user_data, failed.user_data);
        switch (failed.result) {
            .failure => |err| try std.testing.expectEqual(error.ConnectionRefused, err),
            else => return error.UnexpectedResult,
        }
        try std.testing.expectError(error.InvalidHandle, loop.cancel(failed.id));
        try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(address, 0));

        // Failure returns socket capacity before the operation completion is released.
        const first = try loop.listen(.{ .ip4 = .loopback(0) }, .{});
        const second = try loop.listen(.{ .ip4 = .loopback(0) }, .{});
        try loop.close(first);
        try loop.close(second);
        try loop.release(failed.id);
        try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    }
}

test "BSD stale readiness cannot complete an operation on a recycled socket slot" {
    if (comptime !is_supported) return error.SkipZigTest;
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 4,
        .max_operations = 2,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;
    const pair = try testPair(&loop);
    defer loop.close(pair.listener) catch unreachable;
    defer loop.close(pair.client) catch unreachable;
    const stale_event: kqueue.Event = .{
        .token = encodeToken(pair.server.slot, pair.server.generation),
        .fd = loop.sockets[pair.server.slot].fd,
        .readable = true,
        .eof = true,
    };
    try loop.close(pair.server);
    const replacement = try loop.listen(.{ .ip4 = .loopback(0) }, .{});
    defer loop.close(replacement) catch unreachable;
    const pending_id = try loop.submitAccept(replacement, 51);
    try std.testing.expectEqual(pair.server.slot, replacement.slot);
    try loop.processEvents(&.{stale_event});
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try loop.cancel(pending_id);
    const cancelled = try nextTestCompletion(&loop);
    try std.testing.expectEqual(pending_id, cancelled.id);
    try std.testing.expect(cancelled.result == .cancelled);
    try loop.release(cancelled.id);
}

fn exerciseBsdInit(allocator: std.mem.Allocator) !void {
    var loop = try Loop.init(allocator, .{
        .max_sockets = 4,
        .max_operations = 4,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;
    try loop.wake();
    _ = try loop.runOnce(0);
}

test "BSD loop initialization rolls back every allocation failure" {
    if (comptime !is_supported) return error.SkipZigTest;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseBsdInit, .{});
}
