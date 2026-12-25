//! Bounded HTTP transport adapter over io-core. Owner-thread calls are serialized.
//! Payloads and worker contexts remain borrowed until poll delivers their result.
//! A close result follows every result borrowing its handle, including file jobs.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("io_core");
const native = core.native;
const t = @import("core/types.zig");
const protocol = @import("core/protocol.zig");
const errors = @import("error.zig");
const Error = errors.Error;
const Executor = @import("runtime/Executor.zig");

const Resource = struct {
    next_free: u32 = t.none,
    generation: u64 = 1,
    kind: enum { free, listener, stream, file, reserved } = .free,
    socket: ?native.Socket = null,
    connecting: bool = false,
    file: ?std.Io.File = null,
    family: t.Address.Family = .ipv4,
    pending: usize = 0,
    closing: bool = false,
    native_closed: bool = false,
    close_queued: bool = false,
    close_error: ?Error = null,
    close_options: t.CloseOptions = .{},
};

const Operation = struct {
    next_free: u32 = t.none,
    generation: u64 = 1,
    state: enum { free, reserved, native, worker, done } = .free,
    request: protocol.Request = undefined,
    result: t.Completion = undefined,
    native_id: ?native.OperationId = null,
    loop: *Loop = undefined,
    file: ?std.Io.File = null,
    file_info: t.FileInfo = .{},
    application_work: ?t.Work = null,
    canceled: bool = false,
    timed_out: bool = false,
    progress: usize = 0,
};

pub const Loop = struct {
    allocator: std.mem.Allocator = undefined,
    runtime: core.IoRuntime = undefined,
    resources: []Resource = &.{},
    operations: []Operation = &.{},
    ordinary_capacity: usize = 0,
    // Free lists contain reusable generations only. Close slots at
    // ordinary_capacity + resource index never enter the operation free list.
    free_resource_head: u32 = t.none,
    free_operation_head: u32 = t.none,
    // Owner-thread counters: closing excludes already queued close results;
    // workers includes submitted ordinary jobs and reserved file-close jobs
    // until finish(), even when cancellation has already been requested.
    closing_count: usize = 0,
    worker_pending_count: usize = 0,
    completed: []u32 = &.{},
    completed_head: usize = 0,
    completed_count: usize = 0,
    executor: ?*Executor = null,
    owns_executor: bool = false,
    worker_client: ?Executor.Client = null,
    files: std.Io.Threaded = undefined,
    initialized: bool = false,
    last_failure: ?errors.Failure = null,
    test_poll_hook: ?*PollFailure = null,
    // Tests bound individual writes to exercise partial completion on every OS.
    test_write_limit: usize = std.math.maxInt(usize),

    /// Initialize at the final address; executor callbacks retain this pointer.
    pub fn init(self: *Loop, allocator: std.mem.Allocator, options: t.Options) Error!void {
        if (options.operations == 0 or options.resources == 0 or options.events == 0) {
            return error.InvalidOptions;
        }
        const selected: t.Backend = switch (builtin.os.tag) {
            .windows => .iocp,
            .linux => .uring,
            .macos, .freebsd => .kqueue,
            else => return error.NotSupported,
        };
        if (options.backend != .auto and options.backend != selected) {
            return error.BackendUnavailable;
        }
        const capacity = try protocol.workerCapacity(options.operations, options.resources);
        self.* = .{ .allocator = allocator, .ordinary_capacity = options.operations };
        var native_options: native.Options = .{
            .max_sockets = options.resources,
            .max_operations = options.operations,
            .event_batch = @min(options.events, 64),
        };
        if (comptime builtin.os.tag == .linux) {
            native_options.same_thread = options.uring_same_thread;
        }
        self.runtime = core.IoRuntime.init(allocator, .{
            .io = native_options,
            .ready_capacity = 1,
        }) catch |err| return mapError(err);
        errdefer self.runtime.deinit() catch unreachable;
        self.resources = try allocator.alloc(Resource, options.resources);
        errdefer allocator.free(self.resources);
        @memset(self.resources, .{});
        for (self.resources, 0..) |*resource, index| {
            resource.next_free = if (index + 1 < self.resources.len) @intCast(index + 1) else t.none;
        }
        self.free_resource_head = 0;
        self.operations = try allocator.alloc(Operation, capacity);
        errdefer allocator.free(self.operations);
        @memset(self.operations, .{});
        for (self.operations[0..self.ordinary_capacity], 0..) |*op, index| {
            op.next_free = if (index + 1 < self.ordinary_capacity) @intCast(index + 1) else t.none;
        }
        self.free_operation_head = 0;
        self.completed = try allocator.alloc(u32, capacity);
        errdefer allocator.free(self.completed);
        self.files = std.Io.Threaded.init(allocator, .{
            .async_limit = .nothing,
            .concurrent_limit = .nothing,
        });
        errdefer self.files.deinit();
        switch (options.executor) {
            .disabled => {},
            .shared => |executor| self.executor = executor,
            .threads => |count| {
                self.executor = try allocator.create(Executor);
                self.owns_executor = true;
                errdefer allocator.destroy(self.executor.?);
                try self.executor.?.init(@import("mem/page_allocator.zig").allocator(), .{
                    .jobs = capacity,
                    .clients = 1,
                    .threads = count,
                    .path_capacity = options.path_capacity,
                });
            },
        }
        errdefer if (self.owns_executor) {
            self.executor.?.deinit() catch unreachable;
            allocator.destroy(self.executor.?);
        };
        if (self.executor) |executor| {
            self.worker_client = try executor.attach(capacity, options.path_capacity, unusedPerform, self, wake);
        }
        self.initialized = true;
    }

    pub fn deinit(self: *Loop) Error!void {
        for (self.resources) |resource| if (resource.kind != .free) return error.Busy;
        for (self.operations) |op| if (op.state != .free) return error.Busy;
        self.runtime.deinit() catch |err| return mapError(err);
        if (self.worker_client) |*client| client.deinit();
        if (self.owns_executor) {
            try self.executor.?.deinit();
            self.allocator.destroy(self.executor.?);
        }
        self.files.deinit();
        self.allocator.free(self.completed);
        self.allocator.free(self.operations);
        self.allocator.free(self.resources);
        self.initialized = false;
    }

    pub fn now(self: *Loop) u64 {
        return self.runtime.now() catch @panic("monotonic clock failed");
    }

    pub fn failure(self: *const Loop) ?errors.Failure {
        return self.last_failure;
    }

    pub fn listen(self: *Loop, address: t.Address, options: t.ListenOptions) Error!t.Handle {
        const h = try self.reserveResource(.listener);
        errdefer self.freeResource(h);
        const socket = self.runtime.listen(try toNative(address), .{ .backlog = options.backlog }) catch |err|
            return self.fail(err);
        self.resources[h.index].socket = socket;
        return h;
    }

    pub fn localAddress(self: *Loop, handle: t.Handle) Error!t.Address {
        const resource = try self.resourceFor(handle);
        const address = self.runtime.localAddress(resource.socket orelse return error.InvalidResource) catch |err|
            return self.fail(err);
        return fromNative(address);
    }

    /// Logical stream reservation; submitConnect creates the actual native socket.
    pub fn openStream(self: *Loop, family: t.Address.Family) Error!t.Handle {
        if (family == .unix) return error.NotSupported;
        const h = try self.reserveResource(.stream);
        self.resources[h.index].family = family;
        return h;
    }

    pub fn accept(self: *Loop, handle: t.Handle, options: t.SubmitOptions) Error!t.OpId {
        const resource = try self.resourceFor(handle);
        if (resource.kind != .listener) return error.InvalidResource;
        const id = try self.reserveOperation(handle, .accept, options);
        errdefer self.rollback(id);
        const op = &self.operations[id.index];
        op.native_id = self.runtime.submitAccept(resource.socket.?, nativeOptions(id, options)) catch |err|
            return self.fail(err);
        op.state = .native;
        return id;
    }

    pub fn connect(self: *Loop, handle: t.Handle, address: t.Address, options: t.SubmitOptions) Error!t.OpId {
        const resource = try self.resourceFor(handle);
        if (resource.kind != .stream or resource.socket != null or resource.connecting) {
            return error.InvalidState;
        }
        if (resource.family != address.family()) return error.InvalidAddress;
        const id = try self.reserveOperation(handle, .connect, options);
        errdefer self.rollback(id);
        const op = &self.operations[id.index];
        op.native_id = self.runtime.submitConnect(try toNative(address), nativeOptions(id, options)) catch |err|
            return self.fail(err);
        resource.connecting = true;
        op.state = .native;
        return id;
    }

    pub fn recv(self: *Loop, handle: t.Handle, buffer: []u8, options: t.SubmitOptions) Error!t.OpId {
        const resource = try self.resourceFor(handle);
        const socket = resource.socket orelse return error.InvalidResource;
        const id = try self.reserveOperation(handle, .recv, options);
        errdefer self.rollback(id);
        const op = &self.operations[id.index];
        op.native_id = self.runtime.submitRead(socket, buffer, nativeOptions(id, options)) catch |err|
            return self.fail(err);
        op.state = .native;
        return id;
    }

    /// One terminal result covers every partial native write and keeps the original deadline.
    pub fn sendAll(self: *Loop, handle: t.Handle, bytes: []const u8, options: t.SubmitOptions) Error!t.OpId {
        const resource = try self.resourceFor(handle);
        const socket = resource.socket orelse return error.InvalidResource;
        const id = try self.reserveOperation(handle, .send, options);
        errdefer self.rollback(id);
        const op = &self.operations[id.index];
        op.request.write_buffer = bytes;
        if (bytes.len == 0) {
            self.finish(id.index, .ok, null, 0);
        } else {
            op.native_id = self.runtime.submitWrite(
                socket,
                self.writeBuffer(op),
                nativeOptions(id, options),
            ) catch |err| return self.fail(err);
            op.state = .native;
        }
        return id;
    }

    pub fn noDelay(self: *Loop, handle: t.Handle, enabled: bool) Error!void {
        const resource = try self.resourceFor(handle);
        const socket = resource.socket orelse return error.InvalidResource;
        // The adapter validates its handle before accessing io-core's native socket slot.
        // IoRuntime owns this slot until the corresponding adapter resource is closed.
        const slot = &self.runtime.loop.sockets[socket.slot];
        const value: i32 = @intFromBool(enabled);
        if (comptime builtin.os.tag == .windows) {
            const abi = @import("native/windows/abi.zig");
            if (abi.setsockopt(slot.socket.nativeHandle() catch |err| return self.fail(err), 6, 1, &value, 4) != 0) {
                return self.fail(error.Unexpected);
            }
        } else {
            const abi = @import("native/unix/abi.zig");
            if (abi.setsockopt(slot.fd, 6, 1, &value, 4) != 0) return self.fail(error.Unexpected);
        }
    }

    pub fn work(self: *Loop, task: t.Work, options: t.SubmitOptions) Error!t.OpId {
        if (self.worker_client == null) return error.ExecutorUnavailable;
        const id = try self.reserveOperation(t.invalid_handle, .work, options);
        errdefer self.rollback(id);
        self.operations[id.index].application_work = task;
        try self.submitWorker(id.index);
        return id;
    }

    pub fn openFileAsync(self: *Loop, path: []const u8, file_options: t.FileOpenOptions, options: t.SubmitOptions) Error!t.OpId {
        if (self.worker_client == null) return error.ExecutorUnavailable;
        try file_options.validate();
        const handle = try self.reserveResource(.reserved);
        errdefer self.freeResource(handle);
        const id = try self.reserveOperation(handle, .open, options);
        errdefer self.rollback(id);
        const op = &self.operations[id.index];
        op.request.path = path;
        op.request.file_options = file_options;
        try self.submitWorker(id.index);
        return id;
    }

    pub fn stat(self: *Loop, handle: t.Handle, options: t.SubmitOptions) Error!t.OpId {
        return self.fileJob(handle, .stat, &.{}, 0, options);
    }

    pub fn readAt(self: *Loop, handle: t.Handle, buffer: []u8, offset: u64, options: t.SubmitOptions) Error!t.OpId {
        return self.fileJob(handle, .read, buffer, offset, options);
    }

    fn fileJob(self: *Loop, handle: t.Handle, kind: t.Kind, buffer: []u8, offset: u64, options: t.SubmitOptions) Error!t.OpId {
        if (self.worker_client == null) return error.ExecutorUnavailable;
        const resource = try self.resourceFor(handle);
        if (resource.kind != .file) return error.InvalidResource;
        const id = try self.reserveOperation(handle, kind, options);
        errdefer self.rollback(id);
        const op = &self.operations[id.index];
        op.file = resource.file;
        op.request.read_buffer = buffer;
        op.request.offset = offset;
        try self.submitWorker(id.index);
        return id;
    }

    pub fn cancel(self: *Loop, id: t.OpId) Error!t.CancelResult {
        if (id.index >= self.ordinary_capacity) return error.StaleOperation;
        const op = &self.operations[id.index];
        if (op.generation != id.generation or op.state == .free) return error.StaleOperation;
        if (op.state == .done) return .already_completed;
        if (op.state == .native) {
            @as(anyerror!void, self.runtime.cancel(op.native_id.?)) catch |err| switch (err) {
                error.InvalidHandle, error.InvalidState, error.InvalidTransition, error.InvalidOperation => return .already_completed,
                else => return self.fail(err),
            };
        } else self.worker_client.?.cancel(id);
        op.canceled = true;
        return .requested;
    }

    pub fn close(self: *Loop, handle: t.Handle, options: t.CloseOptions) Error!void {
        const resource = try self.resourceFor(handle);
        resource.closing = true;
        self.closing_count += 1;
        resource.close_options = options;
        if (options.mode == .cancel) {
            for (self.operations[0..self.ordinary_capacity], 0..) |*op, index| {
                if (op.state != .free and sameHandle(op.request.handle, handle)) {
                    _ = self.cancel(.{ .index = @intCast(index), .generation = op.generation }) catch |err| {
                        self.last_failure = .{ .kind = err };
                        continue;
                    };
                }
            }
            self.closeNative(handle.index);
        }
        self.advanceClose(handle.index);
    }

    /// A finite worker batch and native poll share the same wait budget. Workers
    /// wake the native poller; bounded fallback waits also cover wake failures.
    pub fn poll(self: *Loop, output: []t.Completion, wait: t.Wait) Error!usize {
        if (self.test_poll_hook) |hook| {
            self.test_poll_hook = null;
            self.last_failure = hook.fire();
            return self.last_failure.?.kind;
        }
        if (self.closing_count != 0) {
            for (self.resources, 0..) |resource_value, index| {
                if (resource_value.closing and !resource_value.close_queued) {
                    if (resource_value.close_options.mode == .cancel) self.closeNative(@intCast(index));
                    self.advanceClose(@intCast(index));
                }
            }
        }
        self.expireWorkers();
        self.collectWorkers();
        try self.collectNative();
        var count = self.deliver(output);
        if (count != 0 or output.len == 0) return count;
        const drive = switch (wait) {
            .none => self.runtime.runOnce(0),
            .forever => self.runtime.runOnce(self.foreverWait()),
            .until => |deadline| self.runtime.runOnceUntil(deadline, 20_000_000),
        };
        drive catch |err| return self.fail(err);
        self.expireWorkers();
        self.collectWorkers();
        try self.collectNative();
        count = self.deliver(output);
        return count;
    }

    fn foreverWait(self: *const Loop) ?u64 {
        // Native deadlines bound an otherwise indefinite wait inside IoRuntime.
        // Workers need a fallback because their cross-thread wake can fail;
        // pending closes must also retry native close failures without another event.
        return if (self.worker_pending_count == 0 and self.closing_count == 0) null else 20_000_000;
    }

    fn resourceFor(self: *Loop, handle: t.Handle) Error!*Resource {
        if (handle.index >= self.resources.len) return error.StaleHandle;
        const value = &self.resources[handle.index];
        if (value.kind == .free or value.generation != handle.generation) return error.StaleHandle;
        if (value.closing) return error.Closing;
        return value;
    }

    fn reserveResource(self: *Loop, kind: @FieldType(Resource, "kind")) Error!t.Handle {
        const index = self.free_resource_head;
        if (index == t.none) return error.Capacity;
        const value = &self.resources[index];
        std.debug.assert(value.kind == .free and value.generation != std.math.maxInt(u64));
        self.free_resource_head = value.next_free;
        const generation = value.generation;
        value.* = .{ .kind = kind, .generation = generation };
        return .{ .index = index, .generation = generation };
    }

    fn freeResource(self: *Loop, handle: t.Handle) void {
        const value = &self.resources[handle.index];
        if (value.closing and !value.close_queued) {
            std.debug.assert(self.closing_count != 0);
            self.closing_count -= 1;
        }
        value.* = .{ .generation = value.generation + 1 };
        if (value.generation != std.math.maxInt(u64)) {
            value.next_free = self.free_resource_head;
            self.free_resource_head = handle.index;
        }
    }

    fn reserveOperation(self: *Loop, handle: t.Handle, kind: t.Kind, options: t.SubmitOptions) Error!t.OpId {
        if (handle.index != t.none) _ = try self.resourceFor(handle);
        const index = self.free_operation_head;
        if (index == t.none) return error.Capacity;
        const op = &self.operations[index];
        std.debug.assert(op.state == .free and op.generation != std.math.maxInt(u64));
        self.free_operation_head = op.next_free;
        const id: t.OpId = .{ .index = index, .generation = op.generation };
        op.* = .{
            .generation = id.generation,
            .state = .reserved,
            .loop = self,
            .request = .{ .id = id, .handle = handle, .native = 0, .kind = kind, .options = options },
        };
        if (handle.index != t.none) self.resources[handle.index].pending += 1;
        return id;
    }

    fn recycleOperation(self: *Loop, index: u32) void {
        const op = &self.operations[index];
        op.state = .free;
        if (index < self.ordinary_capacity and op.generation != std.math.maxInt(u64)) {
            op.next_free = self.free_operation_head;
            self.free_operation_head = index;
        }
    }

    fn rollback(self: *Loop, id: t.OpId) void {
        const op = &self.operations[id.index];
        std.debug.assert(op.state == .reserved);
        if (op.request.handle.index != t.none) self.resources[op.request.handle.index].pending -= 1;
        self.recycleOperation(id.index);
    }

    fn submitWorker(self: *Loop, index: usize) Error!void {
        const op = &self.operations[index];
        // Executor only handles a generic callback here; file actions remain owned
        // by this adapter and use the stable operation as their worker context.
        var worker_request = op.request;
        worker_request.kind = .work;
        worker_request.work = .{
            .context = op,
            .run = perform,
            .native_error = if (op.application_work) |task| task.native_error else null,
            .native_domain = if (op.application_work) |task| task.native_domain else null,
        };
        op.result.kind = op.request.kind;
        op.request = worker_request;
        try self.worker_client.?.submit(&op.request);
        op.state = .worker;
        self.worker_pending_count += 1;
    }

    fn perform(raw: ?*anyopaque, _: usize) Error!usize {
        const op: *Operation = @ptrCast(@alignCast(raw.?));
        const kind = op.result.kind;
        const io = op.loop.files.io();
        switch (kind) {
            .work => {
                // The original application callback is stored separately from the
                // executor trampoline so it cannot recursively call itself.
                const task = op.application_work.?;
                return task.run(task.context, 0);
            },
            .open => {
                const options = op.request.file_options;
                const dir = std.Io.Dir.cwd();
                if (options.creation == .open_existing or options.creation == .truncate_existing) {
                    op.file = dir.openFile(io, op.request.path, .{
                        .mode = switch (options.access) {
                            .read => .read_only,
                            .write => .write_only,
                            .read_write => .read_write,
                        },
                    }) catch |err| return mapError(err);
                    if (options.creation == .truncate_existing) {
                        op.file.?.setLength(io, 0) catch |err| {
                            op.file.?.close(io);
                            op.file = null;
                            return mapError(err);
                        };
                    }
                } else {
                    op.file = dir.createFile(io, op.request.path, .{
                        .read = options.access != .write,
                        .truncate = options.creation == .create_always,
                        .exclusive = options.creation == .create_new,
                    }) catch |err| return mapError(err);
                }
                return 0;
            },
            .stat => {
                const info = op.file.?.stat(io) catch |err| return mapError(err);
                op.file_info = .{
                    .size = info.size,
                    .modified = .{
                        .seconds = @intCast(@divFloor(info.mtime.nanoseconds, std.time.ns_per_s)),
                        .nanoseconds = @intCast(@mod(info.mtime.nanoseconds, std.time.ns_per_s)),
                    },
                    .kind = switch (info.kind) {
                        .file => .file,
                        .directory => .directory,
                        else => .other,
                    },
                };
                return 0;
            },
            .read => return op.file.?.readPositional(io, &.{op.request.read_buffer}, op.request.offset) catch |err|
                return mapError(err),
            .close => {
                op.file.?.close(io);
                return 0;
            },
            else => unreachable,
        }
    }

    fn collectWorkers(self: *Loop) void {
        if (self.worker_pending_count == 0) return;
        const client = if (self.worker_client) |*client| client else return;
        var events: [64]protocol.Event = undefined;
        const count = client.poll(&events);
        for (events[0..count]) |event| {
            const op = &self.operations[event.id.index];
            const kind = op.result.kind;
            op.request.kind = kind;
            if (kind == .open and event.status == .ok) {
                const resource_value = &self.resources[op.request.handle.index];
                resource_value.kind = .file;
                resource_value.file = op.file;
            }
            // A successful file open transfers its handle even if cancellation
            // raced it. The owner must receive and close this owned resource.
            const canceled = op.canceled and event.status != .failed and kind != .close and
                !(kind == .open and event.status == .ok);
            self.finish(event.id.index, if (canceled)
                (if (op.timed_out) .timed_out else .canceled)
            else
                event.status, event.library_error, event.bytes);
            op.result.file_info = op.file_info;
            if (kind == .open) {
                if (event.status == .ok) op.result.opened = op.request.handle;
            }
            if (event.native_error != 0 and event.native_domain != null and op.result.failure != null) {
                op.result.failure.?.native = .{ .domain = event.native_domain.?, .code = event.native_error };
            }
        }
    }

    fn writeBuffer(self: *const Loop, op: *const Operation) []const u8 {
        const remaining = op.request.write_buffer[op.progress..];
        if (!builtin.is_test) return remaining;
        return remaining[0..@min(remaining.len, self.test_write_limit)];
    }

    fn collectNative(self: *Loop) Error!void {
        while (self.runtime.takeCompleted() catch |err| return self.fail(err)) |completion| {
            const index: u32 = @intCast(completion.user_data);
            const op = &self.operations[index];
            self.runtime.release(completion.id) catch |err| return self.fail(err);
            op.native_id = null;
            if (op.request.kind == .connect) {
                self.resources[op.request.handle.index].connecting = false;
            }
            var bytes = op.progress;
            var status: t.Status = .ok;
            var err_value: ?Error = null;
            var accepted: ?t.Handle = null;
            var peer: t.Peer = .unknown;
            switch (completion.result) {
                .accepted => |value| {
                    const handle = self.reserveResource(.stream) catch {
                        self.runtime.close(value.stream) catch |err| return self.fail(err);
                        self.finish(index, .failed, error.Capacity, 0);
                        continue;
                    };
                    self.resources[handle.index].socket = value.stream;
                    accepted = handle;
                    peer = fromNative(value.peer).peer();
                },
                .connected => |stream| {
                    const resource_value = &self.resources[op.request.handle.index];
                    resource_value.socket = stream;
                    if (resource_value.closing) self.closeNative(op.request.handle.index);
                },
                .read => |read| switch (read) {
                    .bytes => |count| bytes = count,
                    .eof => status = .eof,
                },
                .write => |count| {
                    op.progress += count;
                    bytes = op.progress;
                    const resource_value = &self.resources[op.request.handle.index];
                    const canceling = resource_value.closing and
                        resource_value.close_options.mode == .cancel;
                    if (bytes < op.request.write_buffer.len and count != 0 and
                        !canceling and !op.canceled)
                    {
                        if (op.request.options.deadline) |deadline| {
                            if (self.now() >= deadline) {
                                self.finish(index, .timed_out, error.TimedOut, bytes);
                                continue;
                            }
                        }
                        op.native_id = self.runtime.submitWrite(
                            resource_value.socket.?,
                            self.writeBuffer(op),
                            nativeOptions(op.request.id, op.request.options),
                        ) catch |err| {
                            self.finish(index, .failed, mapError(err), bytes);
                            continue;
                        };
                        continue;
                    }
                    if (bytes < op.request.write_buffer.len) {
                        status = if (op.canceled or canceling) .canceled else .failed;
                        err_value = if (status == .failed) error.NoProgress else null;
                    }
                },
                .cancelled => status = .canceled,
                .failure => |err| {
                    status = if (err == error.TimedOut) .timed_out else .failed;
                    err_value = mapError(err);
                },
            }
            self.finish(index, status, err_value, bytes);
            op.result.accepted = accepted;
            op.result.peer = peer;
        }
    }

    fn finish(self: *Loop, index: u32, status: t.Status, err_value: ?Error, bytes: usize) void {
        const op = &self.operations[index];
        std.debug.assert(op.state != .free and op.state != .done);
        if (op.state == .worker) {
            std.debug.assert(self.worker_pending_count != 0);
            self.worker_pending_count -= 1;
        }
        op.result = .{
            .id = if (index < self.ordinary_capacity) op.request.id else null,
            .handle = op.request.handle,
            .kind = op.request.kind,
            .tag = op.request.options.tag,
            .status = status,
            .bytes = bytes,
            .failure = if (err_value) |err| .{ .kind = err } else null,
        };
        op.state = .done;
        std.debug.assert(self.completed_count < self.completed.len);
        // Subtract before adding so wrapping does not overflow, even for large capacities.
        const before_wrap = self.completed.len - self.completed_head;
        const tail = if (self.completed_count < before_wrap)
            self.completed_head + self.completed_count
        else
            self.completed_count - before_wrap;
        self.completed[tail] = index;
        self.completed_count += 1;
    }

    fn deliver(self: *Loop, output: []t.Completion) usize {
        var count: usize = 0;
        while (count < output.len and self.completed_count != 0) {
            const index = self.completed[self.completed_head];
            self.completed_head = if (self.completed_head == self.completed.len - 1)
                0
            else
                self.completed_head + 1;
            self.completed_count -= 1;
            const op = &self.operations[index];
            const result = op.result;
            output[count] = result;
            count += 1;
            op.generation += 1;
            self.recycleOperation(index);
            if (result.kind == .close) {
                self.freeResource(result.handle);
            } else if (result.handle.index != t.none) {
                const resource_value = &self.resources[result.handle.index];
                resource_value.pending -= 1;
                if (result.kind == .open and result.opened == null) {
                    self.freeResource(result.handle);
                } else if (resource_value.closing) self.advanceClose(result.handle.index);
            }
        }
        return count;
    }

    fn closeNative(self: *Loop, index: u32) void {
        const value = &self.resources[index];
        if (value.native_closed) return;
        const socket = value.socket orelse return;
        self.runtime.close(socket) catch |err| {
            const mapped = self.fail(err);
            if (value.close_error == null) value.close_error = mapped;
            // POSIX close may consume the slot even when it reports an error;
            // Windows close failures retain ownership. Only an invalid registry
            // handle proves that no further close attempt is needed.
            _ = self.runtime.localAddress(socket) catch |lookup_error| {
                if (lookup_error == error.InvalidHandle) value.native_closed = true;
                return;
            };
            return;
        };
        value.native_closed = true;
    }

    fn advanceClose(self: *Loop, index: u32) void {
        const value = &self.resources[index];
        if (value.pending != 0 or value.close_queued) return;
        if (value.socket != null and !value.native_closed) {
            self.closeNative(index);
            if (!value.native_closed) return;
        }
        const op_index: u32 = @intCast(self.ordinary_capacity + index);
        const op = &self.operations[op_index];
        op.* = .{
            .state = .reserved,
            .loop = self,
            .request = .{
                .id = .{ .index = op_index, .generation = value.generation },
                .handle = .{ .index = index, .generation = value.generation },
                .native = 0,
                .kind = .close,
                .options = .{ .tag = value.close_options.tag },
            },
            .file = value.file,
        };
        value.close_queued = true;
        std.debug.assert(self.closing_count != 0);
        self.closing_count -= 1;
        if (value.file != null) {
            self.submitWorker(op_index) catch @panic("reserved file close job lost");
        } else {
            self.finish(op_index, if (value.close_error != null) .failed else .ok, value.close_error, 0);
        }
    }

    fn expireWorkers(self: *Loop) void {
        if (self.worker_pending_count == 0) return;
        var current: ?u64 = null;
        for (self.operations[0..self.ordinary_capacity]) |*op| {
            if (op.state == .worker and !op.canceled) {
                if (op.request.options.deadline) |deadline| {
                    // Only deadline-bearing workers need time. This scan invokes
                    // no application callbacks, so one fresh snapshot suffices.
                    if (current == null) current = self.now();
                    if (deadline <= current.?) {
                        op.canceled = true;
                        op.timed_out = true;
                        self.worker_client.?.cancel(op.request.id);
                    }
                }
            }
        }
    }

    fn fail(self: *Loop, err: anyerror) Error {
        const mapped = mapError(err);
        self.last_failure = .{ .kind = mapped };
        return mapped;
    }

    fn wake(raw: *anyopaque) void {
        const self: *Loop = @ptrCast(@alignCast(raw));
        self.runtime.loop.wake() catch {};
    }

    fn unusedPerform(_: *protocol.Request, _: []u8) protocol.Event {
        unreachable;
    }
};

fn nativeOptions(id: t.OpId, options: t.SubmitOptions) core.IoRuntime.OperationOptions {
    return .{ .user_data = id.index, .deadline_ns = options.deadline };
}

fn sameHandle(a: t.Handle, b: t.Handle) bool {
    return a.index == b.index and a.generation == b.generation;
}

fn toNative(address: t.Address) Error!native.Address {
    return switch (address) {
        .ip => |endpoint| switch (endpoint.address) {
            .ipv4 => |bytes| .{ .ip4 = .{ .bytes = bytes, .port = endpoint.port } },
            .ipv6 => |value| .{ .ip6 = .{
                .bytes = value.bytes,
                .port = endpoint.port,
                .interface = .{ .index = value.scope_id },
            } },
        },
        .unix_path, .unix_unnamed => error.NotSupported,
    };
}

fn fromNative(address: native.Address) t.Address {
    return switch (address) {
        .ip4 => |value| t.Address.ipv4(value.bytes, value.port),
        .ip6 => |value| t.Address.ipv6Scoped(value.bytes, value.port, value.interface.index),
    };
}

fn mapError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.CapacityExceeded, error.ResourceLimit, error.SystemResources, error.Full => error.Capacity,
        error.InvalidOptions, error.InvalidArgument, error.EmptyBuffer => error.InvalidOptions,
        error.InvalidAddress => error.InvalidAddress,
        error.InvalidHandle => error.StaleHandle,
        error.OperationPending, error.Busy => error.DirectionBusy,
        error.Unsupported => error.NotSupported,
        error.Closed => error.Closing,
        error.TimedOut => error.TimedOut,
        error.Cancelled, error.Canceled => error.Canceled,
        error.ConnectionRefused => error.ConnectionRefused,
        error.ConnectionReset, error.ConnectionAborted => error.ConnectionReset,
        error.BrokenPipe => error.BrokenPipe,
        error.AddressInUse => error.AddressInUse,
        error.AddressNotAvailable => error.AddressNotAvailable,
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        error.FileNotFound => error.NotFound,
        error.PathAlreadyExists => error.AlreadyExists,
        else => error.NativeFailure,
    };
}

/// One-shot owner-thread fault injection for HTTP shutdown recovery tests.
pub const PollFailure = struct {
    pub const Observer = struct {
        context: ?*anyopaque,
        run: *const fn (?*anyopaque) void,
    };
    pub const Options = struct {
        failure: errors.Failure = .{ .kind = error.NativeFailure },
        on_poll: ?Observer = null,
    };
    loop: ?*Loop = null,
    result: errors.Failure = .{ .kind = error.NativeFailure },
    observer: ?Observer = null,
    did_fire: bool = false,

    pub fn install(self: *PollFailure, loop: *Loop, options: Options) Error!void {
        if (self.loop != null) return error.InvalidState;
        if (loop.test_poll_hook != null) return error.Busy;
        self.* = .{ .loop = loop, .result = options.failure, .observer = options.on_poll };
        loop.test_poll_hook = self;
    }

    pub fn fired(self: *const PollFailure) bool {
        return self.did_fire;
    }

    pub fn deinit(self: *PollFailure) void {
        if (self.loop) |loop| {
            if (loop.test_poll_hook == self) loop.test_poll_hook = null;
        }
        self.loop = null;
    }

    fn fire(self: *PollFailure) errors.Failure {
        self.did_fire = true;
        self.loop = null;
        if (self.observer) |observer| observer.run(observer.context);
        return self.result;
    }
};

test "adapter indefinite waits stay untimed unless workers or native closes need recovery" {
    var loop: Loop = .{};
    try std.testing.expectEqual(@as(?u64, null), loop.foreverWait());
    loop.worker_pending_count = 1;
    try std.testing.expectEqual(@as(?u64, 20_000_000), loop.foreverWait());
    loop.worker_pending_count = 2;
    try std.testing.expectEqual(@as(?u64, 20_000_000), loop.foreverWait());
    loop.worker_pending_count = 0;
    try std.testing.expectEqual(@as(?u64, null), loop.foreverWait());
    loop.closing_count = 1;
    try std.testing.expectEqual(@as(?u64, 20_000_000), loop.foreverWait());
    loop.worker_pending_count = 1;
    try std.testing.expectEqual(@as(?u64, 20_000_000), loop.foreverWait());
    loop.closing_count = 0;
    try std.testing.expectEqual(@as(?u64, 20_000_000), loop.foreverWait());
    loop.worker_pending_count = 0;
    try std.testing.expectEqual(@as(?u64, null), loop.foreverWait());
}

test "adapter indefinite waits still expire native deadlines and zero polls remain nonblocking" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 2, .resources = 2 });
    defer loop.deinit() catch unreachable;
    var output: [1]t.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try loop.poll(&output, .none));
    try std.testing.expectEqual(@as(usize, 0), try loop.poll(output[0..0], .forever));

    const listener = try loop.listen(t.Address.loopback(0), .{});
    const id = try loop.accept(listener, .{ .deadline = loop.now() + 1_000_000 });
    var count: usize = 0;
    while (count == 0) count = try loop.poll(&output, .forever);
    try std.testing.expectEqual(id, output[0].id.?);
    try std.testing.expectEqual(t.Status.timed_out, output[0].status);
    try loop.close(listener, .{});
    try (try nextResult(&loop)).check();
}

test "adapter completion queue wraps full arbitrary capacities with segmented FIFO delivery" {
    for ([_]usize{ 1, 3, 5 }) |capacity| {
        const operations = try std.testing.allocator.alloc(Operation, capacity);
        defer std.testing.allocator.free(operations);
        const completed = try std.testing.allocator.alloc(u32, capacity);
        defer std.testing.allocator.free(completed);
        @memset(operations, .{});
        for (operations, 0..) |*op, index| {
            op.next_free = if (index + 1 < capacity) @intCast(index + 1) else t.none;
        }
        var loop: Loop = .{
            .operations = operations,
            .ordinary_capacity = capacity,
            .free_operation_head = 0,
            .completed = completed,
        };
        var output: [2]t.Completion = undefined;
        // Each round is full; segmented drains and a final singleton shift the
        // head through non-power-of-two storage rather than resetting it to zero.
        for (0..4) |round| {
            for (0..capacity) |offset| {
                const id = try loop.reserveOperation(t.invalid_handle, .work, .{
                    .tag = round * capacity + offset,
                });
                loop.finish(id.index, .ok, null, offset);
            }
            try std.testing.expectEqual(capacity, loop.completed_count);
            try std.testing.expectEqual(@as(usize, 0), loop.deliver(output[0..0]));
            var delivered: usize = 0;
            while (delivered < capacity) {
                const count = loop.deliver(&output);
                try std.testing.expectEqual(@min(output.len, capacity - delivered), count);
                for (output[0..count], 0..) |result, offset| {
                    try std.testing.expectEqual(round * capacity + delivered + offset, result.tag);
                    try std.testing.expectEqual(delivered + offset, result.bytes);
                }
                delivered += count;
            }
            const id = try loop.reserveOperation(t.invalid_handle, .work, .{ .tag = 999 });
            loop.finish(id.index, .ok, null, 0);
            try std.testing.expectEqual(@as(usize, 1), loop.deliver(output[0..1]));
            try std.testing.expectEqual(@as(usize, 999), output[0].tag);
            try std.testing.expectEqual(@as(usize, 0), loop.completed_count);
        }
    }
}

test "adapter queues close behind existing results when the final borrow is delivered at wrap" {
    var operations = [_]Operation{ .{}, .{}, .{} };
    operations[0].next_free = 1;
    var resources = [_]Resource{.{ .kind = .stream }};
    var completed: [3]u32 = undefined;
    var loop: Loop = .{
        .operations = &operations,
        .ordinary_capacity = 2,
        .free_operation_head = 0,
        .resources = &resources,
        .completed = &completed,
        .completed_head = 2,
        .free_resource_head = t.none,
    };
    const handle: t.Handle = .{ .index = 0, .generation = 1 };
    const borrow = try loop.reserveOperation(handle, .send, .{ .tag = 11 });
    const unrelated = try loop.reserveOperation(t.invalid_handle, .work, .{ .tag = 22 });
    resources[0].closing = true;
    resources[0].close_options = .{ .tag = 33 };
    loop.closing_count = 1;
    loop.finish(borrow.index, .ok, null, 7);
    loop.finish(unrelated.index, .ok, null, 0);

    var output: [1]t.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 1), loop.deliver(&output));
    try std.testing.expectEqual(@as(usize, 11), output[0].tag);
    try std.testing.expect(resources[0].close_queued);
    try std.testing.expectEqual(@as(usize, 2), loop.completed_count);
    try std.testing.expectEqual(@as(usize, 1), loop.deliver(&output));
    try std.testing.expectEqual(@as(usize, 22), output[0].tag);
    try std.testing.expectEqual(@as(usize, 1), loop.deliver(&output));
    try std.testing.expectEqual(t.Kind.close, output[0].kind);
    try std.testing.expectEqual(@as(usize, 33), output[0].tag);
    try std.testing.expectEqual(@as(usize, 0), loop.completed_count);
    try std.testing.expectEqual(@as(usize, 0), loop.closing_count);
    try std.testing.expectEqual(@as(u64, 2), resources[0].generation);
}

test "adapter reuses ordinary capacity only after terminal results are delivered" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 2, .resources = 2 });
    defer loop.deinit() catch unreachable;
    const first = try loop.openStream(.ipv4);
    const second = try loop.openStream(.ipv4);
    try std.testing.expectError(error.Capacity, loop.openStream(.ipv4));
    const first_id = try loop.reserveOperation(first, .send, .{});
    const second_id = try loop.reserveOperation(second, .send, .{});
    try std.testing.expectError(error.Capacity, loop.reserveOperation(first, .send, .{}));
    loop.rollback(second_id);
    const retried = try loop.reserveOperation(second, .send, .{});
    try std.testing.expectEqual(second_id.index, retried.index);
    loop.finish(first_id.index, .ok, null, 0);
    try std.testing.expectError(error.Capacity, loop.reserveOperation(first, .send, .{}));

    var output: [1]t.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 1), loop.deliver(&output));
    const reused = try loop.reserveOperation(first, .send, .{});
    try std.testing.expectEqual(first_id.index, reused.index);
    try std.testing.expect(reused.generation != first_id.generation);
    try std.testing.expectError(error.StaleOperation, loop.cancel(first_id));
    loop.rollback(reused);
    loop.rollback(retried);
    try loop.close(first, .{});
    try loop.close(second, .{});
    try std.testing.expectError(error.Capacity, loop.openStream(.ipv4));
    for (0..2) |_| try (try nextResult(&loop)).check();
    const replacement = try loop.openStream(.ipv4);
    try std.testing.expectError(error.StaleHandle, loop.localAddress(first));
    try loop.close(replacement, .{});
    try (try nextResult(&loop)).check();
}

test "adapter retires exhausted generations from both free lists" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 1, .resources = 1 });
    defer loop.deinit() catch unreachable;
    const handle = try loop.openStream(.ipv4);
    loop.resources[handle.index].generation = std.math.maxInt(u64) - 1;
    const retiring_handle: t.Handle = .{
        .index = handle.index,
        .generation = std.math.maxInt(u64) - 1,
    };
    loop.operations[0].generation = std.math.maxInt(u64) - 1;
    const id = try loop.reserveOperation(retiring_handle, .send, .{});
    loop.finish(id.index, .ok, null, 0);
    var output: [1]t.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 1), loop.deliver(&output));
    try std.testing.expectError(error.Capacity, loop.reserveOperation(retiring_handle, .send, .{}));
    try loop.close(retiring_handle, .{});
    try (try nextResult(&loop)).check();
    try std.testing.expectError(error.Capacity, loop.openStream(.ipv4));
}

test "adapter failed file open retires its pending close and restores both pools" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{
        .operations = 1,
        .resources = 1,
        .executor = .{ .threads = 1 },
    });
    defer loop.deinit() catch unreachable;
    const id = try loop.openFileAsync("src/mox_io/http_loop.zig/missing", .{}, .{});
    const handle = loop.operations[id.index].request.handle;
    try loop.close(handle, .{ .mode = .drain });
    try std.testing.expectEqual(@as(usize, 1), loop.closing_count);
    try std.testing.expectEqual(@as(usize, 1), loop.worker_pending_count);
    const failed = try nextResult(&loop);
    try std.testing.expectEqual(t.Status.failed, failed.status);
    try std.testing.expect(failed.opened == null);
    try std.testing.expectEqual(@as(usize, 0), loop.closing_count);
    try std.testing.expectEqual(@as(usize, 0), loop.worker_pending_count);
    const replacement = try loop.openStream(.ipv4);
    try std.testing.expectError(error.StaleHandle, loop.close(handle, .{}));
    try loop.close(replacement, .{});
    try (try nextResult(&loop)).check();
}

fn nextResult(loop: *Loop) !t.Completion {
    var output: [1]t.Completion = undefined;
    const deadline = loop.now() + 5_000_000_000;
    while (loop.now() < deadline) {
        if (try loop.poll(&output, .{ .until = deadline }) != 0) return output[0];
    }
    return error.TestTimedOut;
}

test "adapter connects, sends all bytes, receives, and orders close after cancellation" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 8, .resources = 4, .events = 4 });
    defer loop.deinit() catch unreachable;
    const listener = try loop.listen(t.Address.loopback(0), .{});
    const address = try loop.localAddress(listener);
    const client = try loop.openStream(.ipv4);
    _ = try loop.accept(listener, .{ .tag = 1 });
    _ = try loop.connect(client, address, .{ .tag = 2 });
    var peer: ?t.Handle = null;
    for (0..2) |_| {
        const result = try nextResult(&loop);
        try result.check();
        if (result.kind == .accept) peer = result.accepted;
    }
    try loop.noDelay(client, true);
    var buffer: [32]u8 = undefined;
    _ = try loop.recv(peer.?, &buffer, .{ .tag = 3 });
    _ = try loop.sendAll(client, "hello io-core", .{ .tag = 4 });
    for (0..2) |_| {
        const result = try nextResult(&loop);
        try result.check();
        if (result.kind == .recv) try std.testing.expectEqualStrings("hello io-core", buffer[0..result.bytes]);
        if (result.kind == .send) try std.testing.expectEqual(@as(usize, 13), result.bytes);
    }
    _ = try loop.recv(peer.?, &buffer, .{ .tag = 5 });
    try loop.close(peer.?, .{ .tag = 6 });
    const canceled = try nextResult(&loop);
    try std.testing.expectEqual(t.Kind.recv, canceled.kind);
    try std.testing.expectEqual(t.Status.canceled, canceled.status);
    try std.testing.expectEqual(t.Kind.close, (try nextResult(&loop)).kind);
    try loop.close(client, .{});
    try loop.close(listener, .{});
    for (0..2) |_| _ = try nextResult(&loop);
}

test "adapter offloads callbacks and streams files through bounded workers" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{
        .operations = 4,
        .resources = 2,
        .events = 4,
        .executor = .{ .threads = 1 },
    });
    defer loop.deinit() catch unreachable;
    const WorkerCheck = struct {
        owner: usize,
        fn run(raw: ?*anyopaque, _: usize) Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.owner == @import("native/system.zig").threadId()) return error.InvalidState;
            return 17;
        }
    };
    var checked: WorkerCheck = .{ .owner = @import("native/system.zig").threadId() };
    _ = try loop.work(.{ .context = &checked, .run = WorkerCheck.run }, .{ .tag = 11 });
    const worked = try nextResult(&loop);
    try worked.check();
    try std.testing.expectEqual(@as(usize, 17), worked.bytes);
    _ = try loop.openFileAsync("src/mox_io/http_loop.zig", .{}, .{ .tag = 12 });
    const opened = try nextResult(&loop);
    try opened.check();
    const file = opened.opened.?;
    _ = try loop.stat(file, .{});
    const info = try nextResult(&loop);
    try info.check();
    try std.testing.expect(info.file_info.size > 0);
    var buffer: [64]u8 = undefined;
    _ = try loop.readAt(file, &buffer, 0, .{});
    try loop.close(file, .{ .mode = .drain });
    const read = try nextResult(&loop);
    try read.check();
    try std.testing.expect(std.mem.startsWith(u8, buffer[0..read.bytes], "//! Bounded HTTP"));
    try std.testing.expectEqual(t.Kind.close, (try nextResult(&loop)).kind);
}

test "adapter timeout waits for running callback retirement and keeps capacity reserved" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{
        .operations = 1,
        .resources = 1,
        .executor = .{ .threads = 1 },
    });
    defer loop.deinit() catch unreachable;
    const Gate = struct {
        entered: std.atomic.Value(bool) = .init(false),
        released: std.atomic.Value(bool) = .init(false),
        fn run(raw: ?*anyopaque, _: usize) Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.entered.store(true, .release);
            while (!self.released.load(.acquire)) @import("native/sync.zig").Thread.yield();
            return 7;
        }
    };
    var gate: Gate = .{};
    defer gate.released.store(true, .release);
    const task: t.Work = .{ .context = &gate, .run = Gate.run };
    _ = try loop.work(task, .{});
    const wait_until = loop.now() + 5_000_000_000;
    while (!gate.entered.load(.acquire)) {
        if (loop.now() >= wait_until) return error.TestTimedOut;
        @import("native/sync.zig").Thread.yield();
    }
    const UnavailableClock = struct {
        fn read(_: ?*anyopaque) error{ ClockUnavailable, ClockOverflow, ClockRegression }!u64 {
            return error.ClockUnavailable;
        }
    };
    // An untimed worker remains valid even when no fresh clock is available.
    const original_clock = loop.runtime.clock;
    loop.runtime.clock = .{ .read = UnavailableClock.read };
    loop.expireWorkers();
    loop.runtime.clock = original_clock;
    try std.testing.expect(!loop.operations[0].canceled);

    loop.operations[0].request.options.deadline = loop.now();
    var output: [1]t.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try loop.poll(&output, .none));
    try std.testing.expectError(error.Capacity, loop.work(task, .{}));
    gate.released.store(true, .release);
    const result = try nextResult(&loop);
    try std.testing.expectEqual(t.Status.timed_out, result.status);
    try std.testing.expectEqual(@as(usize, 7), result.bytes);
}

test "adapter reserves file close while all ordinary operation slots are occupied" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{
        .operations = 1,
        .resources = 1,
        .executor = .{ .threads = 1 },
    });
    defer loop.deinit() catch unreachable;
    _ = try loop.openFileAsync("src/mox_io/http_loop.zig", .{}, .{});
    const file = (try nextResult(&loop)).opened.?;
    _ = try loop.stat(file, .{});
    try loop.close(file, .{ .mode = .drain, .tag = 19 });
    try std.testing.expectEqual(t.Kind.stat, (try nextResult(&loop)).kind);
    // Delivering stat schedules the reserved file-close job even though no
    // ordinary job remains. It stays counted until its worker result retires.
    try std.testing.expectEqual(@as(usize, 0), loop.closing_count);
    try std.testing.expectEqual(@as(usize, 1), loop.worker_pending_count);
    const closed = try nextResult(&loop);
    try closed.check();
    try std.testing.expectEqual(t.Kind.close, closed.kind);
    try std.testing.expectEqual(@as(usize, 19), closed.tag);
    try std.testing.expectEqual(@as(usize, 0), loop.worker_pending_count);
    try std.testing.expectError(error.StaleHandle, loop.stat(file, .{}));
}

test "adapter closes listener and connecting stream without losing completions" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 2, .resources = 3 });
    defer loop.deinit() catch unreachable;
    const listener = try loop.listen(t.Address.loopback(0), .{});
    const address = try loop.localAddress(listener);
    const client = try loop.openStream(.ipv4);
    _ = try loop.accept(listener, .{});
    _ = try loop.connect(client, address, .{});
    try loop.close(client, .{});
    try loop.close(listener, .{});
    var remaining: usize = 4;
    while (remaining != 0) {
        const result = try nextResult(&loop);
        remaining -= 1;
        if (result.accepted) |accepted| {
            try loop.close(accepted, .{});
            remaining += 1;
        }
    }
}

test "adapter retires consumed native closes and reports the error without closing a reused slot" {
    for ([_]t.CloseMode{ .cancel, .drain }) |mode| {
        var loop: Loop = undefined;
        try loop.init(std.testing.allocator, .{ .operations = 2, .resources = 3 });
        defer loop.deinit() catch unreachable;
        const listener = try loop.listen(t.Address.loopback(0), .{});
        const stale_socket = loop.resources[listener.index].socket.?;

        // Simulate a close that consumed ownership before the adapter observed
        // its error. Reuse the slot to catch retries against the old generation.
        try loop.runtime.close(stale_socket);
        const replacement = try loop.runtime.listen(try toNative(t.Address.loopback(0)), .{});
        defer loop.runtime.close(replacement) catch unreachable;
        try std.testing.expectEqual(stale_socket.slot, replacement.slot);
        try loop.close(listener, .{ .mode = mode, .tag = 42 });

        const closed = try nextResult(&loop);
        try std.testing.expectEqual(t.Kind.close, closed.kind);
        try std.testing.expectEqual(@as(usize, 42), closed.tag);
        try std.testing.expectEqual(t.Status.failed, closed.status);
        try std.testing.expectError(error.StaleHandle, closed.check());
        try std.testing.expectError(error.StaleHandle, loop.localAddress(listener));
        _ = try loop.runtime.localAddress(replacement);
        var output: [2]t.Completion = undefined;
        try std.testing.expectEqual(@as(usize, 0), try loop.poll(&output, .none));
    }
}

test "adapter rejects concurrent connects on one stream with spare native capacity" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 4, .resources = 5 });
    defer loop.deinit() catch unreachable;
    const listener = try loop.listen(t.Address.loopback(0), .{});
    const address = try loop.localAddress(listener);
    const client = try loop.openStream(.ipv4);
    _ = try loop.accept(listener, .{});
    const connected_id = try loop.connect(client, address, .{});
    try std.testing.expectError(error.InvalidState, loop.connect(client, address, .{}));

    var peer: ?t.Handle = null;
    for (0..2) |_| {
        const result = try nextResult(&loop);
        try result.check();
        if (result.kind == .accept) peer = result.accepted;
        if (result.kind == .connect) {
            try std.testing.expectEqual(connected_id, result.id.?);
        }
    }
    try std.testing.expectError(error.InvalidState, loop.connect(client, address, .{}));
    try loop.close(client, .{});
    try loop.close(peer.?, .{});
    try loop.close(listener, .{});
    for (0..3) |_| {
        const result = try nextResult(&loop);
        try std.testing.expectEqual(t.Kind.close, result.kind);
        try result.check();
    }
}

test "adapter permits a new connect after a failed native connect" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 4, .resources = 4 });
    defer loop.deinit() catch unreachable;
    const original_listener = try loop.listen(t.Address.loopback(0), .{});
    const address = try loop.localAddress(original_listener);
    try loop.close(original_listener, .{});
    try (try nextResult(&loop)).check();
    const client = try loop.openStream(.ipv4);
    _ = try loop.connect(client, address, .{});
    const failed = try nextResult(&loop);
    try std.testing.expectEqual(t.Kind.connect, failed.kind);
    try std.testing.expectEqual(t.Status.failed, failed.status);
    try std.testing.expectError(error.ConnectionRefused, failed.check());

    const listener = try loop.listen(address, .{});
    _ = try loop.accept(listener, .{});
    _ = try loop.connect(client, address, .{});
    var peer: ?t.Handle = null;
    for (0..2) |_| {
        const result = try nextResult(&loop);
        try result.check();
        if (result.kind == .accept) peer = result.accepted;
    }
    try loop.close(client, .{});
    try loop.close(peer.?, .{});
    try loop.close(listener, .{});
    for (0..3) |_| try (try nextResult(&loop)).check();
}

fn testConnectedPair(loop: *Loop) !struct { client: t.Handle, peer: t.Handle } {
    const listener = try loop.listen(t.Address.loopback(0), .{});
    const client = try loop.openStream(.ipv4);
    _ = try loop.accept(listener, .{});
    _ = try loop.connect(client, try loop.localAddress(listener), .{});
    var peer: ?t.Handle = null;
    for (0..2) |_| {
        const result = try nextResult(loop);
        try result.check();
        if (result.kind == .accept) peer = result.accepted;
    }
    try loop.close(listener, .{});
    try (try nextResult(loop)).check();
    return .{ .client = client, .peer = peer.? };
}

fn testLimitSocketBuffer(loop: *Loop, handle: t.Handle, direction: enum { send, recv }) !void {
    const socket = loop.resources[handle.index].socket.?;
    const slot = &loop.runtime.loop.sockets[socket.slot];
    const size: i32 = 8192;
    const result = if (comptime builtin.os.tag == .windows)
        @import("native/windows/abi.zig").setsockopt(
            try slot.socket.nativeHandle(),
            0xffff,
            if (direction == .send) 0x1001 else 0x1002,
            &size,
            @sizeOf(i32),
        )
    else
        @import("native/unix/abi.zig").setsockopt(
            slot.fd,
            if (builtin.os.tag == .linux) 1 else 0xffff,
            if (builtin.os.tag == .linux)
                (if (direction == .send) @as(i32, 7) else 8)
            else
                (if (direction == .send) @as(i32, 0x1001) else 0x1002),
            &size,
            @sizeOf(i32),
        );
    try std.testing.expectEqual(@as(i32, 0), result);
}

test "adapter drains a large send completely before delivering exactly one close" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 4, .resources = 4 });
    defer loop.deinit() catch unreachable;
    const pair = try testConnectedPair(&loop);

    // Force partial writes without reducing SO_SNDBUF to one write. On FreeBSD,
    // waiting for a delayed ACK per chunk can exhaust the test deadline.
    loop.test_write_limit = 8192;
    const payload = try std.testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer std.testing.allocator.free(payload);
    for (payload, 0..) |*byte, index| byte.* = @truncate(index *% 31 +% (index / 251));
    const deadline = loop.now() + 15_000_000_000;
    _ = try loop.sendAll(pair.client, payload, .{ .deadline = deadline, .tag = 51 });
    try loop.close(pair.client, .{ .mode = .drain, .tag = 52 });
    try std.testing.expectError(error.Closing, loop.sendAll(pair.client, "late", .{}));
    var buffer: [64 * 1024]u8 = undefined;
    _ = try loop.recv(pair.peer, &buffer, .{ .deadline = deadline });

    var received: usize = 0;
    var sends: usize = 0;
    var closes: usize = 0;
    var eof = false;
    errdefer std.debug.print(
        "Drain failed: received={d}/{d}, sends={d}, closes={d}, eof={}\n",
        .{ received, payload.len, sends, closes, eof },
    );
    var output: [4]t.Completion = undefined;
    while (!eof or closes == 0) {
        if (loop.now() >= deadline) return error.TestTimedOut;
        const count = try loop.poll(&output, .{ .until = deadline });
        for (output[0..count]) |result| {
            try result.check();
            switch (result.kind) {
                .recv => {
                    if (result.status == .eof) {
                        eof = true;
                    } else {
                        try std.testing.expect(result.bytes > 0);
                        try std.testing.expect(received + result.bytes <= payload.len);
                        try std.testing.expectEqualSlices(
                            u8,
                            payload[received..][0..result.bytes],
                            buffer[0..result.bytes],
                        );
                        received += result.bytes;
                        _ = try loop.recv(pair.peer, &buffer, .{ .deadline = deadline });
                    }
                },
                .send => {
                    sends += 1;
                    try std.testing.expectEqual(@as(usize, 0), closes);
                    try std.testing.expectEqual(payload.len, result.bytes);
                    try std.testing.expectEqual(@as(usize, 51), result.tag);
                },
                .close => {
                    closes += 1;
                    try std.testing.expectEqual(@as(usize, 1), sends);
                    try std.testing.expectEqual(@as(usize, 52), result.tag);
                },
                else => return error.UnexpectedCompletion,
            }
        }
    }
    try std.testing.expectEqual(payload.len, received);
    try std.testing.expectEqual(@as(usize, 1), sends);
    try std.testing.expectEqual(@as(usize, 1), closes);
    try std.testing.expectEqual(@as(usize, 0), try loop.poll(&output, .none));
    try loop.close(pair.peer, .{});
    try (try nextResult(&loop)).check();
}

test "adapter stops a logical send when a completed prefix reaches its deadline" {
    const Fake = struct {
        fn read(context: ?*anyopaque) error{ ClockUnavailable, ClockOverflow, ClockRegression }!u64 {
            const value: *u64 = @ptrCast(@alignCast(context.?));
            return value.*;
        }
    };
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 4, .resources = 4 });
    defer loop.deinit() catch unreachable;
    const pair = try testConnectedPair(&loop);
    var clock_value = loop.now();
    loop.runtime.clock = .{ .context = &clock_value, .read = Fake.read };
    loop.test_write_limit = 1;
    const deadline = clock_value + 1;
    _ = try loop.sendAll(pair.client, "ab", .{ .deadline = deadline });
    try loop.close(pair.client, .{ .mode = .drain });

    // Complete only the first native write before advancing the logical clock.
    // Its success is preserved, but it cannot authorize another expired suffix.
    const wait_until = @import("time.zig").wallTimeMs() + 5000;
    while (loop.runtime.loop.operations.counts().completed == 0) {
        if (@import("time.zig").wallTimeMs() >= wait_until) return error.TestTimedOut;
        _ = try loop.runtime.loop.runOnce(0);
    }
    clock_value = deadline;
    try loop.collectNative();
    const sent = try nextResult(&loop);
    try std.testing.expectEqual(t.Kind.send, sent.kind);
    try std.testing.expectEqual(t.Status.timed_out, sent.status);
    try std.testing.expectEqual(@as(usize, 1), sent.bytes);
    try std.testing.expectError(error.TimedOut, sent.check());
    try std.testing.expectEqual(@as(usize, 0), loop.runtime.active_operations);
    const closed = try nextResult(&loop);
    try std.testing.expectEqual(t.Kind.close, closed.kind);
    try closed.check();
    try loop.close(pair.peer, .{});
    try (try nextResult(&loop)).check();
}

test "adapter drain keeps the absolute deadline when resubmitting partial writes" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 4, .resources = 4 });
    defer loop.deinit() catch unreachable;
    const pair = try testConnectedPair(&loop);
    try testLimitSocketBuffer(&loop, pair.client, .send);
    try testLimitSocketBuffer(&loop, pair.peer, .recv);
    loop.test_write_limit = 8192;
    const payload = try std.testing.allocator.alloc(u8, 32 * 1024 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 0x5a);
    const deadline = loop.now() + 5_000_000_000;
    const id = try loop.sendAll(pair.client, payload, .{ .deadline = deadline });
    try loop.close(pair.client, .{ .mode = .drain });

    // Observe a resubmitted suffix while it still owns a native operation. The
    // native deadline must remain the original absolute value, with no refresh
    // after partial progress. Cancel explicitly because Windows may buffer a
    // whole native write before its deadline, even while the peer does not read.
    var output: [1]t.Completion = undefined;
    while (loop.operations[id.index].progress == 0) {
        if (loop.now() >= deadline) return error.TestTimedOut;
        try std.testing.expectEqual(@as(usize, 0), try loop.poll(&output, .none));
    }
    try std.testing.expect(loop.operations[id.index].progress < payload.len);
    try std.testing.expect(loop.operations[id.index].native_id != null);
    try std.testing.expectEqual(@as(?u64, deadline), loop.runtime.deadlines.nextDeadline());
    try std.testing.expectEqual(t.CancelResult.requested, try loop.cancel(id));
    const sent = try nextResult(&loop);
    try std.testing.expectEqual(t.Kind.send, sent.kind);
    try std.testing.expectEqual(t.Status.canceled, sent.status);
    try std.testing.expect(sent.bytes < payload.len);
    const closed = try nextResult(&loop);
    try std.testing.expectEqual(t.Kind.close, closed.kind);
    try closed.check();
    try loop.close(pair.peer, .{});
    try (try nextResult(&loop)).check();
}

test "adapter reports a consumed close after its canceled borrowers retire" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 2, .resources = 3 });
    defer loop.deinit() catch unreachable;
    const listener = try loop.listen(t.Address.loopback(0), .{});
    _ = try loop.accept(listener, .{ .tag = 61 });
    try loop.runtime.close(loop.resources[listener.index].socket.?);
    try loop.close(listener, .{ .tag = 62 });
    const accepted = try nextResult(&loop);
    try std.testing.expectEqual(t.Kind.accept, accepted.kind);
    try std.testing.expectEqual(t.Status.canceled, accepted.status);
    const closed = try nextResult(&loop);
    try std.testing.expectEqual(t.Kind.close, closed.kind);
    try std.testing.expectEqual(@as(usize, 62), closed.tag);
    try std.testing.expectError(error.StaleHandle, closed.check());
    var output: [1]t.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try loop.poll(&output, .none));
}

test "adapter connect submission failure leaves the stream available for retry" {
    var loop: Loop = undefined;
    try loop.init(std.testing.allocator, .{ .operations = 2, .resources = 2 });
    defer loop.deinit() catch unreachable;
    const listener = try loop.listen(t.Address.loopback(0), .{});
    const client = try loop.openStream(.ipv4);
    const address = try loop.localAddress(listener);
    const occupied = try loop.runtime.listen(try toNative(t.Address.loopback(0)), .{});
    try std.testing.expectError(error.Capacity, loop.connect(client, address, .{}));
    try std.testing.expectError(error.Capacity, loop.connect(client, address, .{}));
    try loop.runtime.close(occupied);

    _ = try loop.connect(client, address, .{});
    const connected = try nextResult(&loop);
    try std.testing.expectEqual(t.Kind.connect, connected.kind);
    try connected.check();
    try loop.close(client, .{});
    try loop.close(listener, .{});
    for (0..2) |_| try (try nextResult(&loop)).check();
}

test "adapter scopes same-thread io_uring setup to Linux and preserves default migration" {
    try std.testing.expect(!@as(t.Options, .{}).uring_same_thread);
    for ([_]bool{ false, true }) |same_thread| {
        var loop: Loop = undefined;
        try loop.init(std.testing.allocator, .{
            .operations = 2,
            .resources = 2,
            .uring_same_thread = same_thread,
        });
        defer loop.deinit() catch unreachable;
        if (comptime builtin.os.tag == .linux) {
            try std.testing.expectEqual(same_thread, loop.runtime.loop.options.same_thread);
        }
        var output: [1]t.Completion = undefined;
        try std.testing.expectEqual(@as(usize, 0), try loop.poll(&output, .none));
    }
}
