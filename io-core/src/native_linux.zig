//! Bounded, single-owner Linux TCP readiness loop.
//!
//! The Linux implementation uses nonblocking sockets and epoll. Except for wake(),
//! calls are serialized by one owner; the loop starts no threads. Other targets expose
//! the same API and return Unsupported.
//!
//! Read and write slices are borrowed until their completion is released, even after
//! the completion has been delivered. Cancellation is terminal immediately because
//! all socket syscalls are synchronous and the loop is single-owner; it never cancels
//! an in-flight kernel operation. Deadlines, DNS, UDP, worker scheduling, and TLS are
//! not implemented here. Close sockets explicitly and release every completion before
//! deinit. Do not copy an initialized loop.

const std = @import("std");
const builtin = @import("builtin");
const instance_id = @import("instance_id.zig");
const operation = @import("operation.zig");
const linux_tcp = @import("backends/linux_tcp.zig");
const epoll = @import("backends/epoll.zig");
const linux_abi = @import("backends/linux_abi.zig");

pub const is_supported = builtin.os.tag == .linux;
pub const Address = linux_tcp.Address;
pub const ListenOptions = linux_tcp.ListenOptions;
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
    failure: linux_tcp.Error,
};

const OperationTable = operation.OperationTable(Result);
pub const OperationId = operation.Id;
pub const Completion = OperationTable.Completion;

pub const Options = struct {
    max_sockets: usize = 1024,
    max_operations: usize = 4096,
    event_batch: usize = 128,
};

pub const Error = linux_tcp.Error || epoll.Error || error{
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
    OperationTable.InitError || epoll.InitError;
pub const Loop = if (is_supported) LinuxLoop else UnsupportedLoop;

/// The non-Linux type preserves the public method surface without importing native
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

const SocketState = enum { free, reserved, connecting, listener, stream, retired };
const OperationKind = enum { free, accept, connect, read, write };

const SocketSlot = struct {
    state: SocketState = .free,
    generation: u32 = 1,
    next_free: ?u32 = null,
    fd: i32 = linux_tcp.invalid_fd,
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

const LinuxLoop = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    identity: u64,
    options: Options,
    sockets: []SocketSlot,
    operations: OperationTable,
    operation_meta: []OperationMeta,
    poller: epoll.Poller,
    events: []epoll.Event,
    free_socket: ?u32,
    active_sockets: usize = 0,

    /// Initializes fixed-capacity socket, operation, completion, and event storage.
    /// The allocator must outlive the loop. The initialized value must not be copied.
    pub fn init(allocator: std.mem.Allocator, options: Options) InitError!Self {
        if (options.max_sockets == 0 or options.max_sockets > std.math.maxInt(u32) - 1 or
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

        const events = try allocator.alloc(epoll.Event, options.event_batch);
        errdefer allocator.free(events);

        var poller = try epoll.Poller.init(allocator, options.event_batch);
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

        const fd = try linux_tcp.listen(address, options);
        const slot = &self.sockets[index];
        slot.state = .listener;
        slot.fd = fd;
        self.active_sockets += 1;
        return self.handleFor(index);
    }

    /// Returns the bound local address, including the assigned ephemeral port.
    pub fn localAddress(self: *Self, socket: Socket) Error!Address {
        const slot = try self.validateSocket(socket, null);
        return linux_tcp.localAddress(slot.fd);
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

        const accepted = linux_tcp.accept(listener_slot.fd) catch |err| switch (err) {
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

    /// Reserves bounded socket and operation capacity before creating a descriptor.
    /// The loop owns the connecting socket until .connected transfers the stream to
    /// the caller. Failure/cancellation closes it; successful streams must be closed
    /// explicitly even when their operation completion has not yet been released.
    pub fn submitConnect(self: *Self, address: Address, user_data: usize) Error!OperationId {
        const id = try self.submitOperation(user_data);
        const index = self.allocateSocket() catch |err| {
            try self.rejectOperation(id);
            return err;
        };
        const fd = linux_tcp.createSocket(switch (address) {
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

        const status = linux_tcp.connectStart(fd, address) catch |err| {
            try self.finishConnect(index, .{ .failure = err });
            return id;
        };
        if (status == .connected) {
            try self.finishConnect(index, .{ .connected = self.handleFor(index) });
        } else {
            self.refreshSocket(index) catch |err| {
                // Registration rejected submission: no completion may escape.
                linux_tcp.close(&slot.fd) catch {};
                self.active_sockets -= 1;
                self.recycleSocket(index);
                try self.rejectOperation(id);
                return err;
            };
        }
        return id;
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

        const count = linux_tcp.recv(slot.fd, buffer) catch |err| switch (err) {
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

        const count = linux_tcp.send(slot.fd, bytes) catch |err| switch (err) {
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
            .connect => return self.finishConnect(socket_index, .cancelled),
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
        const slot = try self.validateSocket(socket, null);
        const index = socket.slot;
        var first_error: ?Error = null;
        if (slot.registered) {
            self.poller.unregister(slot.fd) catch |err| {
                first_error = err;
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

        linux_tcp.close(&slot.fd) catch |err| {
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

    /// Safe from other threads while the loop remains alive. Queue synchronized
    /// commands before waking, and join all wake callers before deinit().
    pub fn wake(self: *Self) Error!void {
        try self.poller.wake();
    }

    /// Waits for at most one bounded epoll batch and processes every returned event.
    /// timeout_ns is a poll wait duration, not an operation deadline. If completions
    /// are queued, returns zero so the caller can drain them before polling again.
    pub fn runOnce(self: *Self, timeout_ns: ?u64) Error!usize {
        const before = self.operations.counts().completed;
        if (before != 0) {
            return 0;
        }
        const events = try self.poller.poll(timeout_ns, self.events);
        var processing_error: ?Error = null;
        for (events) |event| {
            if (event.wakeup) {
                continue;
            }
            const decoded = decodeToken(event.token) orelse continue;
            if (decoded.slot >= self.sockets.len) {
                continue;
            }
            const slot = &self.sockets[decoded.slot];
            if (slot.generation != decoded.generation or
                (slot.state != .listener and slot.state != .stream and slot.state != .connecting))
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
        if (processing_error) |err| {
            return err;
        }
        const after = self.operations.counts().completed;
        return after - before;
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
        const slot = self.validateSocket(
            .{
                .instance = self.identity,
                .slot = meta.socket_slot,
                .generation = meta.socket_generation,
            },
            if (meta.kind == .connect) .connecting else null,
        ) catch return error.InvalidHandle;
        _ = slot;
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
            (slot.state != .listener and slot.state != .stream and
                !(slot.state == .connecting and expected == .connecting)) or
            (expected != null and slot.state != expected.?))
        {
            return error.InvalidHandle;
        }
        return slot;
    }

    fn refreshSocket(self: *Self, index: u32) epoll.Error!void {
        const slot = &self.sockets[index];
        var interest: epoll.Interest = .{ .edge_triggered = slot.state != .listener };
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

    fn processConnectEvent(self: *Self, index: u32, event: epoll.Event) Error!void {
        if (!event.writable and !event.failed and !event.hangup and !event.read_closed) {
            return;
        }
        const pending_error = linux_tcp.pendingError(self.sockets[index].fd) catch |err| {
            try self.finishConnect(index, .{ .failure = err });
            return;
        };
        if (pending_error) |err| {
            try self.finishConnect(index, .{ .failure = err });
        } else {
            try self.finishConnect(index, .{ .connected = self.handleFor(index) });
        }
    }

    fn finishConnect(self: *Self, index: u32, result: Result) Error!void {
        const slot = &self.sockets[index];
        const id = slot.connect_operation orelse return error.InvalidHandle;
        var terminal_result = result;
        var first_error: ?Error = null;
        // Even a failed unregister must retire internal ownership: close removes the
        // kernel registration, and generation validation rejects any returned event.
        if (slot.registered) {
            self.poller.unregister(slot.fd) catch |err| {
                first_error = err;
                if (terminal_result == .connected) {
                    terminal_result = .{ .failure = error.Unexpected };
                }
            };
            slot.registered = false;
        }
        slot.connect_operation = null;
        if (terminal_result == .connected) {
            slot.state = .stream;
        } else {
            // Linux consumes close even on EINTR; cleanup must still recycle capacity
            // and publish the original terminal result exactly once.
            linux_tcp.close(&slot.fd) catch {};
            self.active_sockets -= 1;
            self.recycleSocket(index);
        }
        try self.finishOperation(id, terminal_result);
        if (first_error) |err| {
            return err;
        }
    }

    fn processListenerEvent(self: *Self, index: u32) Error!void {
        const listener = &self.sockets[index];
        const id = listener.accept_operation orelse {
            try self.refreshSocket(index);
            return;
        };
        const reserved = listener.reserved_stream orelse return error.InvalidHandle;
        const accepted = linux_tcp.accept(listener.fd) catch |err| switch (err) {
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

    fn processStreamEvent(self: *Self, index: u32, event: epoll.Event) Error!void {
        const slot = &self.sockets[index];
        var changed = false;

        if (slot.read_operation) |id| {
            if (event.readable or event.read_closed or event.hangup or event.failed) {
                const meta = self.metaFor(id) orelse return error.InvalidHandle;
                const buffer = meta.read_buffer.?[0..meta.read_len];
                if (linux_tcp.recv(slot.fd, buffer)) |count| {
                    slot.read_operation = null;
                    try self.finishOperation(id, .{ .read = if (count == 0)
                        .eof
                    else
                        .{ .bytes = count } });
                    changed = true;
                } else |err| {
                    switch (err) {
                        error.WouldBlock => {
                            if (event.hangup or event.read_closed) {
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
        }

        if (slot.write_operation) |id| {
            if (event.writable or event.hangup or event.failed) {
                const meta = self.metaFor(id) orelse return error.InvalidHandle;
                const bytes = meta.write_buffer.?[0..meta.write_len];
                if (linux_tcp.send(slot.fd, bytes)) |count| {
                    slot.write_operation = null;
                    try self.finishOperation(id, .{ .write = count });
                    changed = true;
                } else |err| {
                    switch (err) {
                        error.WouldBlock => {
                            if (event.hangup) {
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
        }

        if (event.failed) {
            const pending_error = linux_tcp.pendingError(slot.fd) catch |err| {
                try self.failRemaining(slot, err);
                changed = true;
                return self.refreshIfChanged(index, changed);
            };
            if (pending_error) |err| {
                try self.failRemaining(slot, err);
                changed = true;
            }
        }

        if (changed) {
            try self.refreshSocket(index);
        }
    }

    fn refreshIfChanged(self: *Self, index: u32, changed: bool) Error!void {
        if (changed) {
            try self.refreshSocket(index);
        }
    }

    fn failRemaining(self: *Self, slot: *SocketSlot, err: linux_tcp.Error) Error!void {
        if (slot.read_operation) |id| {
            slot.read_operation = null;
            try self.finishOperation(id, .{ .failure = err });
        }
        if (slot.write_operation) |id| {
            slot.write_operation = null;
            try self.finishOperation(id, .{ .failure = err });
        }
    }
};

const DecodedToken = struct { slot: u32, generation: u32 };

fn encodeToken(slot: u32, generation: u32) u64 {
    return (@as(u64, generation) << 32) | (@as(u64, slot) + 1);
}

fn decodeToken(token: u64) ?DecodedToken {
    const encoded_slot: u32 = @truncate(token);
    if (encoded_slot == 0) {
        return null;
    }
    const generation: u32 = @truncate(token >> 32);
    if (generation == 0) {
        return null;
    }
    return .{ .slot = encoded_slot - 1, .generation = generation };
}

test "unsupported targets expose the loop API and reject initialization" {
    if (comptime is_supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectError(error.Unsupported, Loop.init(std.testing.allocator, .{}));
    var loop: Loop = .{};
    const address = try linux_tcp.parseAddress("127.0.0.1", 1);
    try std.testing.expectError(error.Unsupported, loop.submitConnect(address, 0));
    try std.testing.expectError(error.Unsupported, loop.wake());
}

test "Linux loop accepts a connection and completes borrowed reads" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 4,
        .max_operations = 4,
        .event_batch = 4,
    });
    defer loop.deinit() catch unreachable;

    const address: Address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    const listener = try loop.listen(address, .{});
    defer loop.close(listener) catch unreachable;
    const bound = try loop.localAddress(listener);

    const accept_id = try loop.submitAccept(listener, 71);
    const client = try connectLoopback(bound);
    defer closeTestFd(client);

    _ = try loop.runOnce(1_000_000_000);
    const accepted = (try loop.takeCompleted()).?;
    try std.testing.expectEqual(accept_id, accepted.id);
    try std.testing.expectEqual(@as(usize, 71), accepted.user_data);
    const stream = switch (accepted.result) {
        .accepted => |value| value.stream,
        else => return error.UnexpectedResult,
    };
    try loop.release(accepted.id);
    defer loop.close(stream) catch unreachable;

    var read_buffer: [32]u8 = undefined;
    const read_id = try loop.submitRead(stream, &read_buffer, 72);
    const payload = "mox-loopback";
    const write_result = linux_abi.write(client, payload);
    try std.testing.expectEqual(@as(i32, 0), linux_abi.errno(write_result));
    _ = try loop.runOnce(1_000_000_000);

    const read_completion = (try loop.takeCompleted()).?;
    try std.testing.expectEqual(read_id, read_completion.id);
    try std.testing.expectEqual(@as(usize, 72), read_completion.user_data);
    switch (read_completion.result) {
        .read => |read_result| switch (read_result) {
            .bytes => |count| {
                try std.testing.expectEqual(payload.len, count);
                try std.testing.expectEqualStrings(payload, read_buffer[0..count]);
            },
            .eof => return error.UnexpectedEof,
        },
        else => return error.UnexpectedResult,
    }
    try loop.release(read_completion.id);
    const response = "native-loop-response";
    const write_id = try loop.submitWrite(stream, response, 73);
    var maybe_write = try loop.takeCompleted();
    if (maybe_write == null) {
        _ = try loop.runOnce(1_000_000_000);
        maybe_write = try loop.takeCompleted();
    }
    const write_completion = maybe_write orelse return error.MissingWriteCompletion;
    try std.testing.expectEqual(write_id, write_completion.id);
    try std.testing.expectEqual(@as(usize, 73), write_completion.user_data);
    switch (write_completion.result) {
        .write => |count| try std.testing.expectEqual(response.len, count),
        else => return error.UnexpectedResult,
    }
    try loop.release(write_completion.id);
    var response_buffer: [32]u8 = undefined;
    const response_count = linux_abi.read(client, response_buffer[0..response.len]);
    try std.testing.expectEqual(@as(i32, 0), linux_abi.errno(response_count));
    try std.testing.expectEqual(response.len, @as(usize, @intCast(response_count)));
    try std.testing.expectEqualStrings(response, response_buffer[0..response.len]);
}

test "Linux cancellation retains borrowed memory until completion release" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 4,
        .max_operations = 2,
        .event_batch = 2,
    });
    defer loop.deinit() catch unreachable;

    const address: Address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    const listener = try loop.listen(address, .{});
    var listener_open = true;
    defer if (listener_open) loop.close(listener) catch unreachable;
    const accept_id = try loop.submitAccept(listener, 0);
    const client = try connectLoopback(try loop.localAddress(listener));
    defer closeTestFd(client);
    _ = try loop.runOnce(1_000_000_000);
    const accepted = (try loop.takeCompleted()).?;
    const stream = accepted.result.accepted.stream;
    var stream_open = true;
    defer if (stream_open) loop.close(stream) catch unreachable;
    try loop.release(accept_id);

    var read_buffer: [8]u8 = undefined;
    const read_id = try loop.submitRead(stream, &read_buffer, 0);
    try std.testing.expectError(error.OpenSockets, loop.deinit());
    try loop.cancel(read_id);
    const cancelled = (try loop.takeCompleted()).?;
    try std.testing.expectEqual(read_id, cancelled.id);
    try std.testing.expect(cancelled.result == .cancelled);
    try std.testing.expectError(error.InvalidHandle, loop.release(.{
        .instance = 0,
        .slot = 0,
        .generation = 0,
    }));
    try loop.close(stream);
    stream_open = false;
    try loop.close(listener);
    listener_open = false;
    try std.testing.expectError(error.OutstandingOperations, loop.deinit());
    try loop.release(cancelled.id);
}

test "Linux stale socket handles cannot address a reused slot" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{ .max_sockets = 1, .max_operations = 1 });
    defer loop.deinit() catch unreachable;
    const address: Address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    const previous = try loop.listen(address, .{});
    var previous_open = true;
    defer if (previous_open) loop.close(previous) catch unreachable;
    try loop.close(previous);
    previous_open = false;

    const current = try loop.listen(address, .{});
    defer loop.close(current) catch unreachable;
    try std.testing.expect(previous.slot == current.slot);
    try std.testing.expect(previous.generation != current.generation);
    try std.testing.expectError(error.InvalidHandle, loop.localAddress(previous));
    try std.testing.expectError(error.InvalidHandle, loop.submitAccept(previous, 0));
}

test "Linux active connect transfers streams and exchanges bytes without allocation" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var loop = try Loop.init(allocator.allocator(), .{
        .max_sockets = 3,
        .max_operations = 4,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;

    const address = try linux_tcp.parseAddress("127.0.0.1", 0);
    const listener = try loop.listen(address, .{});
    defer loop.close(listener) catch unreachable;
    const accept_id = try loop.submitAccept(listener, 101);
    const connect_id = try loop.submitConnect(try loop.localAddress(listener), 102);
    var server: ?Stream = null;
    defer if (server) |stream| loop.close(stream) catch unreachable;
    var client: ?Stream = null;
    defer if (client) |stream| loop.close(stream) catch unreachable;

    // event_batch=1 must not limit simultaneous listener/connect registrations.
    for (0..2) |_| {
        const completion = try waitTestCompletion(&loop);
        switch (completion.result) {
            .accepted => |accepted| {
                server = accepted.stream;
                try std.testing.expectEqual(accept_id, completion.id);
                try std.testing.expectEqual(@as(usize, 101), completion.user_data);
            },
            .connected => |stream| {
                client = stream;
                try std.testing.expectEqual(connect_id, completion.id);
                try std.testing.expectEqual(@as(usize, 102), completion.user_data);
            },
            else => return error.UnexpectedResult,
        }
        try loop.release(completion.id);
    }
    try std.testing.expect(server != null and client != null);
    try std.testing.expect((try loop.takeCompleted()) == null);
    try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(address, 0));

    var buffer: [32]u8 = undefined;
    const payload = "active-loopback";
    const read_id = try loop.submitRead(server.?, &buffer, 103);
    const write_id = try loop.submitWrite(client.?, payload, 104);
    for (0..2) |_| {
        const completion = try waitTestCompletion(&loop);
        switch (completion.result) {
            .read => |result| {
                try std.testing.expectEqual(read_id, completion.id);
                try std.testing.expectEqual(@as(usize, 103), completion.user_data);
                try std.testing.expect(result == .bytes);
                try std.testing.expectEqualStrings(payload, buffer[0..result.bytes]);
            },
            .write => |count| {
                try std.testing.expectEqual(write_id, completion.id);
                try std.testing.expectEqual(@as(usize, 104), completion.user_data);
                try std.testing.expectEqual(payload.len, count);
            },
            else => return error.UnexpectedResult,
        }
        try loop.release(completion.id);
    }
    try loop.wake();
    try std.testing.expectEqual(@as(usize, 0), try loop.runOnce(null));
    try std.testing.expect((try loop.takeCompleted()) == null);
    try std.testing.expect(!allocator.has_induced_failure);
}

test "Linux refused connects close internal sockets and retain completion capacity" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    // Keep the port bound without listening so refusal cannot race another listener.
    var refused_fd = try linux_tcp.createSocket(.ip4);
    defer linux_tcp.close(&refused_fd) catch unreachable;
    try linux_tcp.bind(refused_fd, try linux_tcp.parseAddress("127.0.0.1", 0));
    const address = try linux_tcp.localAddress(refused_fd);
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 1,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;

    for (0..3) |index| {
        const id = try loop.submitConnect(address, index);
        const completion = try waitTestCompletion(&loop);
        try std.testing.expectEqual(id, completion.id);
        try std.testing.expectEqual(index, completion.user_data);
        try std.testing.expect(completion.result == .failure);
        try std.testing.expectEqual(error.ConnectionRefused, completion.result.failure);
        try std.testing.expectError(error.InvalidHandle, loop.cancel(id));
        try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(address, 0));

        // A terminal failure already released the socket while its operation remains
        // delivered. Releasing the completion then permits another connect.
        const listener = try loop.listen(try linux_tcp.parseAddress("127.0.0.1", 0), .{});
        try loop.close(listener);
        try loop.release(id);
        try std.testing.expectError(error.InvalidHandle, loop.cancel(id));
        _ = try loop.runOnce(0);
        try std.testing.expect((try loop.takeCompleted()) == null);
    }
}

test "Linux cancelled connects recycle sockets and reject stale operation IDs" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var listener_fd = try linux_tcp.listen(try linux_tcp.parseAddress("127.0.0.1", 0), .{});
    defer linux_tcp.close(&listener_fd) catch unreachable;
    const address = try linux_tcp.localAddress(listener_fd);
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 1,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;

    const cancelled_id = try loop.submitConnect(address, 201);
    const stale_meta = loop.operation_meta[cancelled_id.slot];
    const cancelled_fd = loop.sockets[stale_meta.socket_slot].fd;
    try std.testing.expectError(error.OpenSockets, loop.deinit());
    try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(address, 0));
    try loop.cancel(cancelled_id);
    try std.testing.expectError(error.InvalidDescriptor, linux_abi.descriptorFlags(cancelled_fd));
    const cancelled = (try loop.takeCompleted()).?;
    try std.testing.expectEqual(cancelled_id, cancelled.id);
    try std.testing.expectEqual(@as(usize, 201), cancelled.user_data);
    try std.testing.expect(cancelled.result == .cancelled);
    try std.testing.expectError(error.OutstandingOperations, loop.deinit());
    try std.testing.expectError(error.InvalidHandle, loop.cancel(cancelled_id));
    try loop.release(cancelled_id);

    const connected_id = try loop.submitConnect(address, 202);
    try std.testing.expectError(error.InvalidHandle, loop.cancel(cancelled_id));
    // Inject the cancelled generation into a real ready event. It must not complete
    // the operation that reused the same socket slot; restoring its token re-arms it.
    const current_meta = loop.operation_meta[connected_id.slot];
    const current_slot = &loop.sockets[current_meta.socket_slot];
    const writable: epoll.Interest = .{ .writable = true };
    try loop.poller.modify(
        current_slot.fd,
        encodeToken(stale_meta.socket_slot, stale_meta.socket_generation),
        writable,
    );
    try std.testing.expectEqual(@as(usize, 0), try loop.runOnce(1_000_000_000));
    try std.testing.expect((try loop.takeCompleted()) == null);
    try loop.poller.modify(
        current_slot.fd,
        encodeToken(current_meta.socket_slot, current_meta.socket_generation),
        writable,
    );
    const connected = try waitTestCompletion(&loop);
    try std.testing.expectEqual(connected_id, connected.id);
    try std.testing.expectEqual(@as(usize, 202), connected.user_data);
    try std.testing.expect(connected.result == .connected);
    const stream = connected.result.connected;
    try std.testing.expectError(error.InvalidHandle, loop.cancel(connected_id));
    // Completion release returns operation capacity, but stream ownership remains.
    try loop.release(connected_id);
    try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(address, 0));
    try loop.close(stream);
    const replacement = try loop.listen(try linux_tcp.parseAddress("127.0.0.1", 0), .{});
    defer loop.close(replacement) catch unreachable;
    try std.testing.expectError(error.InvalidHandle, loop.localAddress(stream));
    _ = try loop.runOnce(0);
    try std.testing.expect((try loop.takeCompleted()) == null);
}

test "Linux socket capacity rejection rolls back connect operation reservations" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 1,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;
    const address = try linux_tcp.parseAddress("127.0.0.1", 0);
    const occupied = try loop.listen(address, .{});
    try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(address, 0));
    try std.testing.expect((try loop.takeCompleted()) == null);
    try loop.close(occupied);

    var listener_fd = try linux_tcp.listen(address, .{});
    defer linux_tcp.close(&listener_fd) catch unreachable;
    const id = try loop.submitConnect(try linux_tcp.localAddress(listener_fd), 301);
    const completion = try waitTestCompletion(&loop);
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expect(completion.result == .connected);
    try loop.close(completion.result.connected);
    try loop.release(id);
}

test "Linux connect registration rejection closes its socket and rolls back submission" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const address = try linux_tcp.parseAddress("127.0.0.1", 0);
    var listener_fd = try linux_tcp.listen(address, .{});
    defer linux_tcp.close(&listener_fd) catch unreachable;
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 1,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer loop.deinit() catch unreachable;

    // Fault injection: fail epoll registration after the descriptor was created.
    loop.poller.deinit();
    try std.testing.expectError(
        error.Closed,
        loop.submitConnect(try linux_tcp.localAddress(listener_fd), 401),
    );
    try std.testing.expect((try loop.takeCompleted()) == null);
    const replacement = try loop.listen(address, .{});
    try loop.close(replacement);
    // deinit also verifies that the rejected operation did not retain capacity.
}

fn waitTestCompletion(loop: *Loop) !Completion {
    for (0..8) |_| {
        if (try loop.takeCompleted()) |completion| {
            return completion;
        }
        _ = try loop.runOnce(1_000_000_000);
    }
    return (try loop.takeCompleted()) orelse error.MissingCompletion;
}

fn connectLoopback(address: Address) !i32 {
    const fd = try linux_abi.createSocket(.ip4, false);
    errdefer linux_abi.closeDiscard(fd);
    try linux_abi.connectSocket(fd, address);
    return fd;
}

fn closeTestFd(fd: i32) void {
    linux_abi.closeDiscard(fd);
}
