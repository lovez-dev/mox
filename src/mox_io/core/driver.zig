//! Private completion driver protocol. Drivers and requests never move after init.
//! Successful submission borrows request buffers until exactly one retirement
//! event. Cancellation is only a request; it does not end the borrow. Except for
//! wake, calls belong to the Loop owner. Batch failures are reported per request.

const builtin = @import("builtin");
const t = @import("values.zig");
const protocol = @import("protocol.zig");
const errors = @import("../error.zig");
const native_error = @import("../native/error_mapping.zig");

const Error = errors.Error;
const Failure = errors.Failure;
const Outcome = errors.Outcome;

pub const Driver = struct {
    context: *anyopaque,
    vtable: *const VTable,
    last_failure: ?Failure = null,
    // Fault injection has no production storage and never replaces native driver state.
    test_poll_hook: if (builtin.is_test) ?PollHook else void = if (builtin.is_test) null else {},

    const PollHook = struct {
        context: ?*anyopaque,
        run: *const fn (?*anyopaque) Failure,
    };

    /// Native controls return diagnostics before cleanup can overwrite thread-local codes.
    /// Every callback uses the owner thread except wake; the context address is stable.
    pub const VTable = struct {
        attach: *const fn (*anyopaque, t.Handle, usize, t.ResourceKind) Outcome(void),
        detach: *const fn (*anyopaque, t.Handle, usize, t.ResourceKind) protocol.CloseResult,
        submitBatch: *const fn (*anyopaque, []const *protocol.Request, []?Failure) void,
        cancel: *const fn (*anyopaque, t.OpId) void,
        poll: *const fn (*anyopaque, []protocol.Event, ?u64) Outcome(usize),
        wake: *const fn (*anyopaque) void,
        stats: *const fn (*const anyopaque) protocol.NativeStats,
        capabilities: *const fn (*const anyopaque) protocol.Capabilities,
        deinit: *const fn (*anyopaque) void,
        openFile: *const fn (*anyopaque, []const u8, t.FileOpenOptions) Outcome(usize),
        socket: *const fn (t.ResourceKind, t.Address.Family, ?t.Address, u32) Outcome(usize),
        closeNative: *const fn (usize, t.ResourceKind) protocol.CloseResult,
        localAddress: *const fn (usize) Outcome(t.Address),
        peerAddress: *const fn (usize) Outcome(t.Address),
        noDelay: *const fn (usize, bool) Outcome(void),
        socketControl: *const fn (usize, @import("socket_options.zig").Command) Outcome(i32),
    };

    /// Borrow native driver state without allocating or copying it. The generated adapter
    /// table is static; native must remain alive and unmoved until deinit finishes.
    pub fn bind(comptime Native: type, native: *Native) Driver {
        const adapter = struct {
            fn cast(context: *anyopaque) *Native {
                return @ptrCast(@alignCast(context));
            }

            fn castConst(context: *const anyopaque) *const Native {
                return @ptrCast(@alignCast(context));
            }

            // Fallback adapters use the code already saved by the native driver, not a fresh
            // errno/GetLastError read that unrelated cleanup may have changed.
            fn failed(native_driver: *const Native, err: Error) Failure {
                return native_error.capture(native_driver.last_error, err, null);
            }

            fn attach(
                context: *anyopaque,
                handle: t.Handle,
                value: usize,
                kind: t.ResourceKind,
            ) Outcome(void) {
                const driver = cast(context);
                driver.attach(handle, value, kind) catch |err|
                    return .{ .failure = failed(driver, err) };
                return .{ .value = {} };
            }

            fn detach(
                context: *anyopaque,
                handle: t.Handle,
                value: usize,
                kind: t.ResourceKind,
            ) protocol.CloseResult {
                return cast(context).detach(handle, value, kind);
            }

            fn submitBatch(
                context: *anyopaque,
                requests: []const *protocol.Request,
                failures: []?Failure,
            ) void {
                const driver = cast(context);
                for (requests, failures) |request, *failure| {
                    failure.* = null;
                    driver.submit(request) catch |err| {
                        failure.* = failed(driver, err);
                    };
                }
            }

            fn cancel(context: *anyopaque, id: t.OpId) void {
                cast(context).cancel(id);
            }

            fn poll(context: *anyopaque, output: []protocol.Event, duration: ?u64) Outcome(usize) {
                const driver = cast(context);
                const count = driver.poll(output, duration) catch |err|
                    return .{ .failure = failed(driver, err) };
                return .{ .value = count };
            }

            fn wake(context: *anyopaque) void {
                cast(context).wake();
            }

            fn stats(context: *const anyopaque) protocol.NativeStats {
                return castConst(context).stats();
            }

            fn capabilities(context: *const anyopaque) protocol.Capabilities {
                var value: protocol.Capabilities = if (@hasDecl(Native, "capabilities"))
                    Native.capabilities
                else
                    .{};
                const counters = castConst(context).stats();
                value.ipv4 = true;
                value.ipv6 = true;
                value.unix_stream = @import("builtin").os.tag != .windows;
                value.file_workers = counters.workers != 0 or counters.shared_executor;
                value.registered_files = counters.fixed_file_capacity != 0;
                return value;
            }

            fn deinit(context: *anyopaque) void {
                cast(context).deinit();
            }

            fn openFile(
                context: *anyopaque,
                path: []const u8,
                options: t.FileOpenOptions,
            ) Outcome(usize) {
                const driver = cast(context);
                if (@hasDecl(Native, "openFileResult")) {
                    return driver.openFileResult(path, options);
                }
                const value = driver.openFile(path, options) catch |err|
                    return .{ .failure = failed(driver, err) };
                return .{ .value = value };
            }

            fn socket(
                kind: t.ResourceKind,
                family: t.Address.Family,
                address: ?t.Address,
                backlog: u32,
            ) Outcome(usize) {
                if (@hasDecl(Native, "socketResult")) {
                    return Native.socketResult(kind, family, address, backlog);
                }
                const value = Native.socket(kind, family, address, backlog) catch |err| return .{
                    .failure = .{ .kind = err },
                };
                return .{ .value = value };
            }

            fn localAddress(value: usize) Outcome(t.Address) {
                if (@hasDecl(Native, "localAddressResult")) {
                    return Native.localAddressResult(value);
                }
                const address = Native.localAddress(value) catch |err| return .{
                    .failure = .{ .kind = err },
                };
                return .{ .value = address };
            }

            fn peerAddress(value: usize) Outcome(t.Address) {
                if (@hasDecl(Native, "peerAddressResult")) {
                    return Native.peerAddressResult(value);
                }
                return .{ .failure = .{ .kind = error.NotSupported } };
            }

            fn socketControl(
                value: usize,
                command: @import("socket_options.zig").Command,
            ) Outcome(i32) {
                if (@hasDecl(Native, "socketControl")) {
                    return Native.socketControl(value, command);
                }
                return .{ .failure = .{ .kind = error.NotSupported } };
            }

            fn noDelay(value: usize, enabled: bool) Outcome(void) {
                if (@hasDecl(Native, "noDelayResult")) {
                    return Native.noDelayResult(value, enabled);
                }
                Native.noDelay(value, enabled) catch |err| return .{ .failure = .{ .kind = err } };
                return .{ .value = {} };
            }

            const vtable: VTable = .{
                .attach = @This().attach,
                .detach = @This().detach,
                .submitBatch = @This().submitBatch,
                .cancel = @This().cancel,
                .poll = @This().poll,
                .wake = @This().wake,
                .stats = @This().stats,
                .capabilities = @This().capabilities,
                .deinit = @This().deinit,
                .openFile = @This().openFile,
                .socket = @This().socket,
                .closeNative = Native.closeNative,
                .localAddress = @This().localAddress,
                .peerAddress = @This().peerAddress,
                .noDelay = @This().noDelay,
                .socketControl = @This().socketControl,
            };
        };
        return .{ .context = native, .vtable = &adapter.vtable };
    }

    // Successful controls deliberately preserve the last failure, including through
    // cleanup, so callers can still inspect the diagnostic that caused unwinding.
    fn receive(self: *Driver, comptime T: type, result: Outcome(T)) Error!T {
        return switch (result) {
            .value => |value| value,
            .failure => |failure| {
                self.last_failure = failure;
                return failure.kind;
            },
        };
    }

    /// Attach a native resource to a generation-checked Loop handle. The caller retains
    /// cleanup responsibility when attachment fails.
    pub fn attach(self: *Driver, handle: t.Handle, native: usize, kind: t.ResourceKind) Error!void {
        return self.receive(void, self.vtable.attach(self.context, handle, native, kind));
    }

    /// Begin native release only after dependent requests retire. A pending result
    /// requires a later close event; it is not permission to recycle the handle.
    pub fn detach(
        self: Driver,
        handle: t.Handle,
        native: usize,
        kind: t.ResourceKind,
    ) protocol.CloseResult {
        return self.vtable.detach(self.context, handle, native, kind);
    }

    /// failures has one entry per request. Null admits exactly one retirement event;
    /// a failure admits none. Neither outcome may leave the failure entry uninitialized.
    pub fn submitBatch(
        self: *Driver,
        requests: []const *protocol.Request,
        failures: []?Failure,
    ) void {
        self.vtable.submitBatch(self.context, requests, failures);
        for (failures) |failure| {
            if (failure) |value| {
                self.last_failure = value;
            }
        }
    }

    pub fn submit(self: *Driver, request: *protocol.Request) Error!void {
        const requests = [_]*protocol.Request{request};
        var failures: [1]?Failure = undefined;
        self.submitBatch(&requests, &failures);
        if (failures[0]) |failure| {
            return failure.kind;
        }
    }

    /// Request termination without releasing request storage or its borrowed buffers.
    pub fn cancel(self: Driver, id: t.OpId) void {
        self.vtable.cancel(self.context, id);
    }

    /// Fill caller-owned event storage; duration is relative nanoseconds (null blocks,
    /// zero does not wait). Events retire native buffer access, not public result slots.
    pub fn poll(self: *Driver, output: []protocol.Event, duration: ?u64) Error!usize {
        if (builtin.is_test) {
            if (self.test_poll_hook) |hook| {
                self.test_poll_hook = null;
                return self.receive(usize, .{ .failure = hook.run(hook.context) });
            }
        }
        return self.receive(usize, self.vtable.poll(self.context, output, duration));
    }

    /// Cross-thread notification only. The driver and its OS wake handle must remain
    /// alive until this call returns; producers must join before driver destruction.
    pub fn wake(self: *Driver) void {
        self.vtable.wake(self.context);
    }

    pub fn stats(self: Driver) protocol.NativeStats {
        return self.vtable.stats(self.context);
    }

    pub fn capabilities(self: Driver) protocol.Capabilities {
        return self.vtable.capabilities(self.context);
    }

    /// Destroy native state after every request and external wake producer has retired.
    pub fn deinit(self: Driver) void {
        self.vtable.deinit(self.context);
    }

    /// Synchronous setup open. The returned descriptor belongs to the caller until
    /// attachment succeeds; retain the path only for the duration of this call.
    pub fn openFile(self: *Driver, path: []const u8, options: t.FileOpenOptions) Error!usize {
        return self.receive(usize, self.vtable.openFile(self.context, path, options));
    }

    pub fn socket(
        self: *Driver,
        kind: t.ResourceKind,
        family: t.Address.Family,
        address: ?t.Address,
        backlog: u32,
    ) Error!usize {
        return self.receive(usize, self.vtable.socket(kind, family, address, backlog));
    }

    /// Release an unattached descriptor during setup rollback; no public close event
    /// is generated. The result states whether native ownership was actually released.
    pub fn closeNative(self: Driver, native: usize, kind: t.ResourceKind) protocol.CloseResult {
        return self.vtable.closeNative(native, kind);
    }

    pub fn localAddress(self: *Driver, native: usize) Error!t.Address {
        return self.receive(t.Address, self.vtable.localAddress(native));
    }

    pub fn peerAddress(self: *Driver, native: usize) Error!t.Address {
        return self.receive(t.Address, self.vtable.peerAddress(native));
    }

    pub fn socketControl(
        self: *Driver,
        native: usize,
        command: @import("socket_options.zig").Command,
    ) Error!i32 {
        return self.receive(i32, self.vtable.socketControl(native, command));
    }

    pub fn noDelay(self: *Driver, native: usize, enabled: bool) Error!void {
        return self.receive(void, self.vtable.noDelay(native, enabled));
    }
};
