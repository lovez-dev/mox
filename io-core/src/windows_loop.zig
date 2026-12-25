//! Bounded, single-owner Windows TCP completion loop.
//!
//! Alias this module's Loop, Options, ListenOptions, Socket/Listener/Stream, Result,
//! ReadResult, OperationId, Completion, Error and InitError together at integration.
//! Public facade types are re-exported by native.zig on Windows.
//! All calls except wake must be serialized. Do not copy an initialized loop.
//! No user allocator calls, retries, worker threads, DNS, deadlines, UDP or TLS
//! follow initialization.
//!
//! Read/write buffers remain borrowed through release, including cancel and close.
//! Every native submission owns a stable zeroed OVERLAPPED through actual dequeue;
//! synchronous Winsock success is still pending. Cancellation is a request: a racing
//! success may win. Close makes handles unusable immediately but retains socket slots
//! until their native operations retire. Close all sockets, drain, deliver and release
//! every operation before deinit. Unconsumed accepted and connected streams must also be closed.

const std = @import("std");
const builtin = @import("builtin");
const operation = @import("operation.zig");
const tcp = @import("backends/windows_tcp.zig");
const iocp = @import("backends/iocp.zig");

pub const is_supported = builtin.os.tag == .windows;
pub const Address = tcp.Address;
pub const Socket = struct { instance: u64, slot: u32, generation: u32 };
pub const Listener = Socket;
pub const Stream = Socket;
pub const ListenOptions = struct {
    backlog: u32 = 128,
    reuse_address: bool = true,
    ipv6_only: bool = true,
};
pub const Options = struct {
    max_sockets: usize = 1024,
    max_operations: usize = 4096,
    /// Maximum packets per runOnce. Only the first IOCP dequeue may wait.
    event_batch: usize = 128,
};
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
pub const Error = tcp.Error || iocp.Error || OperationTable.SubmitError ||
    OperationTable.TransitionError || OperationTable.DeinitError || error{
    InvalidOptions,
    SizeOverflow,
    InvalidHandle,
    EmptyBuffer,
    OpenSockets,
    OperationPending,
    UnexpectedCompletion,
    TransientNetworkError,
};
pub const InitError = Error || std.mem.Allocator.Error || OperationTable.InitError;
pub const Loop = if (is_supported) WindowsLoop else UnsupportedLoop;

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

    pub fn closeAll(_: *UnsupportedLoop) Error!void {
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

const SocketState = enum { free, reserved, connecting, listener, stream, closing, cleanup, retired };
const Kind = enum { accept, connect, read, write };
const SocketSlot = struct {
    socket: tcp.Socket = .{},
    state: SocketState = .free,
    generation: u32 = 1,
    pending: usize = 0,
    accept_op: ?OperationId = null,
    read_op: ?OperationId = null,
    write_op: ?OperationId = null,
    extensions: ?tcp.AcceptEx = null,
};
const Meta = struct {
    overlapped: tcp.Overlapped = .{},
    id: ?OperationId = null,
    pending: bool = false,
    kind: Kind = .accept,
    socket_index: u32 = 0,
    accepted_index: ?u32 = null,
    read_buffer: ?[]u8 = null,
    write_buffer: ?[]const u8 = null,
    accept_buffer: tcp.AcceptBuffer = .{},
    connect_buffer: tcp.ConnectBuffer = undefined,
    submission: tcp.Submission = .pending,
};

comptime {
    if (@offsetOf(Meta, "overlapped") % @alignOf(tcp.Overlapped) != 0 or
        @alignOf(Meta) < @alignOf(tcp.Overlapped))
    {
        @compileError("Operation storage must preserve OVERLAPPED alignment");
    }
}

const WindowsLoop = struct {
    allocator: std.mem.Allocator,
    winsock: *tcp.Winsock,
    poller: iocp.Poller,
    sockets: []SocketSlot,
    operations: OperationTable,
    meta: []Meta,
    event_batch: usize,
    events: []iocp.Completion,
    active: bool = true,

    /// Allocates all user-space storage once. Socket count includes reserved accept
    /// targets and closed sockets awaiting dequeue. Capacity exhaustion never retries.
    pub fn init(allocator: std.mem.Allocator, options: Options) InitError!WindowsLoop {
        if (options.max_sockets == 0 or options.max_sockets > std.math.maxInt(u32) or
            options.max_operations == 0 or options.event_batch == 0 or
            options.event_batch > std.math.maxInt(i32))
        {
            return error.InvalidOptions;
        }
        _ = std.math.mul(usize, options.max_sockets, @sizeOf(SocketSlot)) catch {
            return error.SizeOverflow;
        };
        _ = std.math.mul(usize, options.max_operations, @sizeOf(Meta)) catch {
            return error.SizeOverflow;
        };
        const winsock = try allocator.create(tcp.Winsock);
        errdefer allocator.destroy(winsock);
        winsock.* = try tcp.Winsock.init();
        errdefer winsock.deinit() catch @panic("Winsock initialization cleanup failed");
        const sockets = try allocator.alloc(SocketSlot, options.max_sockets);
        errdefer allocator.free(sockets);
        @memset(sockets, .{});
        const meta = try allocator.alloc(Meta, options.max_operations);
        errdefer allocator.free(meta);
        @memset(meta, .{});
        const batch_capacity = @min(options.event_batch, iocp.max_batch);
        const events = try allocator.alloc(iocp.Completion, batch_capacity);
        errdefer allocator.free(events);
        var operations = try OperationTable.init(allocator, options.max_operations);
        errdefer operations.deinit() catch unreachable;
        var poller = try iocp.Poller.init(.{ .concurrency = 1 });
        errdefer poller.deinit();
        return .{
            .allocator = allocator,
            .winsock = winsock,
            .poller = poller,
            .sockets = sockets,
            .operations = operations,
            .meta = meta,
            .event_batch = options.event_batch,
            .events = events,
        };
    }

    /// Refuses open/cleanup sockets and pending, queued or delivered completions.
    /// On refusal all storage remains owned. Repeated successful deinit is harmless.
    pub fn deinit(self: *WindowsLoop) Error!void {
        if (!self.active) {
            return;
        }
        if (self.operations.hasOutstanding()) {
            return error.OutstandingOperations;
        }
        for (self.sockets) |slot| {
            if (slot.state != .free and slot.state != .retired) {
                return error.OpenSockets;
            }
        }
        try self.winsock.deinit();
        self.poller.deinit();
        try self.operations.deinit();
        self.allocator.free(self.events);
        self.allocator.free(self.meta);
        self.allocator.free(self.sockets);
        self.allocator.destroy(self.winsock);
        self.sockets = &.{};
        self.meta = &.{};
        self.events = &.{};
        self.active = false;
    }

    pub fn listen(self: *WindowsLoop, address: Address, options: ListenOptions) Error!Listener {
        try self.ensureActive();
        if (options.backlog == 0 or options.backlog > std.math.maxInt(i32)) {
            return error.InvalidArgument;
        }
        const index = try self.reserveSocket();
        const slot = &self.sockets[index];
        self.prepareListener(index, address, options) catch |err| {
            try self.discardSocket(index);
            return err;
        };
        slot.state = .listener;
        return self.socketId(index);
    }

    fn prepareListener(
        self: *WindowsLoop,
        index: u32,
        address: Address,
        options: ListenOptions,
    ) Error!void {
        const slot = &self.sockets[index];
        slot.socket = try self.winsock.createSocket(familyOf(address));
        try slot.socket.setReuseAddress(options.reuse_address);
        if (familyOf(address) == .ip6) {
            try slot.socket.setIpv6Only(options.ipv6_only);
        }
        try slot.socket.bind(address);
        try slot.socket.listen(options.backlog);
        try self.associate(index);
        slot.extensions = try slot.socket.loadAcceptEx();
    }

    pub fn localAddress(self: *WindowsLoop, socket: Socket) Error!Address {
        const slot = try self.validateSocket(socket);
        return slot.socket.localAddress();
    }

    /// One pending accept per listener. Reserves its target socket before submitting.
    /// The accepted stream becomes caller-owned when its result is enqueued.
    pub fn submitAccept(self: *WindowsLoop, listener: Listener, user_data: usize) Error!OperationId {
        const slot = try self.validateSocket(listener);
        if (slot.state != .listener) {
            return error.InvalidHandle;
        }
        if (slot.accept_op != null) {
            return error.OperationPending;
        }
        const index = try self.reserveSocket();
        const accepted = &self.sockets[index];
        accepted.socket = self.winsock.createSocket(slot.socket.family) catch |err| {
            self.recycleSocket(index);
            return err;
        };
        self.associate(index) catch |err| {
            try self.discardSocket(index);
            return err;
        };
        const id = self.operations.submit(user_data) catch |err| {
            try self.discardSocket(index);
            return err;
        };
        const meta = &self.meta[id.slot];
        meta.* = .{
            .id = id,
            .pending = true,
            .kind = .accept,
            .socket_index = listener.slot,
            .accepted_index = index,
        };
        meta.submission = slot.extensions.?.accept(
            &accepted.socket,
            &meta.accept_buffer,
            &meta.overlapped,
        ) catch |err| {
            try self.operations.rejectSubmission(id);
            meta.* = .{};
            try self.discardSocket(index);
            return err;
        };
        slot.accept_op = id;
        slot.pending += 1;
        return id;
    }

    /// Keeps the connecting socket private until a successful native dequeue. The
    /// connected result transfers stream ownership; cancellation may race with success.
    pub fn submitConnect(self: *WindowsLoop, address: Address, user_data: usize) Error!OperationId {
        try self.ensureActive();
        const index = try self.reserveSocket();
        const slot = &self.sockets[index];
        const connect = self.prepareConnect(index, address) catch |err| {
            try self.discardSocket(index);
            return err;
        };
        const id = self.operations.submit(user_data) catch |err| {
            try self.discardSocket(index);
            return err;
        };
        const meta = &self.meta[id.slot];
        meta.* = .{
            .id = id,
            .pending = true,
            .kind = .connect,
            .socket_index = index,
            .connect_buffer = tcp.ConnectBuffer.init(address),
        };
        meta.submission = connect.connect(&meta.connect_buffer, &meta.overlapped) catch |err| {
            try self.operations.rejectSubmission(id);
            meta.* = .{};
            try self.discardSocket(index);
            return err;
        };
        slot.state = .connecting;
        slot.pending = 1;
        return id;
    }

    fn prepareConnect(self: *WindowsLoop, index: u32, address: Address) Error!tcp.ConnectEx {
        const slot = &self.sockets[index];
        const family = familyOf(address);
        slot.socket = try self.winsock.createSocket(family);
        // ConnectEx requires an explicit local bind, including for active opens.
        try slot.socket.bind(try tcp.parseAddress(if (family == .ip4) "0.0.0.0" else "::", 0));
        try self.associate(index);
        return slot.socket.loadConnectEx();
    }

    /// Nonempty buffers only; at most one pending read and one write per stream.
    /// Short reads and writes are returned as-is; the loop never resubmits a suffix.
    pub fn submitRead(
        self: *WindowsLoop,
        stream: Stream,
        buffer: []u8,
        user_data: usize,
    ) Error!OperationId {
        const slot = try self.validateSocket(stream);
        if (slot.state != .stream) {
            return error.InvalidHandle;
        }
        if (buffer.len == 0) {
            return error.EmptyBuffer;
        }
        if (slot.read_op != null) {
            return error.OperationPending;
        }
        const id = try self.operations.submit(user_data);
        const meta = &self.meta[id.slot];
        meta.* = .{
            .id = id,
            .pending = true,
            .kind = .read,
            .socket_index = stream.slot,
            .read_buffer = buffer,
        };
        meta.submission = slot.socket.recv(buffer, &meta.overlapped) catch |err| {
            try self.operations.rejectSubmission(id);
            meta.* = .{};
            return err;
        };
        slot.read_op = id;
        slot.pending += 1;
        return id;
    }

    pub fn submitWrite(
        self: *WindowsLoop,
        stream: Stream,
        bytes: []const u8,
        user_data: usize,
    ) Error!OperationId {
        const slot = try self.validateSocket(stream);
        if (slot.state != .stream) {
            return error.InvalidHandle;
        }
        if (bytes.len == 0) {
            return error.EmptyBuffer;
        }
        if (slot.write_op != null) {
            return error.OperationPending;
        }
        const id = try self.operations.submit(user_data);
        const meta = &self.meta[id.slot];
        meta.* = .{
            .id = id,
            .pending = true,
            .kind = .write,
            .socket_index = stream.slot,
            .write_buffer = bytes,
        };
        meta.submission = slot.socket.send(bytes, &meta.overlapped) catch |err| {
            try self.operations.rejectSubmission(id);
            meta.* = .{};
            return err;
        };
        slot.write_op = id;
        slot.pending += 1;
        return id;
    }

    /// Requests cancellation once per call. ERROR_NOT_FOUND may mean a packet is
    /// already queued. Neither that case nor successful cancellation retires storage.
    pub fn cancel(self: *WindowsLoop, id: OperationId) Error!void {
        const meta = try self.validateOperation(id);
        if (!meta.pending) {
            return error.InvalidOperation;
        }
        const slot = &self.sockets[meta.socket_index];
        if (slot.state != .closing) {
            _ = try slot.socket.cancel(&meta.overlapped);
        }
    }

    /// One closesocket attempt. Success invalidates this handle for new submissions.
    /// Pending operations and socket generation are retained until actual dequeue.
    pub fn close(self: *WindowsLoop, socket: Socket) Error!void {
        const slot = try self.validateSocket(socket);
        try slot.socket.close();
        slot.state = .closing;
        if (slot.pending == 0) {
            self.recycleSocket(socket.slot);
        }
    }

    /// Explicit shutdown/recovery: one close attempt on every live native handle,
    /// including failed-construction cleanup sockets and reserved accept targets.
    /// Processes all slots and returns the first error. No dequeue or retry occurs.
    pub fn closeAll(self: *WindowsLoop) Error!void {
        try self.ensureActive();
        var first_error: ?Error = null;
        for (self.sockets, 0..) |*slot, index| {
            if (slot.state == .free or slot.state == .retired or slot.state == .closing) {
                continue;
            }
            slot.socket.close() catch |err| {
                if (first_error == null) {
                    first_error = err;
                }
                continue;
            };
            // Reserved targets belong to pending accepts and cannot be reused yet.
            const reserved = slot.state == .reserved;
            slot.state = .closing;
            if (!reserved and slot.pending == 0) {
                self.recycleSocket(@intCast(index));
            }
        }
        if (first_error) |err| {
            return err;
        }
    }

    /// May be called from another thread while the loop remains initialized. Each
    /// successful call queues one IOCP wake packet without creating an operation.
    pub fn wake(self: *WindowsLoop) Error!void {
        try self.ensureActive();
        try self.poller.postWake(0);
    }

    /// Returns zero without polling while completions await takeCompleted. Otherwise
    /// only the first dequeue may wait: null waits indefinitely, zero polls, positive
    /// nanoseconds round up to milliseconds. Drain full batches without extending that wait.
    pub fn runOnce(self: *WindowsLoop, timeout_ns: ?u64) Error!usize {
        try self.ensureActive();
        if (self.operations.counts().completed != 0) {
            return 0;
        }
        var total: usize = 0;
        while (total < self.event_batch) {
            const capacity = @min(self.events.len, self.event_batch - total);
            const wait = if (total == 0) timeout_ns else 0;
            const count = try self.poller.poll(wait, self.events[0..capacity]);
            // Never abandon packets already removed from the port on a retirement error.
            var first_error: ?Error = null;
            for (self.events[0..count]) |event| {
                self.retire(event) catch |err| {
                    first_error = first_error orelse err;
                };
            }
            if (first_error) |err| return err;
            total += count;
            if (count < capacity) break;
        }
        return total;
    }

    pub fn takeCompleted(self: *WindowsLoop) Error!?Completion {
        try self.ensureActive();
        return self.operations.takeCompleted();
    }

    /// Only delivered operations may release capacity and their borrowed slices.
    pub fn release(self: *WindowsLoop, id: OperationId) Error!void {
        const meta = try self.validateOperation(id);
        try self.operations.release(id);
        meta.* = .{};
    }

    fn retire(self: *WindowsLoop, event: iocp.Completion) Error!void {
        if (event.isWake()) {
            return;
        }
        // Validate membership before dereferencing a kernel-returned pointer. The
        // fixed array is never moved, and no slot is reused before packet retirement.
        const pointer = @intFromPtr(event.overlapped.?);
        const first = @intFromPtr(&self.meta[0].overlapped);
        if (pointer < first or (pointer - first) % @sizeOf(Meta) != 0) {
            return error.UnexpectedCompletion;
        }
        const index = (pointer - first) / @sizeOf(Meta);
        if (index >= self.meta.len) {
            return error.UnexpectedCompletion;
        }
        const meta = &self.meta[index];
        const id = meta.id orelse return error.UnexpectedCompletion;
        if (!meta.pending or event.key != @as(usize, meta.socket_index) + 1) {
            return error.UnexpectedCompletion;
        }
        const slot = &self.sockets[meta.socket_index];
        var result: Result = if (slot.state == .closing or
            event.error_code == 995) .cancelled else if (event.error_code != 0)
            .{ .failure = if (meta.kind == .accept) tcp.acceptCompletionFailure(event.error_code) else tcp.completionFailure(event.error_code) }
        else switch (meta.kind) {
            .accept => self.acceptResult(meta),
            .connect => self.connectResult(meta),
            .read => if (event.bytes_transferred > meta.read_buffer.?.len)
                .{ .failure = error.Unexpected }
            else
                .{ .read = if (event.bytes_transferred == 0) .eof else .{ .bytes = event.bytes_transferred } },
            .write => if (event.bytes_transferred > meta.write_buffer.?.len)
                .{ .failure = error.Unexpected }
            else
                .{ .write = event.bytes_transferred },
        };
        if (meta.kind == .accept and result != .accepted) {
            self.discardSocket(meta.accepted_index.?) catch |err| {
                result = .{ .failure = err };
            };
        }
        switch (meta.kind) {
            .accept => slot.accept_op = null,
            .connect => {},
            .read => slot.read_op = null,
            .write => slot.write_op = null,
        }
        slot.pending -= 1;
        meta.pending = false;
        if (meta.kind == .connect and result != .connected) {
            // The kernel has retired the OVERLAPPED. Only now may its private socket
            // slot be recycled; the operation and address storage await release.
            self.discardSocket(meta.socket_index) catch |err| {
                result = .{ .failure = err };
            };
        }
        try self.operations.complete(id, result);
        if (slot.state == .closing and slot.pending == 0) {
            self.recycleSocket(meta.socket_index);
        }
    }

    fn connectResult(self: *WindowsLoop, meta: *Meta) Result {
        const slot = &self.sockets[meta.socket_index];
        slot.socket.updateConnectContext() catch |err| {
            return .{ .failure = err };
        };
        slot.state = .stream;
        return .{ .connected = self.socketId(meta.socket_index) };
    }

    fn acceptResult(self: *WindowsLoop, meta: *Meta) Result {
        const listener = &self.sockets[meta.socket_index];
        const index = meta.accepted_index.?;
        const accepted = &self.sockets[index];
        if (accepted.state == .closing) {
            return .cancelled;
        }
        accepted.socket.updateAcceptContext(&listener.socket) catch |err| {
            return .{ .failure = err };
        };
        const addresses = listener.extensions.?.addresses(&meta.accept_buffer) catch |err| {
            return .{ .failure = err };
        };
        accepted.state = .stream;
        return .{ .accepted = .{ .stream = self.socketId(index), .peer = addresses.peer } };
    }

    fn validateOperation(self: *WindowsLoop, id: OperationId) Error!*Meta {
        try self.ensureActive();
        if (id.slot >= self.meta.len) {
            return error.InvalidOperation;
        }
        const meta = &self.meta[id.slot];
        const current = meta.id orelse return error.InvalidOperation;
        if (!std.meta.eql(current, id)) {
            return error.InvalidOperation;
        }
        return meta;
    }

    fn validateSocket(self: *WindowsLoop, socket: Socket) Error!*SocketSlot {
        try self.ensureActive();
        if (socket.instance != self.operations.identity or socket.slot >= self.sockets.len) {
            return error.InvalidHandle;
        }
        const slot = &self.sockets[socket.slot];
        if (slot.generation != socket.generation or
            (slot.state != .listener and slot.state != .stream))
        {
            return error.InvalidHandle;
        }
        return slot;
    }

    fn ensureActive(self: *const WindowsLoop) Error!void {
        if (!self.active) {
            return error.Closed;
        }
    }

    fn socketId(self: *const WindowsLoop, index: u32) Socket {
        return .{
            .instance = self.operations.identity,
            .slot = index,
            .generation = self.sockets[index].generation,
        };
    }

    fn reserveSocket(self: *WindowsLoop) Error!u32 {
        for (self.sockets, 0..) |*slot, index| {
            if (slot.state == .free) {
                slot.state = .reserved;
                return @intCast(index);
            }
        }
        return error.CapacityExceeded;
    }

    fn recycleSocket(self: *WindowsLoop, index: u32) void {
        const slot = &self.sockets[index];
        std.debug.assert(slot.pending == 0);
        const generation = slot.generation;
        slot.* = .{ .generation = generation };
        if (generation == std.math.maxInt(u32)) {
            slot.state = .retired;
        } else {
            slot.generation += 1;
        }
    }

    fn discardSocket(self: *WindowsLoop, index: u32) tcp.Error!void {
        const slot = &self.sockets[index];
        slot.socket.close() catch |err| {
            // Preserve ownership for an explicit closeAll recovery attempt.
            slot.state = .cleanup;
            return err;
        };
        self.recycleSocket(index);
    }

    fn associate(self: *WindowsLoop, index: u32) Error!void {
        const handle = try self.sockets[index].socket.nativeHandle();
        try self.poller.associate(@ptrFromInt(handle), @as(usize, index) + 1);
    }
};

fn familyOf(address: Address) tcp.Family {
    return switch (address) {
        .ip4 => .ip4,
        .ip6 => .ip6,
    };
}

test "non-Windows loop exposes callable Unsupported methods" {
    if (comptime is_supported) {
        return error.SkipZigTest;
    }
    var loop: Loop = .{};
    const address = try tcp.parseAddress("127.0.0.1", 0);
    const socket: Socket = .{ .instance = 1, .slot = 0, .generation = 1 };
    const id: OperationId = .{ .instance = 1, .slot = 0, .generation = 1 };
    var buffer: [1]u8 = undefined;
    try std.testing.expectError(error.Unsupported, Loop.init(std.testing.allocator, .{}));
    try std.testing.expectError(error.Unsupported, loop.listen(address, .{}));
    try std.testing.expectError(error.Unsupported, loop.localAddress(socket));
    try std.testing.expectError(error.Unsupported, loop.submitAccept(socket, 0));
    try std.testing.expectError(error.Unsupported, loop.submitConnect(address, 0));
    try std.testing.expectError(error.Unsupported, loop.submitRead(socket, &buffer, 0));
    try std.testing.expectError(error.Unsupported, loop.submitWrite(socket, &buffer, 0));
    try std.testing.expectError(error.Unsupported, loop.cancel(id));
    try std.testing.expectError(error.Unsupported, loop.close(socket));
    try std.testing.expectError(error.Unsupported, loop.closeAll());
    try std.testing.expectError(error.Unsupported, loop.wake());
    try std.testing.expectError(error.Unsupported, loop.runOnce(0));
    try std.testing.expectError(error.Unsupported, loop.takeCompleted());
    try std.testing.expectError(error.Unsupported, loop.release(id));
    try std.testing.expectError(error.Unsupported, loop.deinit());
}

// Standalone command (from io-core):
// zig test src/windows_loop.zig
const TestClient = struct {
    socket: tcp.Socket = .{},
    poller: iocp.Poller = undefined,
    overlapped: tcp.Overlapped = .{},
    connect_buffer: tcp.ConnectBuffer = undefined,
    pending: bool = false,
    initialized: bool = false,

    fn init(self: *TestClient, winsock: *tcp.Winsock, address: Address) !void {
        self.poller = try iocp.Poller.init(.{});
        self.initialized = true;
        errdefer self.deinit();
        self.socket = try winsock.createSocket(familyOf(address));
        try self.socket.bind(try tcp.parseAddress(
            if (familyOf(address) == .ip4) "127.0.0.1" else "::1",
            0,
        ));
        try self.poller.associate(@ptrFromInt(try self.socket.nativeHandle()), 0);
        self.connect_buffer = tcp.ConnectBuffer.init(address);
        const connect = try self.socket.loadConnectEx();
        _ = try connect.connect(&self.connect_buffer, &self.overlapped);
        self.pending = true;
        _ = try self.wait();
        try self.socket.updateConnectContext();
    }

    fn wait(self: *TestClient) !iocp.Completion {
        var events: [1]iocp.Completion = undefined;
        const count = try self.poller.poll(std.time.ns_per_s, &events);
        if (count != 1) {
            return error.TestCompletionTimeout;
        }
        self.pending = false;
        try std.testing.expectEqual(&self.overlapped, events[0].overlapped.?);
        if (events[0].error_code != 0) {
            return tcp.completionFailure(events[0].error_code);
        }
        return events[0];
    }

    fn send(self: *TestClient, bytes: []const u8) !void {
        self.overlapped = .{};
        _ = try self.socket.send(bytes, &self.overlapped);
        self.pending = true;
        const event = try self.wait();
        try std.testing.expectEqual(bytes.len, event.bytes_transferred);
    }

    fn recv(self: *TestClient, bytes: []u8) !usize {
        self.overlapped = .{};
        _ = try self.socket.recv(bytes, &self.overlapped);
        self.pending = true;
        return (try self.wait()).bytes_transferred;
    }

    fn deinit(self: *TestClient) void {
        if (!self.initialized) {
            return;
        }
        self.socket.close() catch @panic("Test client close failed");
        if (self.pending) {
            var events: [1]iocp.Completion = undefined;
            const count = self.poller.poll(std.time.ns_per_s, &events) catch
                @panic("Test client drain failed");
            if (count != 1) {
                @panic("Test client did not retire native storage");
            }
            self.pending = false;
        }
        self.poller.deinit();
        self.initialized = false;
    }
};

fn waitCompletion(loop: *Loop) !Completion {
    for (0..100) |_| {
        if (try loop.takeCompleted()) |completion| {
            return completion;
        }
        _ = try loop.runOnce(50 * std.time.ns_per_ms);
    }
    return error.TestCompletionTimeout;
}

fn cleanupLoop(loop: *Loop) void {
    if (!loop.active) {
        return;
    }
    loop.closeAll() catch @panic("Test loop close failed");
    for (0..20) |_| {
        while (loop.takeCompleted() catch @panic("Test delivery failed")) |completion| {
            loop.release(completion.id) catch @panic("Test release failed");
        }
        if (loop.operations.pendingCount() == 0) {
            break;
        }
        _ = loop.runOnce(50 * std.time.ns_per_ms) catch @panic("Test loop drain failed");
    }
    // Tests may fail after delivery but before their explicit release.
    for (loop.meta) |meta| {
        if (meta.id) |id| {
            loop.release(id) catch @panic("Test left a pending native operation");
        }
    }
    loop.deinit() catch @panic("Test loop cleanup failed");
}

const TestPair = struct {
    loop: Loop = undefined,
    client: TestClient = .{},
    stream: Stream = undefined,

    fn init(self: *TestPair, allocator: std.mem.Allocator, family: tcp.Family) !void {
        self.loop = try Loop.init(allocator, .{
            .max_sockets = 3,
            .max_operations = 2,
            .event_batch = 2,
        });
        errdefer cleanupLoop(&self.loop);
        const address = try tcp.parseAddress(if (family == .ip4) "127.0.0.1" else "::1", 0);
        const listener = try self.loop.listen(address, .{});
        const accept = try self.loop.submitAccept(listener, 71);
        try std.testing.expectEqual(@as(?Completion, null), try self.loop.takeCompleted());
        try self.client.init(self.loop.winsock, try self.loop.localAddress(listener));
        errdefer self.client.deinit();
        const completion = try waitCompletion(&self.loop);
        try std.testing.expectEqual(accept, completion.id);
        try std.testing.expectEqual(@as(usize, 71), completion.user_data);
        try std.testing.expectEqual(family, familyOf(completion.result.accepted.peer));
        self.stream = completion.result.accepted.stream;
        try self.loop.release(accept);
        try self.loop.close(listener);
    }

    fn deinit(self: *TestPair) void {
        self.client.deinit();
        cleanupLoop(&self.loop);
    }
};

test "real IPv4 accept read write and EOF use IOCP completions" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var pair: TestPair = .{};
    try pair.init(std.testing.allocator, .ip4);
    defer pair.deinit();
    var buffer: [16]u8 = undefined;
    const read = try pair.loop.submitRead(pair.stream, &buffer, 81);
    try std.testing.expectError(
        error.OperationPending,
        pair.loop.submitRead(pair.stream, &buffer, 0),
    );
    try pair.client.send("hello");
    const received = try waitCompletion(&pair.loop);
    try std.testing.expectEqual(read, received.id);
    try std.testing.expectEqual(@as(usize, 5), received.result.read.bytes);
    try std.testing.expectEqualSlices(u8, "hello", buffer[0..5]);
    try pair.loop.release(read);

    const write = try pair.loop.submitWrite(pair.stream, "world", 91);
    const sent = try waitCompletion(&pair.loop);
    try std.testing.expectEqual(write, sent.id);
    try std.testing.expectEqual(@as(usize, 5), sent.result.write);
    try pair.loop.release(write);
    const count = try pair.client.recv(&buffer);
    try std.testing.expectEqualSlices(u8, "world", buffer[0..count]);

    try pair.client.socket.shutdown(.send);
    const eof = try pair.loop.submitRead(pair.stream, &buffer, 0);
    const ended = try waitCompletion(&pair.loop);
    try std.testing.expectEqual(eof, ended.id);
    try std.testing.expectEqual(ReadResult.eof, ended.result.read);
    try pair.loop.release(eof);
    try std.testing.expectError(error.EmptyBuffer, pair.loop.submitRead(pair.stream, &.{}, 0));
    try std.testing.expectError(error.EmptyBuffer, pair.loop.submitWrite(pair.stream, "", 0));
}

test "real IPv6 AcceptEx stream can exchange payload" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var pair: TestPair = .{};
    try pair.init(std.testing.allocator, .ip6);
    defer pair.deinit();
    var buffer: [1]u8 = undefined;
    const id = try pair.loop.submitRead(pair.stream, &buffer, 0);
    try pair.client.send("6");
    const completed = try waitCompletion(&pair.loop);
    try std.testing.expectEqual(id, completed.id);
    try std.testing.expectEqual(@as(usize, 1), completed.result.read.bytes);
    try std.testing.expectEqual(@as(u8, '6'), buffer[0]);
    try pair.loop.release(id);
}

test "runOnce leaves queued native completions for delivery before draining cancellation" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var pair: TestPair = .{};
    try pair.init(std.testing.allocator, .ip4);
    defer pair.deinit();
    const write = try pair.loop.submitWrite(pair.stream, "queued", 102);
    try std.testing.expectEqual(@as(usize, 1), try pair.loop.runOnce(std.time.ns_per_s));
    try std.testing.expectEqual(@as(usize, 1), pair.loop.operations.counts().completed);
    try std.testing.expectEqual(@as(usize, 0), pair.loop.operations.counts().delivered);

    var buffer: [1]u8 = undefined;
    const read = try pair.loop.submitRead(pair.stream, &buffer, 103);
    try pair.loop.cancel(read);
    // Existing application work takes priority even over native cancellation packets.
    try std.testing.expectEqual(@as(usize, 0), try pair.loop.runOnce(null));
    try std.testing.expectEqual(@as(usize, 1), pair.loop.operations.counts().completed);
    try std.testing.expectEqual(@as(usize, 1), pair.loop.operations.pendingCount());
    try std.testing.expectEqual(@as(usize, 0), pair.loop.operations.counts().delivered);
    try std.testing.expectError(error.InvalidOperation, pair.loop.release(write));

    const sent = (try pair.loop.takeCompleted()).?;
    try std.testing.expectEqual(write, sent.id);
    try std.testing.expectEqual(@as(usize, 102), sent.user_data);
    try std.testing.expectEqual(@as(usize, 6), sent.result.write);
    try pair.loop.release(write);
    try std.testing.expectEqual(@as(?Completion, null), try pair.loop.takeCompleted());

    const cancelled = try waitCompletion(&pair.loop);
    try std.testing.expectEqual(read, cancelled.id);
    try std.testing.expectEqual(@as(usize, 103), cancelled.user_data);
    try std.testing.expectEqual(Result.cancelled, cancelled.result);
    try pair.loop.release(read);
    try std.testing.expectEqual(@as(usize, 2), pair.loop.operations.counts().available);
}

test "synchronous Winsock send success stays pending until actual dequeue and release" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var pair: TestPair = .{};
    try pair.init(std.testing.allocator, .ip4);
    defer pair.deinit();
    const id = try pair.loop.submitWrite(pair.stream, "immediate", 101);
    // A small loopback send exercises immediate success on the native TCP provider.
    try std.testing.expectEqual(tcp.Submission.immediate, pair.loop.meta[id.slot].submission);
    try std.testing.expectEqual(@as(?Completion, null), try pair.loop.takeCompleted());
    try std.testing.expectError(error.InvalidOperation, pair.loop.release(id));
    try std.testing.expectError(error.OutstandingOperations, pair.loop.deinit());
    try std.testing.expectEqual(@as(usize, 1), pair.loop.operations.pendingCount());

    const completion = try waitCompletion(&pair.loop);
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(@as(usize, 9), completion.result.write);
    try std.testing.expectError(error.InvalidOperation, pair.loop.cancel(id));
    try std.testing.expectEqual(@as(usize, 1), pair.loop.operations.counts().delivered);
    try pair.loop.release(id);
    try std.testing.expectError(error.InvalidOperation, pair.loop.release(id));
    try std.testing.expectEqual(@as(usize, 2), pair.loop.operations.counts().available);
}

test "cancel retains OVERLAPPED read buffer and capacity until dequeue" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var pair: TestPair = .{};
    try pair.init(std.testing.allocator, .ip4);
    defer pair.deinit();
    var buffer: [8]u8 = @splat(42);
    const id = try pair.loop.submitRead(pair.stream, &buffer, 111);
    const overlapped = &pair.loop.meta[id.slot].overlapped;
    try pair.loop.cancel(id);
    try std.testing.expectEqual(@as(?Completion, null), try pair.loop.takeCompleted());
    try std.testing.expectEqual(overlapped, &pair.loop.meta[id.slot].overlapped);
    try std.testing.expectEqual(buffer[0..].ptr, pair.loop.meta[id.slot].read_buffer.?.ptr);
    try std.testing.expectEqual(@as(usize, 1), pair.loop.operations.pendingCount());
    try std.testing.expectError(error.InvalidOperation, pair.loop.release(id));
    try std.testing.expectError(
        error.OperationPending,
        pair.loop.submitRead(pair.stream, &buffer, 0),
    );
    try std.testing.expectError(error.OutstandingOperations, pair.loop.deinit());

    const completion = try waitCompletion(&pair.loop);
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(Result.cancelled, completion.result);
    try std.testing.expectEqual(buffer[0..].ptr, pair.loop.meta[id.slot].read_buffer.?.ptr);
    try pair.loop.release(id);
    const reused = try pair.loop.submitRead(pair.stream, &buffer, 112);
    try std.testing.expectEqual(id.slot, reused.slot);
    try std.testing.expect(reused.generation != id.generation);
    try std.testing.expectError(error.InvalidOperation, pair.loop.cancel(id));
    try std.testing.expectError(error.InvalidOperation, pair.loop.release(id));
    try pair.loop.cancel(reused);
    const cancelled = try waitCompletion(&pair.loop);
    try std.testing.expectEqual(reused, cancelled.id);
    try pair.loop.release(reused);
}

test "close retains pending socket generation and accept target through dequeue" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 2,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer cleanupLoop(&loop);
    const address = try tcp.parseAddress("127.0.0.1", 0);
    const listener = try loop.listen(address, .{});
    const accept = try loop.submitAccept(listener, 121);
    const overlapped = &loop.meta[accept.slot].overlapped;
    try std.testing.expectError(error.OperationPending, loop.submitAccept(listener, 0));
    try loop.close(listener);
    try std.testing.expectEqual(overlapped, &loop.meta[accept.slot].overlapped);
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try std.testing.expectError(error.CapacityExceeded, loop.listen(address, .{}));
    try std.testing.expectError(error.InvalidHandle, loop.localAddress(listener));
    try std.testing.expectError(error.OutstandingOperations, loop.deinit());
    try loop.cancel(accept);

    const completion = try waitCompletion(&loop);
    try std.testing.expectEqual(Result.cancelled, completion.result);
    // Native retirement frees socket slots, but operation capacity awaits release.
    const replacement = try loop.listen(address, .{});
    try std.testing.expectEqual(listener.slot, replacement.slot);
    try std.testing.expect(replacement.generation != listener.generation);
    try std.testing.expectError(error.InvalidHandle, loop.close(listener));
    try std.testing.expectError(error.CapacityExceeded, loop.submitAccept(replacement, 0));
    try loop.release(accept);
    try loop.close(replacement);
}

test "explicit closeAll drains reserved accept sockets without early completion" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 2,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer cleanupLoop(&loop);
    const listener = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    const id = try loop.submitAccept(listener, 0);
    try loop.closeAll();
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try std.testing.expectError(error.InvalidOperation, loop.release(id));
    const completion = try waitCompletion(&loop);
    try std.testing.expectEqual(Result.cancelled, completion.result);
    try loop.release(id);
    try loop.deinit();
    try loop.deinit();
}

test "event budget spans IOCP dequeues and leaves excess packets queued" {
    if (comptime !is_supported) return error.SkipZigTest;
    const budget = 2 * iocp.max_batch + 1;
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 1,
        .max_operations = 1,
        .event_batch = budget,
    });
    defer loop.deinit() catch unreachable;

    for (0..budget + 1) |_| try loop.wake();
    try std.testing.expectEqual(budget, try loop.runOnce(0));
    try std.testing.expectEqual(1, try loop.runOnce(0));
    try std.testing.expectEqual(0, try loop.runOnce(0));
}

test "init is bounded rejects invalid sizes and cleans every allocator failure" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectError(error.InvalidOptions, Loop.init(std.testing.allocator, .{
        .max_sockets = 0,
    }));
    try std.testing.expectError(error.InvalidOptions, Loop.init(std.testing.allocator, .{
        .event_batch = std.math.maxInt(i32) + 1,
    }));
    try std.testing.expectError(error.SizeOverflow, Loop.init(std.testing.allocator, .{
        .max_operations = std.math.maxInt(usize),
    }));
    const Harness = struct {
        fn initAndDestroy(allocator: std.mem.Allocator) !void {
            var loop = try Loop.init(allocator, .{
                .max_sockets = 2,
                .max_operations = 2,
                .event_batch = 2,
            });
            try loop.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.initAndDestroy, .{});
}

test "native operation cycle makes no allocator requests after initialization" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var pair: TestPair = .{};
    try pair.init(failing.allocator(), .ip4);
    defer pair.deinit();
    failing.fail_index = failing.alloc_index;
    const id = try pair.loop.submitWrite(pair.stream, "bounded", 0);
    const completion = try waitCompletion(&pair.loop);
    try std.testing.expectEqual(@as(usize, 7), completion.result.write);
    try pair.loop.release(id);
    try std.testing.expect(!failing.has_induced_failure);
}

test "active IPv4 and IPv6 connect transfer usable streams after native dequeue" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    for ([_]tcp.Family{ .ip4, .ip6 }) |family| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var loop = try Loop.init(failing.allocator(), .{
            .max_sockets = 3,
            .max_operations = 2,
            .event_batch = 1,
        });
        defer cleanupLoop(&loop);
        failing.fail_index = failing.alloc_index;
        const address = try tcp.parseAddress(if (family == .ip4) "127.0.0.1" else "::1", 0);
        const listener = try loop.listen(address, .{});
        const local = try loop.localAddress(listener);
        const accept = try loop.submitAccept(listener, 201);
        const connect = try loop.submitConnect(local, 202);
        const private_socket = loop.socketId(loop.meta[connect.slot].socket_index);
        const overlapped = &loop.meta[connect.slot].overlapped;
        const connect_buffer = &loop.meta[connect.slot].connect_buffer;
        var buffer: [16]u8 = undefined;

        try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
        try std.testing.expectError(error.InvalidOperation, loop.release(connect));
        try std.testing.expectError(error.OutstandingOperations, loop.deinit());
        try std.testing.expectError(error.InvalidHandle, loop.localAddress(private_socket));
        try std.testing.expectError(error.InvalidHandle, loop.submitRead(private_socket, &buffer, 0));
        try std.testing.expectError(error.InvalidHandle, loop.submitWrite(private_socket, "x", 0));
        try std.testing.expectError(error.InvalidHandle, loop.close(private_socket));
        try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(local, 0));

        var accepted: ?Stream = null;
        var connected: ?Stream = null;
        for (0..2) |_| {
            const completion = try waitCompletion(&loop);
            if (std.meta.eql(completion.id, accept)) {
                try std.testing.expectEqual(@as(usize, 201), completion.user_data);
                try std.testing.expectEqual(family, familyOf(completion.result.accepted.peer));
                accepted = completion.result.accepted.stream;
            } else {
                try std.testing.expectEqual(connect, completion.id);
                try std.testing.expectEqual(@as(usize, 202), completion.user_data);
                connected = completion.result.connected;
            }
        }
        try std.testing.expect(accepted != null and connected != null);
        try std.testing.expectEqual(overlapped, &loop.meta[connect.slot].overlapped);
        try std.testing.expectEqual(connect_buffer, &loop.meta[connect.slot].connect_buffer);
        const client_local = try loop.localAddress(connected.?);
        try std.testing.expect(client_local.getPort() != 0);
        try std.testing.expectEqual(family, familyOf(client_local));
        try std.testing.expectError(error.CapacityExceeded, loop.submitRead(connected.?, &buffer, 0));
        try loop.release(accept);
        try loop.release(connect);
        try loop.close(listener);

        // Both directions exercise the context updated by SO_UPDATE_CONNECT_CONTEXT.
        for ([_]bool{ false, true }) |reverse| {
            const reader = if (reverse) connected.? else accepted.?;
            const writer = if (reverse) accepted.? else connected.?;
            const read = try loop.submitRead(reader, &buffer, 203);
            const write = try loop.submitWrite(writer, "connected", 204);
            for (0..2) |_| {
                const completion = try waitCompletion(&loop);
                if (std.meta.eql(completion.id, read)) {
                    try std.testing.expectEqual(@as(usize, 9), completion.result.read.bytes);
                    try std.testing.expectEqualSlices(u8, "connected", buffer[0..9]);
                } else {
                    try std.testing.expectEqual(write, completion.id);
                    try std.testing.expectEqual(@as(usize, 9), completion.result.write);
                }
                try loop.release(completion.id);
            }
        }
        try std.testing.expect(!failing.has_induced_failure);
    }
}

test "refused active connect closes its private socket and retains operation capacity" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 1,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer cleanupLoop(&loop);
    // Keep the destination port bound without listening so no other test can claim it.
    var destination = try loop.winsock.createSocket(.ip4);
    defer destination.close() catch @panic("Test destination cleanup failed");
    try destination.bind(try tcp.parseAddress("127.0.0.1", 0));
    const address = try destination.localAddress();
    const id = try loop.submitConnect(address, 211);
    const private_socket = loop.socketId(loop.meta[id.slot].socket_index);
    const completion = try waitCompletion(&loop);

    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(@as(usize, 211), completion.user_data);
    try std.testing.expectEqual(error.ConnectionRefused, completion.result.failure);
    try std.testing.expectEqual(@as(usize, 1), loop.winsock.socket_count);
    try std.testing.expectError(error.InvalidHandle, loop.localAddress(private_socket));
    try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(address, 0));
    try std.testing.expectEqual(@as(usize, 1), loop.winsock.socket_count);
    const replacement = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    try std.testing.expectEqual(private_socket.slot, replacement.slot);
    try std.testing.expect(replacement.generation != private_socket.generation);
    try loop.close(replacement);
    try loop.release(id);
    try destination.close();
    try loop.deinit();
}

test "cancel active connect retains storage and transfers ownership if success wins" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 2,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer cleanupLoop(&loop);
    const listener = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    const address = try loop.localAddress(listener);
    const id = try loop.submitConnect(address, 221);
    const index = loop.meta[id.slot].socket_index;
    const private_socket = loop.socketId(index);
    const overlapped = &loop.meta[id.slot].overlapped;
    const connect_buffer = &loop.meta[id.slot].connect_buffer;
    try loop.cancel(id);

    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try std.testing.expectEqual(overlapped, &loop.meta[id.slot].overlapped);
    try std.testing.expectEqual(connect_buffer, &loop.meta[id.slot].connect_buffer);
    try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(address, 0));
    try std.testing.expectError(error.InvalidOperation, loop.release(id));
    try std.testing.expectError(error.InvalidHandle, loop.localAddress(private_socket));
    const completion = try waitCompletion(&loop);
    try std.testing.expectEqual(id, completion.id);
    switch (completion.result) {
        .connected => |stream| {
            try std.testing.expectEqual(private_socket, stream);
            try std.testing.expect((try loop.localAddress(stream)).getPort() != 0);
            try std.testing.expectEqual(@as(usize, 2), loop.winsock.socket_count);
            try loop.close(stream);
        },
        .cancelled => try std.testing.expectEqual(@as(usize, 1), loop.winsock.socket_count),
        else => return error.UnexpectedConnectResult,
    }
    try std.testing.expectEqual(connect_buffer, &loop.meta[id.slot].connect_buffer);
    try std.testing.expectError(error.InvalidOperation, loop.cancel(id));
    try loop.release(id);
    const next = try loop.submitConnect(address, 222);
    try std.testing.expectEqual(id.slot, next.slot);
    try std.testing.expect(next.generation != id.generation);
    try std.testing.expectError(error.InvalidOperation, loop.cancel(id));
    try loop.closeAll();
    const closed = try waitCompletion(&loop);
    try std.testing.expectEqual(next, closed.id);
    try std.testing.expectEqual(Result.cancelled, closed.result);
    try loop.release(next);
}

test "cancel after native success dequeue preserves connected stream ownership" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 2,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer cleanupLoop(&loop);
    const listener = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    const id = try loop.submitConnect(try loop.localAddress(listener), 225);
    var events: [1]iocp.Completion = undefined;
    // Hold a real successful packet between native dequeue and result dispatch to
    // make the CancelIoEx ERROR_NOT_FOUND race deterministic without sleeping.
    const count = try loop.poller.poll(std.time.ns_per_s, &events);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u32, 0), events[0].error_code);
    try std.testing.expectEqual(&loop.meta[id.slot].overlapped, events[0].overlapped.?);
    try loop.cancel(id);
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try std.testing.expectError(error.InvalidOperation, loop.release(id));
    try loop.retire(events[0]);
    const completion = (try loop.takeCompleted()).?;
    try std.testing.expectEqual(id, completion.id);
    const stream = completion.result.connected;
    try loop.release(id);
    try std.testing.expect((try loop.localAddress(stream)).getPort() != 0);
    try std.testing.expectError(error.OpenSockets, loop.deinit());
    try loop.close(stream);
}

test "closeAll retains active connect slot through queued success and native dequeue" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 2,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer cleanupLoop(&loop);
    const listener = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    const address = try loop.localAddress(listener);
    const id = try loop.submitConnect(address, 231);
    const index = loop.meta[id.slot].socket_index;
    const private_socket = loop.socketId(index);
    try loop.closeAll();
    try loop.closeAll();
    try loop.cancel(id);

    try std.testing.expectEqual(@as(usize, 0), loop.winsock.socket_count);
    try std.testing.expectEqual(private_socket.generation, loop.sockets[index].generation);
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try std.testing.expectError(error.InvalidOperation, loop.release(id));
    try std.testing.expectError(error.OutstandingOperations, loop.deinit());
    // Only the listener slot can be reused before the connect packet is dequeued.
    const replacement = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    try std.testing.expectEqual(listener.slot, replacement.slot);
    try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(address, 0));
    const completion = try waitCompletion(&loop);
    try std.testing.expectEqual(id, completion.id);
    try std.testing.expectEqual(Result.cancelled, completion.result);
    try std.testing.expect(loop.sockets[index].generation != private_socket.generation);
    try loop.release(id);
    try loop.close(replacement);
    try loop.deinit();
}

test "active connect capacity rejection rolls back native socket ownership" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 4,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer cleanupLoop(&loop);
    const listener = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    const address = try loop.localAddress(listener);
    const accept = try loop.submitAccept(listener, 241);
    try std.testing.expectError(error.CapacityExceeded, loop.submitConnect(address, 0));
    try std.testing.expectEqual(@as(usize, 2), loop.winsock.socket_count);
    try std.testing.expectEqual(@as(usize, 1), loop.operations.pendingCount());
    const extra = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    const last = try loop.listen(try tcp.parseAddress("127.0.0.1", 0), .{});
    try loop.close(extra);
    try loop.close(last);
    try loop.cancel(accept);
    const completion = try waitCompletion(&loop);
    try std.testing.expectEqual(accept, completion.id);
    try std.testing.expectEqual(Result.cancelled, completion.result);
    try loop.release(accept);
}

test "scheduler wake crosses threads without consuming operation capacity" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var loop = try Loop.init(std.testing.allocator, .{
        .max_sockets = 1,
        .max_operations = 1,
        .event_batch = 1,
    });
    defer cleanupLoop(&loop);
    var wake_error: ?Error = null;
    const Producer = struct {
        fn run(owner: *Loop, result: *?Error) void {
            owner.wake() catch |err| {
                result.* = err;
            };
        }
    };
    const thread = try std.Thread.spawn(.{}, Producer.run, .{ &loop, &wake_error });
    const count = loop.runOnce(std.time.ns_per_s) catch |err| {
        thread.join();
        return err;
    };
    thread.join();

    try std.testing.expectEqual(@as(?Error, null), wake_error);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(?Completion, null), try loop.takeCompleted());
    try std.testing.expectEqual(@as(usize, 1), loop.operations.counts().available);
    try loop.deinit();
    try std.testing.expectError(error.Closed, loop.wake());
}
