//! Documented Winsock overlapped I/O and batched IOCP completion harvesting.

const win_abi = @import("abi.zig");
const t = @import("../../core/types.zig");
const c = @import("../../core/protocol.zig");
const w = @import("system.zig");
const Arena = @import("../../mem/Arena.zig");
const Layout = @import("../../mem/layout.zig").Layout;
const Error = @import("../../error.zig").Error;
const Queue = @import("../../core/queue.zig").Queue;
const LocalSchedule = @import("../completion_schedule.zig");
const Blocking = @import("../../runtime/ExecutorLease.zig");
const file = @import("file_worker.zig");

const Driver = @This();

// Owner-managed completion storage.
port: w.Handle,
contexts: []Context,
resources: []Resource,
entries: []Entry,
path: []u16,
completed: Queue(c.Event),
schedule: CompletionSchedule = .{},

// Blocking file control operations publish into the same completion stream.
workers: Blocking = undefined,
requests: []c.Request,
close_requests: []c.Request,

last_error: i32 = 0,
counters: c.NativeStats = .{},
wake_posted: u32 = 0,

pub const capabilities: c.Capabilities = .{ .native_files = true, .file_workers = true };

pub const Overlapped = win_abi.Overlapped;

const Entry = win_abi.Entry;
const WsaBuffer = win_abi.WsaBuffer;
const Guid = win_abi.Guid;

// Winsock extension entry points are cached per adopted socket.
const AcceptEx = *const fn (
    usize,
    usize,
    *anyopaque,
    u32,
    u32,
    u32,
    *u32,
    *Overlapped,
) callconv(.winapi) w.Bool;
const ConnectEx = *const fn (
    usize,
    *const anyopaque,
    i32,
    ?*const anyopaque,
    u32,
    ?*u32,
    *Overlapped,
) callconv(.winapi) w.Bool;

const accept_guid: Guid = .{
    .a = 0xb5367df1,
    .b = 0xcbac,
    .c = 0x11cf,
    .d = .{ 0x95, 0xca, 0, 0x80, 0x5f, 0x48, 0xa1, 0x92 },
};

const connect_guid: Guid = .{
    .a = 0x25a207b9,
    .b = 0xddf3,
    .c = 0x4660,
    .d = .{ 0x8e, 0xe9, 0x76, 0xe5, 0x8c, 0x74, 0x06, 0x3e },
};

const Resource = struct { accept_ex: ?AcceptEx = null, connect_ex: ?ConnectEx = null };

const Context = struct {
    // OVERLAPPED storage stays pinned until its completion packet is harvested.
    overlapped: Overlapped = .{},
    request: ?*c.Request = null,
    active: bool = false,
    buffer: WsaBuffer = undefined,
    flags: u32 = 0,
    address: [128]u8 align(8) = @splat(0),
    address_length: i32 = 128,
    accept_buffer: [288]u8 = undefined,
    accepted: usize = t.invalid_native,
    transferred: u32 = 0,
};

// Shared native bindings used by the completion driver.
pub const CreateIoCompletionPort = win_abi.CreateIoCompletionPort;
pub const GetQueuedCompletionStatusEx = win_abi.GetQueuedCompletionStatusEx;
pub const PostQueuedCompletionStatus = win_abi.PostQueuedCompletionStatus;
pub const CancelIoEx = win_abi.CancelIoEx;
pub const ReadFile = win_abi.ReadFile;
pub const RtlNtStatusToDosError = win_abi.RtlNtStatusToDosError;
pub const WSAStartup = win_abi.WSAStartup;
pub const WSACleanup = win_abi.WSACleanup;
pub const WSAGetLastError = win_abi.WSAGetLastError;
pub const WSASocketW = win_abi.WSASocketW;
pub const closesocket = win_abi.closesocket;
pub const bind = win_abi.bind;
pub const listen = win_abi.listen;
pub const getsockname = win_abi.getsockname;
pub const getpeername = win_abi.getpeername;
pub const setsockopt = win_abi.setsockopt;
pub const WSAIoctl = win_abi.WSAIoctl;
pub const WSARecv = win_abi.WSARecv;
pub const WSASend = win_abi.WSASend;
pub const WSARecvFrom = win_abi.WSARecvFrom;
pub const WSASendTo = win_abi.WSASendTo;

pub fn layout(sizer: *Layout, options: t.Options) Error!void {
    try sizer.add(Context, options.operations);
    try sizer.add(Resource, options.resources);
    try sizer.add(Entry, options.events);
    try sizer.add(u16, options.path_capacity);
    try sizer.add(c.Event, options.operations);
    try sizer.add(c.Request, options.resources);
    try Blocking.layout(sizer, options);
}

pub fn init(self: *Driver, arena: *Arena, options: t.Options, requests: []c.Request) Error!void {
    var data: [512]u8 align(8) = undefined;
    if (WSAStartup(0x202, &data) != 0) {
        return error.BackendUnavailable;
    }
    errdefer _ = WSACleanup();
    const port = CreateIoCompletionPort(
        w.invalid_handle,
        null,
        0,
        1,
    ) orelse return error.NativeFailure;
    errdefer _ = w.CloseHandle(port);
    self.* = .{
        .port = port,
        .contexts = try arena.allocate(Context, options.operations),
        .resources = try arena.allocate(Resource, options.resources),
        .entries = try arena.allocate(Entry, options.events),
        .path = try arena.allocate(u16, options.path_capacity),
        .completed = .{ .storage = try arena.allocate(c.Event, options.operations) },
        .requests = requests,
        .close_requests = try arena.allocate(c.Request, options.resources),
    };
    for (self.contexts) |*context| {
        context.* = .{};
    }
    for (self.resources) |*resource| {
        resource.* = .{};
    }
    try self.workers.init(arena, options, file.work, self, wakeThunk);
    self.counters.workers = self.workers.workerCount();
    self.counters.shared_executor = self.workers.isShared();
}

pub fn deinit(self: *Driver) void {
    self.workers.deinit();
    _ = w.CloseHandle(self.port);
    _ = WSACleanup();
}

pub fn attach(self: *Driver, handle: t.Handle, native: usize, _: t.ResourceKind) Error!void {
    if (CreateIoCompletionPort(@ptrFromInt(native), self.port, handle.index, 0) == null) {
        self.last_error = @bitCast(w.GetLastError());
        return error.NativeFailure;
    }
    self.resources[handle.index] = .{};
}

pub fn detach(self: *Driver, handle: t.Handle, native: usize, kind: t.ResourceKind) c.CloseResult {
    if (kind == .file and self.workers.workerCount() != 0) {
        const request = &self.close_requests[handle.index];
        request.* = .{
            .id = .{
                .index = @intCast(self.requests.len + handle.index),
                .generation = handle.generation,
            },
            .handle = handle,
            .native = native,
            .kind = .close,
            .options = .{},
        };
        self.workers.submit(request) catch @panic("reserved file close was rejected");
        self.counters.worker_jobs +|= 1;
        return .{ .pending = true };
    }
    return closeNative(native, kind);
}

pub fn closeNative(native: usize, kind: t.ResourceKind) c.CloseResult {
    const success = if (kind == .file) w.CloseHandle(@ptrFromInt(native)) != 0 else closesocket(
        native,
    ) == 0;
    return .{
        .closed = success,
        .native_error = if (success)
            0
        else if (kind == .file)
            @bitCast(w.GetLastError())
        else
            WSAGetLastError(),
    };
}

const Outcome = @import("../../error.zig").Outcome;
const Failure = @import("../../error.zig").Failure;

fn socketFailure(code: i32) Failure {
    return .{
        .kind = @import("error.zig").winsock(code),
        .native = .{ .domain = .winsock, .code = code },
    };
}

fn closeFailed(native: usize, failure: Failure) Outcome(usize) {
    _ = closesocket(native);
    return .{ .failure = failure };
}

pub fn socket(
    kind: t.ResourceKind,
    family: t.Address.Family,
    address: ?t.Address,
    backlog: u32,
) Error!usize {
    return socketResult(kind, family, address, backlog).unwrap();
}

pub fn socketResult(
    kind: t.ResourceKind,
    family: t.Address.Family,
    address: ?t.Address,
    backlog: u32,
) Outcome(usize) {
    // IOCP stream extensions do not support Unix endpoints.
    if (family == .unix) {
        return .{ .failure = .{ .kind = error.NotSupported } };
    }
    const fd = WSASocketW(
        if (family == .ipv4) 2 else 23,
        if (kind == .udp) 2 else 1,
        if (kind == .udp) 17 else 6,
        null,
        0,
        0x81,
    );
    if (fd == t.invalid_native) {
        return .{ .failure = socketFailure(WSAGetLastError()) };
    }
    if (address) |value| {
        var storage: [128]u8 align(8) = undefined;
        const length = encode(value, &storage) catch |err| return closeFailed(fd, .{ .kind = err });
        if (bind(fd, &storage, length) != 0) {
            return closeFailed(fd, socketFailure(WSAGetLastError()));
        }
    }
    if (kind == .listener and listen(
        fd,
        @intCast(@min(backlog, 0x7fffffff)),
    ) != 0) {
        return closeFailed(fd, socketFailure(WSAGetLastError()));
    }
    return .{ .value = fd };
}

pub fn openFileResult(self: *Driver, path: []const u8, options: t.FileOpenOptions) Outcome(usize) {
    const scratch: [*]u8 = @ptrCast(self.path.ptr);
    return file.openFileResult(path, options, scratch[0 .. self.path.len * 2]);
}

fn addressResult(native: usize, peer: bool) Outcome(t.Address) {
    var storage: [128]u8 align(8) = undefined;
    var length: i32 = storage.len;
    const code = if (peer) getpeername(native, &storage, &length) else getsockname(
        native,
        &storage,
        &length,
    );
    if (code != 0) {
        return .{ .failure = socketFailure(WSAGetLastError()) };
    }
    if (length < 2 or length > storage.len) {
        return .{ .failure = .{ .kind = error.InvalidAddress } };
    }
    const value = @import("address.zig").decodeSlice(storage[0..@intCast(length)]) orelse return .{
        .failure = .{ .kind = error.InvalidAddress },
    };
    return .{ .value = value };
}

pub fn localAddress(native: usize) Error!t.Address {
    return localAddressResult(native).unwrap();
}

pub fn localAddressResult(native: usize) Outcome(t.Address) {
    return addressResult(native, false);
}

pub fn peerAddressResult(native: usize) Outcome(t.Address) {
    return addressResult(native, true);
}

pub const socketControl = @import("socket_options.zig").perform;

pub fn noDelay(native: usize, enabled: bool) Error!void {
    return noDelayResult(native, enabled).unwrap();
}

pub fn noDelayResult(native: usize, enabled: bool) Outcome(void) {
    const value: i32 = @intFromBool(enabled);
    if (setsockopt(native, 6, 1, &value, 4) != 0) {
        return .{ .failure = socketFailure(WSAGetLastError()) };
    }
    return .{ .value = {} };
}

fn controlValue(self: *Driver, comptime T: type, result: Outcome(T)) Error!T {
    return switch (result) {
        .value => |value| value,
        .failure => |failure| {
            self.last_error = if (failure.native) |native| native.code else 0;
            return failure.kind;
        },
    };
}

fn extension(self: *Driver, comptime T: type, fd: usize, guid: *const Guid) Error!T {
    var pointer: T = undefined;
    var count: u32 = 0;
    if (WSAIoctl(
        fd,
        0xc8000006,
        guid,
        @sizeOf(Guid),
        @ptrCast(&pointer),
        @sizeOf(T),
        &count,
        null,
        null,
    ) != 0) {
        self.last_error = WSAGetLastError();
        return error.NativeFailure;
    }
    return pointer;
}

fn ensureConnectBound(
    self: *Driver,
    native: usize,
    family: t.Address.Family,
    storage: *align(8) [128]u8,
) Error!void {
    var length: i32 = storage.len;
    if (getsockname(native, storage, &length) == 0) {
        return;
    }

    // ConnectEx requires a bound socket. getsockname reports WSAEINVAL if unbound.
    const code = WSAGetLastError();
    if (code != win_abi.WSAEINVAL) {
        self.last_error = code;
        return error.NativeFailure;
    }

    const unspecified = if (family == .ipv4) t.Address.any(0) else t.Address.any6(0);
    const bind_length = try encode(unspecified, storage);
    if (bind(native, storage, bind_length) != 0) {
        self.last_error = WSAGetLastError();
        return error.NativeFailure;
    }
}

/// Borrow one stable OVERLAPPED context per admitted operation. Immediate native
/// success still awaits its completion packet; never recycle the context on return.
pub fn submit(self: *Driver, request: *c.Request) Error!void {
    self.last_error = 0;
    self.counters.submissions +|= 1;
    if (request.kind == .work or request.kind == .sync or request.kind == .open or
        request.kind == .stat)
    {
        try self.workers.submit(request);
        self.counters.worker_jobs +|= 1;
        return;
    }

    const context = &self.contexts[request.id.index];
    if (context.active) {
        @panic("overlapped context reused while active");
    }
    context.overlapped = .{};
    context.request = request;
    context.active = true;
    context.flags = 0;
    context.address_length = 128;
    context.accepted = t.invalid_native;
    context.transferred = 0;
    errdefer context.active = false;

    const reading = request.kind == .recv or request.kind == .read or request.kind == .recv_from;
    const buffer = if (reading) request.read_buffer else @constCast(request.write_buffer);
    context.buffer = .{ .length = @intCast(@min(buffer.len, 0xffffffff)), .pointer = buffer.ptr };
    var result: i32 = 0;
    switch (request.kind) {
        .recv => result = WSARecv(
            request.native,
            &context.buffer,
            1,
            null,
            &context.flags,
            &context.overlapped,
            null,
        ),
        .send => result = WSASend(
            request.native,
            &context.buffer,
            1,
            null,
            0,
            &context.overlapped,
            null,
        ),
        .recv_from => result = WSARecvFrom(
            request.native,
            &context.buffer,
            1,
            &context.transferred,
            &context.flags,
            &context.address,
            &context.address_length,
            &context.overlapped,
            null,
        ),
        .send_to => {
            context.address_length = @intCast(try encode(request.address, &context.address));
            result = WSASendTo(
                request.native,
                &context.buffer,
                1,
                null,
                0,
                &context.address,
                context.address_length,
                &context.overlapped,
                null,
            );
        },
        .accept => {
            const resource = &self.resources[request.handle.index];
            const accept_ex = resource.accept_ex orelse try self.extension(
                AcceptEx,
                request.native,
                &accept_guid,
            );
            resource.accept_ex = accept_ex;
            const family = (try self.controlValue(
                t.Address,
                localAddressResult(request.native),
            )).family();
            context.accepted = try self.controlValue(usize, socketResult(
                .tcp,
                family,
                null,
                0,
            ));
            if (accept_ex(
                request.native,
                context.accepted,
                &context.accept_buffer,
                0,
                144,
                144,
                &context.transferred,
                &context.overlapped,
            ) == 0) {
                result = -1;
            }
        },
        .connect => {
            const resource = &self.resources[request.handle.index];
            const connect_ex = resource.connect_ex orelse try self.extension(
                ConnectEx,
                request.native,
                &connect_guid,
            );
            resource.connect_ex = connect_ex;
            try self.ensureConnectBound(
                request.native,
                request.address.family(),
                &context.address,
            );
            context.address_length = @intCast(try encode(request.address, &context.address));
            if (connect_ex(
                request.native,
                &context.address,
                context.address_length,
                null,
                0,
                null,
                &context.overlapped,
            ) == 0) {
                result = -1;
            }
        },
        .read, .write => {
            context.overlapped.offset = @truncate(request.offset);
            context.overlapped.offset_high = @truncate(request.offset >> 32);
            const success = if (request.kind == .read)
                ReadFile(
                    @ptrFromInt(request.native),
                    buffer.ptr,
                    context.buffer.length,
                    null,
                    &context.overlapped,
                )
            else
                w.WriteFile(
                    @ptrFromInt(request.native),
                    buffer.ptr,
                    context.buffer.length,
                    null,
                    &context.overlapped,
                );
            if (success == 0) {
                self.last_error = @bitCast(w.GetLastError());
                if (self.last_error == 38 and request.kind == .read) {
                    // Immediate EOF produces no IOCP packet and is completed locally.
                    context.active = false;
                    self.queue(.{ .id = request.id, .status = .eof });
                    return;
                }
                if (self.last_error != 997) {
                    return error.NativeFailure;
                }
            }
            return;
        },
        else => return error.BackendUnavailable,
    }
    if (result != 0) {
        self.last_error = WSAGetLastError();
        if (self.last_error == 10040 and request.kind == .recv_from) {
            context.active = false;
            self.queue(.{
                .id = request.id,
                .bytes = @min(context.transferred, buffer.len),
                .peer = readPeer(context),
                .truncated = true,
            });
            return;
        }
        if (self.last_error != 997) {
            if (request.kind == .accept and context.accepted != t.invalid_native) {
                // Transfer failed AcceptEx ownership to Loop's retryable cleanup path.
                context.active = false;
                self.queue(.{
                    .id = request.id,
                    .status = .failed,
                    .native_error = self.last_error,
                    .native_domain = .winsock,
                    .accepted_native = context.accepted,
                });
                context.accepted = t.invalid_native;
                return;
            }
            return error.NativeFailure;
        }
    }
    // Synchronous success still produces a packet; never complete it twice.
}

pub fn cancel(self: *Driver, id: t.OpId) void {
    // CancelIoEx requests cancellation; the completion packet still owns retirement.
    self.counters.cancellations +|= 1;
    if (self.requests[id.index].kind == .work or self.requests[id.index].kind == .sync or
        self.requests[id.index].kind == .open or self.requests[id.index].kind == .stat)
    {
        self.workers.cancel(id);
        return;
    }

    const context = &self.contexts[id.index];
    if (context.active) {
        _ = CancelIoEx(@ptrFromInt(context.request.?.native), &context.overlapped);
    }
}

/// Thread-safe coalesced wake; the completion port must outlive every caller.
/// Only consumption of its sentinel packet rearms another posted notification.
pub fn wake(self: *Driver) void {
    // Keep at most one unconsumed wake packet in the port.
    if (@atomicRmw(u32, &self.wake_posted, .Xchg, 1, .acq_rel) != 0) {
        return;
    }
    if (PostQueuedCompletionStatus(
        self.port,
        0,
        ~@as(usize, 0),
        null,
    ) == 0) {
        @panic("IOCP wake failed");
    }
}

fn wakeThunk(context: *anyopaque) void {
    const self: *Driver = @ptrCast(@alignCast(context));
    self.wake();
}

fn queue(self: *Driver, event: c.Event) void {
    if (!self.completed.push(event)) {
        @panic("IOCP completion reservation lost");
    }
    self.counters.completions +|= 1;
}

const NativeBatch = struct {
    count: usize,
    woke: bool = false,
};

// Keep the scheduling policy independent of the native dequeue boundary for tests.
const CompletionSchedule = struct {
    native_first: bool = false,
    local: LocalSchedule = .{},

    fn harvest(self: *CompletionSchedule, sources: anytype, output: []c.Event) usize {
        return self.local.harvest(sources, output);
    }

    fn poll(
        self: *CompletionSchedule,
        sources: anytype,
        output: []c.Event,
        duration: ?u64,
    ) Error!usize {
        if (output.len == 0) {
            return 0;
        }
        // Alternating whole-poll priority also works with a single output slot:
        // native packets get a turn every two polls, each local source every four.
        const native_first = self.native_first;
        self.native_first = !native_first;
        if (!native_first) {
            const present = self.harvest(sources, output);
            if (present != 0) {
                return present;
            }
        }
        // Do not wait while local work is ready, or dequeue after consuming local
        // events: a native error must not discard events already removed locally.
        const native = try sources.pollNative(output, 0);
        const present = native.count + self.harvest(sources, output[native.count..]);
        if (present != 0 or native.woke or duration == 0) {
            return present;
        }
        const waited = try sources.pollNative(output, duration);
        return waited.count + self.harvest(sources, output[waited.count..]);
    }
};

pub fn harvestWorkers(self: *Driver, output: []c.Event) usize {
    const count = self.workers.poll(output);
    self.counters.completions +|= count;
    return count;
}

pub fn harvestCompleted(self: *Driver, output: []c.Event) usize {
    var count: usize = 0;
    while (count < output.len) {
        output[count] = self.completed.pop() orelse break;
        count += 1;
    }
    return count;
}

/// Alternate local and native completion priority, including single-event batches.
/// Only wait on the completion port after a nonblocking pass finds no ready work.
pub fn poll(self: *Driver, output: []c.Event, duration: ?u64) Error!usize {
    self.counters.polls +|= 1;
    return self.schedule.poll(self, output, duration);
}

// Round positive nanoseconds up so sub-millisecond waits do not become busy polls.
fn pollNative(self: *Driver, output: []c.Event, duration: ?u64) Error!NativeBatch {
    const milliseconds: u32 = if (duration) |ns| @intCast(@min(
        ns / 1_000_000 + @intFromBool(ns % 1_000_000 != 0),
        0xfffffffe,
    )) else 0xffffffff;
    var count: u32 = 0;
    if (GetQueuedCompletionStatusEx(
        self.port,
        self.entries.ptr,
        @intCast(@min(self.entries.len, output.len)),
        &count,
        milliseconds,
        0,
    ) == 0) {
        self.last_error = @bitCast(w.GetLastError());
        if (self.last_error == 258) {
            return .{ .count = 0 };
        }
        return error.NativeFailure;
    }
    var emitted: usize = 0;
    var woke = false;
    for (self.entries[0..count]) |entry| {
        const overlapped = entry.overlapped orelse {
            @atomicStore(u32, &self.wake_posted, 0, .release);
            self.counters.wakeups +|= 1;
            woke = true;
            continue;
        };

        // Recover the fixed context from the stable OVERLAPPED address rather than
        // allocate a packet wrapper or search active operations for every completion.
        const context: *Context = @alignCast(@fieldParentPtr("overlapped", overlapped));
        if (!context.active) {
            @panic("unexpected IOCP completion");
        }
        const request = context.request.?;
        // Batched entries carry NTSTATUS, not the thread's last Win32 error value.
        const native_error: u32 = if (entry.internal == 0) 0 else RtlNtStatusToDosError(
            @truncate(entry.internal),
        );
        var event: c.Event = .{
            .id = request.id,
            .bytes = entry.bytes,
            .native_error = @bitCast(native_error),
            .native_domain = .win32,
        };
        if (native_error == 995) {
            event.status = .canceled;
        } else if (native_error == 38) {
            event.status = .eof;
        } else if (native_error != 0) {
            event.status = .failed;
        }
        if (request.kind == .recv_from and (native_error == 10040 or native_error == 234)) {
            event.status = .ok;
            event.bytes = @min(entry.bytes, request.read_buffer.len);
            event.truncated = true;
        }
        if (event.status == .ok) {
            switch (request.kind) {
                .accept => {
                    var listener = request.native;
                    // AcceptEx sockets inherit listener context only after explicit promotion.
                    if (setsockopt(
                        context.accepted,
                        0xffff,
                        0x700b,
                        &listener,
                        @sizeOf(usize),
                    ) != 0) {
                        event.status = .failed;
                        event.native_error = WSAGetLastError();
                        event.native_domain = .winsock;
                    } else {
                        event.accepted_native = context.accepted;
                        var length: i32 = 128;
                        if (getpeername(context.accepted, &context.address, &length) == 0) {
                            context.address_length = length;
                            event.peer = readPeer(context);
                        }
                    }
                },
                .connect => if (setsockopt(
                    request.native,
                    0xffff,
                    0x7010,
                    null,
                    0,
                ) != 0) {
                    event.status = .failed;
                    event.native_error = WSAGetLastError();
                    event.native_domain = .winsock;
                },
                .recv, .read => if (event.bytes == 0) {
                    event.status = .eof;
                },
                .recv_from => {
                    event.peer = readPeer(context);
                    event.truncated = event.truncated or context.flags & 0x8000 != 0;
                },
                else => {},
            }
        }
        if (request.kind == .accept) {
            // Even failed or canceled completions must return their socket for retirement.
            event.accepted_native = context.accepted;
        }
        context.active = false;
        context.accepted = t.invalid_native;
        output[emitted] = event;
        emitted += 1;
        self.counters.completions +|= 1;
    }
    return .{ .count = emitted, .woke = woke };
}

pub fn stats(self: *const Driver) c.NativeStats {
    return self.counters;
}

fn encode(address: t.Address, storage: *[128]u8) Error!i32 {
    return @intCast(try @import("../socket_address.zig").encode(address, storage));
}

const decodePeerSlice = @import("../socket_address.zig").decodePeerSlice;

fn readPeer(context: *const Context) t.Peer {
    if (context.address_length < 2 or context.address_length > context.address.len) {
        return .unknown;
    }
    return decodePeerSlice(context.address[0..@intCast(context.address_length)]) orelse .unknown;
}

// Model executor and IOCP boundaries without threads, clocks, or Windows handles.
const TestCompletionSources = struct {
    workers: []const c.Event = &.{},
    completed: []const c.Event = &.{},
    native: []const c.Event = &.{},
    after_wait: []const c.Event = &.{},
    wake: bool = false,
    fail_native: bool = false,
    waited: bool = false,
    wait_duration: ?u64 = 0,

    fn drain(events: *[]const c.Event, output: []c.Event) usize {
        const count = @min(events.len, output.len);
        @memcpy(output[0..count], events.*[0..count]);
        events.* = events.*[count..];
        return count;
    }

    pub fn harvestWorkers(self: *TestCompletionSources, output: []c.Event) usize {
        return drain(&self.workers, output);
    }

    pub fn harvestCompleted(self: *TestCompletionSources, output: []c.Event) usize {
        return drain(&self.completed, output);
    }

    fn pollNative(
        self: *TestCompletionSources,
        output: []c.Event,
        duration: ?u64,
    ) Error!NativeBatch {
        if (self.fail_native) {
            return error.NativeFailure;
        }
        self.wait_duration = duration;
        self.waited = self.waited or duration != 0;
        const woke = self.wake;
        self.wake = false;
        const events = if (duration != 0) &self.after_wait else &self.native;
        return .{ .count = drain(events, output), .woke = woke };
    }
};

test "continuous local EOF cannot starve pending IOCP cancellation with one output slot" {
    const testing = @import("std").testing;
    const eof: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .status = .eof };
    const canceled: c.Event = .{
        .id = .{ .index = 2, .generation = 1 },
        .status = .canceled,
        .native_error = 995,
        .native_domain = .win32,
    };
    var sources: TestCompletionSources = .{ .completed = &.{eof}, .native = &.{canceled} };
    var schedule: CompletionSchedule = .{};
    var output: [3]c.Event = undefined;
    var counts: [3]usize = undefined;

    counts[0] = try schedule.poll(&sources, output[0..1], 0);
    sources.completed = &.{eof};
    counts[1] = try schedule.poll(&sources, output[1..2], 0);
    sources.native = &.{canceled};
    counts[2] = try schedule.poll(&sources, output[2..3], 0);

    try testing.expectEqualSlices(usize, &.{ 1, 1, 1 }, &counts);
    try testing.expectEqualDeep([_]c.Event{ eof, canceled, eof }, output);
}

test "worker and native completions cannot starve local EOF with one output slot" {
    const testing = @import("std").testing;
    const worker: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .bytes = 7 };
    const eof: c.Event = .{ .id = .{ .index = 2, .generation = 1 }, .status = .eof };
    const native: c.Event = .{ .id = .{ .index = 3, .generation = 1 }, .bytes = 9 };
    var sources: TestCompletionSources = .{
        .workers = &.{worker},
        .completed = &.{eof},
        .native = &.{native},
    };
    var schedule: CompletionSchedule = .{};
    var output: [3]c.Event = undefined;
    var counts: [3]usize = undefined;

    counts[0] = try schedule.poll(&sources, output[0..1], 0);
    sources.workers = &.{worker};
    counts[1] = try schedule.poll(&sources, output[1..2], 0);
    sources.native = &.{native};
    counts[2] = try schedule.poll(&sources, output[2..3], 0);

    try testing.expectEqualSlices(usize, &.{ 1, 1, 1 }, &counts);
    try testing.expectEqualDeep([_]c.Event{ worker, native, eof }, output);
}

test "small output batches preserve every native event amid continuous local EOF" {
    const testing = @import("std").testing;
    const eof: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .status = .eof };
    const first: c.Event = .{ .id = .{ .index = 2, .generation = 1 }, .bytes = 2 };
    const second: c.Event = .{ .id = .{ .index = 3, .generation = 1 }, .bytes = 3 };
    const third: c.Event = .{ .id = .{ .index = 4, .generation = 1 }, .bytes = 4 };
    var sources: TestCompletionSources = .{
        .completed = &.{ eof, eof },
        .native = &.{ first, second, third },
    };
    var schedule: CompletionSchedule = .{};
    var output: [8]c.Event = undefined;
    var counts: [4]usize = undefined;

    counts[0] = try schedule.poll(&sources, output[0..2], 0);
    sources.completed = &.{ eof, eof };
    counts[1] = try schedule.poll(&sources, output[2..4], 0);
    counts[2] = try schedule.poll(&sources, output[4..6], 0);
    counts[3] = try schedule.poll(&sources, output[6..8], 0);

    try testing.expectEqualSlices(usize, &.{ 2, 2, 2, 1 }, &counts);
    try testing.expectEqualDeep(
        @as([]const c.Event, &.{ eof, eof, first, second, eof, eof, third }),
        @as([]const c.Event, output[0..7]),
    );
}

test "native-first polling delivers ready local EOF without waiting" {
    const testing = @import("std").testing;
    const eof: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .status = .eof };
    var sources: TestCompletionSources = .{ .completed = &.{eof} };
    var schedule: CompletionSchedule = .{ .native_first = true };
    var output: [1]c.Event = undefined;

    const count = try schedule.poll(&sources, &output, null);

    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqualDeep(eof, output[0]);
    try testing.expect(!sources.waited);
}

test "IOCP wake sentinel ends an otherwise idle indefinite poll" {
    const testing = @import("std").testing;
    var sources: TestCompletionSources = .{ .wake = true };
    var schedule: CompletionSchedule = .{};
    var output: [1]c.Event = undefined;

    const count = try schedule.poll(&sources, &output, null);

    try testing.expectEqual(@as(usize, 0), count);
    try testing.expect(!sources.waited);
}

test "native dequeue failure leaves local EOF available for the next poll" {
    const testing = @import("std").testing;
    const eof: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .status = .eof };
    var sources: TestCompletionSources = .{ .completed = &.{eof}, .fail_native = true };
    var schedule: CompletionSchedule = .{ .native_first = true };
    var output: [1]c.Event = undefined;

    try testing.expectError(error.NativeFailure, schedule.poll(&sources, &output, 0));
    sources.fail_native = false;
    const count = try schedule.poll(&sources, &output, 0);

    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqualDeep(eof, output[0]);
}

test "empty output preserves both local and native events" {
    const testing = @import("std").testing;
    const eof: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .status = .eof };
    const native: c.Event = .{ .id = .{ .index = 2, .generation = 1 }, .bytes = 5 };
    var sources: TestCompletionSources = .{ .completed = &.{eof}, .native = &.{native} };
    var schedule: CompletionSchedule = .{};
    var output: [2]c.Event = undefined;

    const empty = try schedule.poll(&sources, output[0..0], 0);
    const local_count = try schedule.poll(&sources, output[0..1], 0);
    const native_count = try schedule.poll(&sources, output[1..2], 0);

    try testing.expectEqual(@as(usize, 0), empty);
    try testing.expectEqual(@as(usize, 1), local_count);
    try testing.expectEqual(@as(usize, 1), native_count);
    try testing.expectEqualDeep([_]c.Event{ eof, native }, output);
}

test "idle polling forwards the requested timeout to the native wait" {
    const testing = @import("std").testing;
    const native: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .bytes = 5 };
    var sources: TestCompletionSources = .{ .after_wait = &.{native} };
    var schedule: CompletionSchedule = .{};
    var output: [1]c.Event = undefined;

    const count = try schedule.poll(&sources, &output, 5_000_000);

    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqualDeep(native, output[0]);
    try testing.expectEqual(@as(?u64, 5_000_000), sources.wait_duration);
}
