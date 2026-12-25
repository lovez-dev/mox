//! Completion-driven connections; buffers survive all operation and close results.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("mox_io");
const diagnostics = @import("../diagnostics.zig");

const t = io.types;
const config_types = @import("config.zig");
const response_types = @import("../response.zig");
const websocket_types = @import("../websocket/types.zig");
const context_types = @import("../context.zig");
const http = @import("../http.zig");
const routing = @import("../router.zig");
const wire = @import("session.zig");
const ws = @import("../websocket/protocol.zig");
const framing = @import("proxy_framing.zig");
const proxy = @import("proxy_protocol.zig");
const Observation = @import("observation.zig").Observation;
const state = @import("connection_state.zig");
const Admission = @import("admission.zig").Admission;
const Budget = @import("memory.zig").Budget;

// Polling errors do not retire native buffer borrows. Keep pumping with bounded
// backoff until retirement succeeds instead of freeing live resources or busy-spinning.
const PollRecovery = struct {
    attempts: u32 = 0,

    fn nextDelayMs(self: *PollRecovery) u32 {
        self.attempts +|= 1;
        const shift: u5 = @intCast(@min(self.attempts - 1, 10));
        return @min(@as(u32, 1) << shift, 1000);
    }

    fn onFailure(
        self: *PollRecovery,
        phase: diagnostics.Phase,
        err: io.Error,
        detail: ?io.Failure,
        sink: ?diagnostics.Sink,
    ) void {
        const delay_ms = self.nextDelayMs();
        diagnostics.notify(sink, .{
            .event = .io_poll_failed,
            .error_name = @errorName(err),
            .native = if (detail) |failure| failure.native else null,
            .phase = phase,
            .attempt = self.attempts,
            .retry_delay_ms = delay_ms,
        });
        io.sleepMs(delay_ms);
    }
};

// Explicitly bound the mutually recursive response and error-response paths.
const ResponseError = io.Error || std.mem.Allocator.Error || websocket_types.WsSendError || error{
    InvalidUpgrade,
    NoSpaceLeft,
    InvalidHeader,
};

/// Run the server on the calling thread until it stops or an error occurs.
/// Keep allocator state, route data, and all caller-owned objects referenced by
/// config valid until return. Synchronize application state used by worker callbacks.
/// A configured ServerControl accepts cross-thread shutdown and close requests;
/// shutdown grants the configured request grace period, while close requests cancellation.
/// Returning waits for admitted I/O and worker callbacks to retire: shutdown_timeout_ms
/// bounds the request grace period, not the total time needed to reclaim resources.
pub fn serve(config: config_types.Config) !void {
    if (config.max_connections == 0 or config.max_connections > 1_000_000) {
        return error.InvalidConfiguration;
    }
    if (config.control) |control| {
        if (control.state.cmpxchgStrong(.idle, .running, .acq_rel, .acquire) != null) {
            return error.ControlAlreadyUsed;
        }
    }
    defer if (config.control) |control| {
        control.state.store(.stopped, .release);
    };
    try run(config);
}

fn loopOptions(config: config_types.Config) !t.Options {
    if (config.blocking_handlers and config.executor == .disabled) {
        return error.InvalidConfiguration;
    }
    const count = std.math.cast(u32, config.max_connections) orelse
        return error.InvalidConfiguration;
    // Reserve client I/O, proxy/file work and listener/control headroom. This is
    // HTTP server policy, not a general-purpose I/O capacity formula.
    return .{
        .backend = config.backend,
        // The private server loop is initialized, driven, and destroyed by run()
        // on one OS thread. Executor workers only use its cross-thread wake().
        .uring_same_thread = builtin.os.tag == .linux,
        .executor = config.executor,
        .operations = try std.math.add(u32, try std.math.mul(u32, count, 4), 16),
        .resources = try std.math.add(u32, try std.math.mul(u32, count, 3), 1),
        .events = 128,
    };
}

fn run(config: config_types.Config) !void {
    var server: Server = undefined;
    try server.init(config);
    defer server.deinit();
    try server.run();
}

const Server = struct {
    const Loop = io.Loop;
    const Self = @This();
    const Mode = state.Mode;

    config: config_types.Config,
    loop: Loop,
    budget: Budget,
    router: routing.Router,
    admission: Admission,
    connections: std.ArrayListUnmanaged(*Connection) = .empty,
    listener: ?t.Handle = null,
    listener_pending: usize = 0,
    accepting: bool = false,
    draining: bool = false,
    drain_until: u64 = 0,
    retry_accept: u64 = 0,

    const Connection = struct {
        const Transport = state.Transport;
        const RequestState = state.RequestState;
        const Worker = state.Worker;
        const FileTransfer = state.FileTransfer;
        const WebSocketSession = state.WebSocketSession;
        const EventStream = state.EventStream;
        const Upstream = state.Upstream;

        const Dispatch = union(enum) {
            response: response_types.Response,
            proxy: routing.ProxyOptions,
        };

        server: *Self,
        peer: t.Peer = .unknown,
        transport: Transport,
        request_state: RequestState,
        worker: Worker = .{},
        // Worker callbacks prepare dispatch; only the loop may start proxy I/O.
        worker_proxy: ?routing.ProxyOptions = null,
        // Separate storage survives mode transitions until every borrowing operation retires.
        mode: Mode = .reading,
        file: FileTransfer = .{},
        websocket: WebSocketSession = .{},
        sse: EventStream = .{},
        upstream: Upstream = .{},
        stream_done: bool = false,
        stream_end_on_close: response_types.Stream.End = .cancelled,
        batch: state.ResponseBatch = .{},
        deferred_dispatch: ?Dispatch = null,
        batching: bool = false,

        fn allocator(c: *Connection) std.mem.Allocator {
            return c.server.budget.allocator();
        }

        fn options(c: *Connection) t.SubmitOptions {
            const cfg = c.server.config;
            // HTTP deadlines end at upgrade. Session liveness follows peer I/O and explicit
            // shutdown.
            if (c.mode == .websocket or c.mode == .sse) {
                return .{ .tag = @intFromPtr(c) };
            }
            const deadline: ?u64 = if (c.request_state.observation.active and
                cfg.request_timeout_ms != 0)
                c.request_state.observation.started_ms * 1_000_000 + @as(
                    u64,
                    cfg.request_timeout_ms,
                ) * 1_000_000
            else if (cfg.idle_timeout_ms != 0)
                c.server.loop.now() + @as(u64, cfg.idle_timeout_ms) * 1_000_000
            else
                null;
            return .{ .tag = @intFromPtr(c), .deadline = deadline };
        }

        fn context(c: *Connection) context_types.Context {
            return .{
                .gpa = c.request_state.arena.allocator(),
                .metrics = c.server.config.metrics,
                .application_state = c.server.config.application_state,
                .rate_limit_state = c.server.config.rate_limit_state,
                .request_ids = c.server.config.request_ids,
                .request = &c.request_state.request.?,
                .route_path = if (c.request_state.entry) |entry| entry.path else null,
                .params = &c.request_state.params,
                .body = c.request_state.request.?.body,
                .peer = c.peer,
            };
        }

        fn needsRequestObservation(c: *const Connection) bool {
            // Request deadlines still need a start timestamp when counters and callbacks are
            // disabled.
            return c.server.config.request_timeout_ms != 0 or
                c.server.config.metrics != null or
                c.server.config.on_request_complete != null;
        }

        fn receive(c: *Connection) !void {
            if (c.transport.closing or c.transport.receiving) return;
            // A read-side EOF must not truncate responses to complete buffered requests.
            if (c.transport.read_eof) {
                // SSE is write-only after its request: a read half-close does not end
                // timer-driven events or the final chunk. A WebSocket still needs reads.
                if (c.mode == .sse) return;
                if (c.batch.len == 0 and !c.transport.sending) c.close();
                return;
            }
            // Flush completed responses before waiting for more request bytes.
            if (c.batch.len != 0) return;
            _ = try c.server.loop.recv(c.transport.handle.?, &c.transport.scratch, c.options());
            c.transport.pending += 1;
            c.transport.receiving = true;
        }

        fn canReadAhead(c: *Connection) bool {
            return c.transport.sending and c.batch.len != 0 and !c.batch.close_after and
                !c.server.draining and !c.transport.closing and !c.transport.receiving and
                !c.transport.read_eof and c.mode == .reading and c.input().len == 0 and
                c.request_state.request == null and c.deferred_dispatch == null and
                !c.worker.active;
        }

        fn readAheadDeadline(c: *Connection, now: u64) ?u64 {
            if (c.transport.closing) return null;
            const deadline = c.transport.read_ahead_deadline orelse return null;
            if (now >= deadline) {
                // Cancellation retires the read borrow without discarding a success that
                // already reached the native/adapter completion queue before expiry.
                c.transport.read_ahead_deadline = null;
                c.transport.read_ahead_timed_out = c.server.loop.cancel(
                    c.transport.read_ahead_id.?,
                ) catch |err| {
                    c.closeWithError(err);
                    return null;
                } == .requested;
                return null;
            }
            return deadline;
        }

        fn readAhead(c: *Connection) !void {
            if (!c.canReadAhead()) return;
            // The previous request's deadline belongs to SEND. The next idle interval starts
            // after delivery; until then SEND bounds progress and close cancels this read.
            const id = c.server.loop.recv(c.transport.handle.?, &c.transport.scratch, .{
                .tag = @intFromPtr(c),
            }) catch |err| {
                // Speculation must not turn temporary operation pressure into a failed send.
                if (err == error.Capacity) return;
                return err;
            };
            c.transport.pending += 1;
            c.transport.receiving = true;
            c.transport.read_ahead = true;
            c.transport.read_ahead_id = id;
            c.transport.read_ahead_timed_out = false;
        }

        fn flush(c: *Connection) !void {
            if (c.transport.closing or c.transport.sending or c.transport.output.items.len == 0) {
                return;
            }
            std.mem.swap(std.ArrayListUnmanaged(u8), &c.transport.output, &c.transport.tx);
            var submit_options = c.options();
            if (c.batch.deadline) |deadline| {
                submit_options.deadline = if (submit_options.deadline) |current|
                    @min(current, deadline)
                else
                    deadline;
            }
            _ = try c.server.loop.sendAll(c.transport.handle.?, c.transport.tx.items, submit_options);
            c.transport.pending += 1;
            c.transport.sending = true;
            try c.readAhead();
        }

        fn closeHandle(c: *Connection, handle: *?t.Handle) void {
            if (handle.*) |h| {
                // The reserved close completion follows every operation referencing this handle.
                c.server.loop.close(h, .{ .tag = @intFromPtr(c) }) catch |err|
                    if (err != error.NativeFailure) {
                        @panic("invalid live handle");
                    };
                c.transport.pending += 1;
                handle.* = null;
            }
        }

        fn recordError(c: *Connection, err: anyerror) void {
            // A secondary transport or cleanup error must not hide the original cause.
            if (c.request_state.observation.error_name == null) {
                c.request_state.observation.error_name = @errorName(err);
            }
        }

        fn closeWithError(c: *Connection, err: anyerror) void {
            c.recordError(err);
            c.closeWithStreamEnd(.failed);
        }

        fn close(c: *Connection) void {
            c.closeWithStreamEnd(.cancelled);
        }

        fn closeWithStreamEnd(c: *Connection, stream_end: response_types.Stream.End) void {
            if (c.transport.closing) {
                return;
            }
            c.transport.closing = true;
            c.stream_end_on_close = stream_end;
            if (c.worker.id) |id| {
                _ = c.server.loop.cancel(id) catch
                    @panic("worker cancellation violated loop ownership or operation lifetime");
            }
            c.closeHandle(&c.transport.handle);
            c.closeHandle(&c.file.handle);
            c.closeHandle(&c.upstream.handle);
        }

        fn input(c: *Connection) []u8 {
            return c.transport.input.items[c.transport.input_offset..];
        }

        fn removeInput(c: *Connection, count: usize) void {
            std.debug.assert(count <= c.input().len);
            c.transport.input_offset += count;
            if (c.transport.input_offset == c.transport.input.items.len) {
                c.transport.input.clearRetainingCapacity();
                c.transport.input_offset = 0;
            }
        }

        fn compactInput(c: *Connection) void {
            std.debug.assert(!c.request_state.borrowed_head);
            const remaining = c.input();
            std.mem.copyForwards(u8, c.transport.input.items[0..remaining.len], remaining);
            c.transport.input.items.len = remaining.len;
            c.transport.input_offset = 0;
        }

        fn releaseHttpAdmission(c: *Connection) void {
            if (c.request_state.admitted) {
                c.server.admission.release();
                c.request_state.admitted = false;
            }
        }

        fn observationNow(c: *Connection, observation: *const Observation) u64 {
            return if (c.server.config.metrics != null or
                c.server.config.on_request_complete != null)
                c.server.loop.now() / 1_000_000
            else
                observation.started_ms;
        }

        fn finishBatch(c: *Connection, complete: bool) void {
            for (c.batch.entries[0..c.batch.len]) |*entry| {
                // Inactive entries carry admission only; their other observation fields
                // are deliberately uninitialized and must not reach timestamps or events.
                if (entry.observation.active) {
                    if (!complete and entry.observation.error_name == null) {
                        entry.observation.error_name = c.request_state.observation.error_name;
                    }
                    if (entry.observation.finish(
                        c.observationNow(&entry.observation),
                        complete,
                    )) |event| {
                        if (c.server.config.on_request_complete) |callback| callback(event);
                    }
                }
                if (entry.admitted) c.server.admission.release();
            }
            c.batch.len = 0;
            c.batch.deadline = null;
        }

        fn finishObservation(c: *Connection, complete: bool) void {
            if (c.request_state.observation.active) {
                if (c.request_state.observation.finish(
                    c.observationNow(&c.request_state.observation),
                    complete,
                )) |event| {
                    if (c.server.config.on_request_complete) |callback| {
                        callback(event);
                    }
                }
            }
            c.releaseHttpAdmission();
            if (c.websocket.admitted) {
                c.server.admission.releaseWebSocket();
                c.websocket.admitted = false;
            }
        }

        fn releaseRequest(c: *Connection, end: response_types.Stream.End) void {
            if (c.request_state.response.stream) |stream| {
                c.request_state.response.stream = null;
                if (stream.close) |callback| {
                    callback(stream.state, end);
                }
            }
            if (c.request_state.body_initialized) {
                c.request_state.body_initialized = false;
                if (c.request_state.entry.?.body_stream_deinit) |callback| {
                    var ctx = c.context();
                    callback(&ctx, c.request_state.body_state);
                }
            }
        }

        fn finish(c: *Connection) !void {
            c.releaseRequest(.complete);
            c.finishObservation(true);
            if (!c.request_state.keep_alive or c.server.draining) {
                c.close();
                return;
            }
            c.removeInput(c.request_state.consumed);
            c.request_state.reset(&c.server.budget, c.server.config.request_arena_retain_bytes);
            c.worker.resetResponse();
            c.mode = .reading;
            try c.process();
        }

        fn fail(c: *Connection, status: std.http.Status) ResponseError!void {
            c.releaseRequest(.failed);
            c.request_state.keep_alive = false;
            try c.respond(.{ .status = status, .body = @tagName(status) });
        }

        fn process(c: *Connection) !void {
            // The loop is bounded by the batch capacity; no request recursively starts another.
            c.batching = !c.server.config.blocking_handlers and !c.transport.sending;
            defer c.batching = false;
            while (true) {
                const previous = c.batch.len;
                try c.processOne();
                if (c.batch.len == previous or c.batch.close_after or
                    c.batch.len == state.ResponseBatch.max_requests or
                    c.transport.output.items.len == state.ResponseBatch.max_bytes)
                    break;
            }
            if (c.batch.len != 0) try c.flush();
        }

        fn processOne(c: *Connection) !void {
            if (c.server.draining and c.request_state.request == null) {
                c.close();
                return;
            }
            // Queued responses still own admission slots until their send completes. Leave
            // the next request untouched so batching cannot manufacture a 503 rejection.
            if (c.request_state.request == null and c.batch.len != 0 and
                c.server.admission.max_inflight != 0 and
                c.server.admission.active >= c.server.admission.max_inflight)
                return;
            if (c.request_state.request == null and !try c.readHead()) {
                return;
            }
            if (!try c.readBody()) {
                return;
            }

            if (c.server.config.blocking_handlers) {
                // Unbound Work still pins connection storage through pending; close cancels
                // work_id.
                c.worker.id = c.server.loop.work(
                    .{ .context = c, .run = runHandler },
                    c.options(),
                ) catch |err| {
                    if (err == error.Capacity) {
                        return c.respond(.{
                            .status = .service_unavailable,
                            .body = "service unavailable",
                        });
                    }
                    return err;
                };
                c.worker.active = true;
                c.transport.pending += 1;
                return;
            }
            const result = try c.callHandler();
            if (result == .response and c.batching and try c.queueResponse(result.response)) return;
            try c.dispatch(result);
        }

        fn readHead(c: *Connection) !bool {
            if (c.input().len != 0 and c.needsRequestObservation() and
                !c.request_state.observation.active)
            {
                c.request_state.observation.start(
                    c.server.loop.now() / 1_000_000,
                    c.server.config.metrics,
                );
            }
            const limit = if (c.server.config.max_body_size == 0)
                std.math.maxInt(usize)
            else
                c.server.config.max_body_size;
            switch (http.parseHeadWithLimit(c.input(), limit)) {
                .incomplete => {
                    try c.receive();
                    return false;
                },
                .malformed => {
                    try c.fail(.bad_request);
                    return false;
                },
                .expectation_failed => {
                    try c.fail(.expectation_failed);
                    return false;
                },
                .body_too_large => {
                    try c.fail(.payload_too_large);
                    return false;
                },
                .request => |req| {
                    const head_len = req.head.len + 4;
                    // Only complete, non-streaming loop handlers borrow input. Upload and
                    // worker callbacks retain the stable-head path before any mutation.
                    const matched_entry = c.server.router.matchEntryRef(
                        req.method,
                        req.path,
                        &c.request_state.params,
                    );
                    const borrow = req.body_complete and !req.chunked and
                        !c.server.config.blocking_handlers and
                        (matched_entry == null or (matched_entry.?.on_body == null and
                            matched_entry.?.before_body == null));
                    if (borrow) {
                        c.request_state.request = req;
                        c.request_state.borrowed_head = true;
                        c.request_state.consumed = req.consumed;
                        c.request_state.entry = matched_entry;
                    } else {
                        const copy = try c.request_state.arena.allocator().dupe(
                            u8,
                            c.input()[0..head_len],
                        );
                        c.request_state.request = http.rebaseHead(req, c.input(), copy);
                        c.removeInput(head_len);
                        c.request_state.params = .{};
                        c.request_state.entry = c.server.router.matchEntryRef(
                            req.method,
                            c.request_state.request.?.path,
                            &c.request_state.params,
                        );
                    }
                    c.request_state.keep_alive = req.keep_alive;
                    if (c.needsRequestObservation() and !c.request_state.observation.active) {
                        c.request_state.observation.start(
                            c.server.loop.now() / 1_000_000,
                            c.server.config.metrics,
                        );
                    }
                    c.request_state.observation.identify(
                        req.method,
                        "(unmatched)",
                    );
                    const admission_now = if (c.server.config.max_requests_per_second != 0)
                        c.server.loop.now() / 1_000_000
                    else
                        0;
                    if (c.server.admission.acquire(admission_now)) |status| {
                        try c.fail(status);
                        return false;
                    }
                    c.request_state.admitted = true;
                    if (c.request_state.entry) |entry| {
                        c.request_state.observation.identify(req.method, entry.path);
                        if (entry.before_body) |callback| {
                            var ctx = c.context();
                            const rejection = callback(&ctx) catch |err| {
                                c.request_state.keep_alive = false;
                                try c.respond(c.mapHandlerError(&ctx, err));
                                return false;
                            };
                            if (rejection) |response| {
                                // Unread body bytes cannot be reused as another request.
                                c.request_state.keep_alive = false;
                                try c.respond(response);
                                return false;
                            }
                        }
                        if (entry.on_body != null) {
                            var ctx = c.context();
                            c.request_state.body_state = if (entry.body_stream_init) |callback|
                                try callback(&ctx)
                            else
                                null;
                            c.request_state.body_initialized = true;
                        }
                    }
                },
            }
            return true;
        }

        fn readBody(c: *Connection) !bool {
            if (c.request_state.borrowed_head) return true;
            const req = &c.request_state.request.?;
            if (c.request_state.body_initialized) {
                if (c.request_state.body_stream_complete) return true;
                if (req.chunked) return c.readChunkedStream();
                const size = @min(
                    c.input().len,
                    req.body_expected - c.request_state.body_received,
                );
                const final = c.request_state.body_received + size == req.body_expected;
                // Empty Content-Length bodies still require their one final callback.
                if (size != 0 or final) {
                    var ctx = c.context();
                    c.request_state.entry.?.on_body.?(
                        &ctx,
                        c.request_state.body_state,
                        c.input()[0..size],
                        final,
                    ) catch |err| {
                        c.recordError(err);
                        try c.fail(.bad_request);
                        return false;
                    };
                    c.request_state.body_received += size;
                    c.removeInput(size);
                }
                if (!final) {
                    try c.receive();
                    return false;
                }
                c.request_state.body_stream_complete = true;
                req.body = "";
                req.body_complete = true;
            } else if (req.chunked) {
                const limit = if (c.server.config.max_body_size == 0)
                    std.math.maxInt(usize)
                else
                    c.server.config.max_body_size;
                const decoded = c.request_state.chunk_decoder.decode(
                    c.request_state.arena.allocator(),
                    c.input(),
                    limit,
                ) catch |err| {
                    c.recordError(err);
                    try c.fail(.service_unavailable);
                    return false;
                };
                switch (decoded) {
                    .incomplete => {
                        try c.receive();
                        return false;
                    },
                    .malformed => {
                        try c.fail(.bad_request);
                        return false;
                    },
                    .body_too_large => {
                        try c.fail(.payload_too_large);
                        return false;
                    },
                    .done => |body| {
                        req.body = body.body;
                        req.body_complete = true;
                        c.request_state.consumed = body.consumed;
                    },
                }
            } else {
                if (c.input().len < req.body_expected) {
                    try c.receive();
                    return false;
                }
                req.body = c.input()[0..req.body_expected];
                req.body_complete = true;
                c.request_state.consumed = req.body_expected;
            }
            return true;
        }

        fn readChunkedStream(c: *Connection) !bool {
            const limit = if (c.server.config.max_body_size == 0)
                std.math.maxInt(usize)
            else
                c.server.config.max_body_size;
            var consumed: usize = 0;
            while (true) {
                const step = c.request_state.chunk_stream_decoder.next(
                    c.input()[consumed..],
                    limit,
                ) catch |err| {
                    c.recordError(err);
                    try c.fail(if (err == error.BodyTooLarge) .payload_too_large else .bad_request);
                    return false;
                };
                consumed += step.consumed;
                if (step.data.len != 0 or step.done) {
                    var ctx = c.context();
                    c.request_state.entry.?.on_body.?(
                        &ctx,
                        c.request_state.body_state,
                        step.data,
                        step.done,
                    ) catch |err| {
                        c.recordError(err);
                        try c.fail(.bad_request);
                        return false;
                    };
                    c.request_state.body_received += step.data.len;
                }
                if (step.done) {
                    c.removeInput(consumed);
                    c.request_state.request.?.body = "";
                    c.request_state.request.?.body_complete = true;
                    c.request_state.body_stream_complete = true;
                    return true;
                }
                if (consumed == c.input().len) {
                    // All wire bytes were consumed. Retain only decoder metadata;
                    // the next receive cannot grow a cached copy of the upload.
                    c.removeInput(consumed);
                    try c.receive();
                    return false;
                }
            }
        }

        fn runHandler(ptr: ?*anyopaque, _: usize) io.Error!usize {
            const c: *Connection = @ptrCast(@alignCast(ptr.?));
            const handler_result = c.callHandler() catch |err| {
                c.worker.failure = err;
                c.worker.response = .{ .status = .internal_server_error };
                return 0;
            };
            switch (handler_result) {
                .response => |response| c.worker.response = response,
                .proxy => |proxy_options| c.worker_proxy = proxy_options,
            }
            return 0;
        }

        fn dispatch(c: *Connection, result: Dispatch) !void {
            if (result == .response) c.request_state.response = result.response;
            try c.pinInput();

            if (c.batch.len != 0) {
                c.deferred_dispatch = result;
                if (result == .response) c.request_state.response = result.response;
                return;
            }
            switch (result) {
                .response => |response| try c.respond(response),
                .proxy => |proxy_options| try c.startProxy(proxy_options),
            }
        }

        /// Preserve every alias returned by a handler, including stream state and response
        /// headers/body. Rebase alone cannot discover those slices. The remaining pipeline
        /// is copied transactionally before detaching the original allocation.
        fn pinInput(c: *Connection) std.mem.Allocator.Error!void {
            if (!c.request_state.borrowed_head) return;
            std.debug.assert(c.request_state.pinned_input.capacity == 0);
            var remaining: std.ArrayListUnmanaged(u8) = .empty;
            errdefer remaining.deinit(c.allocator());
            try remaining.appendSlice(c.allocator(), c.input()[c.request_state.consumed..]);
            c.request_state.pinned_input = c.transport.input;
            c.transport.input = remaining;
            c.transport.input_offset = 0;
            c.request_state.consumed = 0;
            c.request_state.borrowed_head = false;
        }

        fn callHandler(c: *Connection) !Dispatch {
            var ctx = c.context();
            if (c.request_state.entry) |entry| {
                const response = entry.handler(&ctx) catch |err| {
                    if (err == error.ProxyRouteDispatchedByServer) {
                        if (entry.proxy) |proxy_options| {
                            return .{ .proxy = proxy_options };
                        }
                    }
                    return .{ .response = c.mapHandlerError(&ctx, err) };
                };
                return .{ .response = response };
            }

            var methods: [16]std.http.Method = undefined;
            const count = c.server.router.allowedMethods(ctx.request.path, &methods);
            if (count == 0) {
                return .{ .response = c.server.config.not_found(&ctx) catch |err|
                    c.mapHandlerError(&ctx, err) };
            }

            var allow: std.ArrayListUnmanaged(u8) = .empty;
            for (methods[0..count], 0..) |method, i| {
                if (i != 0) {
                    try allow.appendSlice(ctx.gpa, ", ");
                }
                try allow.appendSlice(ctx.gpa, @tagName(method));
            }

            const allow_headers = try ctx.gpa.alloc(response_types.Header, 1);
            allow_headers[0] = .{ .name = "allow", .value = allow.items };
            return .{ .response = .{ .status = .method_not_allowed, .headers = allow_headers } };
        }

        fn mapHandlerError(
            c: *Connection,
            ctx: *context_types.Context,
            err: anyerror,
        ) response_types.Response {
            // The loop publishes this failure when handling the response or worker completion.
            c.worker.failure = err;
            return c.server.config.error_handler(ctx, err);
        }

        fn headers(
            c: *Connection,
            response: response_types.Response,
            length: u64,
            chunked: bool,
        ) !void {
            // The connection-owned file buffer is idle until headers finish queuing.
            // Reuse it instead of probing a 64 KiB stack frame for every response.
            const bytes = try http.serialize(
                .{
                    .status = response.status,
                    .content_type = response.content_type,
                    .headers = response.headers,
                    .body_length = length,
                    .chunked = chunked,
                },
                c.request_state.keep_alive and !c.server.draining,
                true,
                &c.transport.response_buffer,
            );
            try c.transport.output.appendSlice(c.allocator(), bytes);
        }

        fn headOnly(c: *Connection) bool {
            return (if (c.request_state.request) |req|
                req.method == .HEAD
            else
                false) or !http.bodyAllowed(c.request_state.response.status);
        }

        fn chunkedAllowed(c: *Connection) bool {
            return c.request_state.request == null or
                std.mem.eql(u8, c.request_state.request.?.version, "HTTP/1.1");
        }

        fn recordHandlerFailure(c: *Connection) bool {
            const err = c.worker.failure orelse return false;
            c.worker.failure = null;
            c.recordError(err);
            if (c.server.config.metrics) |collector| {
                collector.requestFailed();
            }
            return true;
        }

        /// Only ordinary loop-owned responses can relinquish their request arena early.
        /// Complex responses remain pinned and resume after this batch's send completes.
        fn queueResponse(c: *Connection, response: response_types.Response) ResponseError!bool {
            if (c.batch.len == state.ResponseBatch.max_requests) return false;
            if (response.stream != null or response.file_path.len != 0 or
                response.ws_handler != null or response.sse_handler != null or
                c.request_state.body_initialized or @backingInt(response.status) < 200)
                return false;
            const head_only = c.request_state.request.?.method == .HEAD or
                !http.bodyAllowed(response.status);
            const body = if (head_only) "" else response.body;
            const output_start = c.transport.output.items.len;
            const remaining = state.ResponseBatch.max_bytes - output_start;
            const head: http.Response = .{
                .status = response.status,
                .content_type = response.content_type,
                .headers = response.headers,
                .body_length = response.body.len,
                .chunked = false,
            };
            const keep_alive = c.request_state.keep_alive and !c.server.draining;
            // Serialize into uncommitted output capacity. Errors and batch fallback leave
            // the visible prefix unchanged, including when serialization partially writes.
            errdefer c.transport.output.items.len = output_start;
            var header_len: usize = 0;
            var tail_capacity: usize = @min(remaining, @as(usize, 256));
            while (true) {
                try c.transport.output.ensureTotalCapacity(
                    c.allocator(),
                    output_start + tail_capacity,
                );
                const tail_end = @min(c.transport.output.capacity, state.ResponseBatch.max_bytes);
                const tail = c.transport.output.allocatedSlice()[output_start..tail_end];
                const bytes = http.serialize(head, keep_alive, true, tail) catch |err| switch (err) {
                    error.InvalidHeader => return err,
                    error.NoSpaceLeft => {
                        if (tail.len == remaining) {
                            // Preserve the serializer error for a head larger than the global
                            // bound; a valid head that only exceeds this batch is deferred.
                            _ = try http.serialize(
                                head,
                                keep_alive,
                                true,
                                &c.transport.response_buffer,
                            );
                            return false;
                        }
                        tail_capacity = @min(remaining, @max(tail.len * 2, 256));
                        continue;
                    },
                };
                header_len = bytes.len;
                break;
            }
            if (body.len > remaining - header_len) return false;
            c.transport.output.items.len = output_start + header_len;
            try c.transport.output.appendSlice(c.allocator(), body);
            _ = c.recordHandlerFailure();
            if (c.request_state.observation.active) {
                c.request_state.observation.status = @intCast(@backingInt(response.status));
            }
            const deadline = c.options().deadline;
            if (deadline) |value| {
                c.batch.deadline = if (c.batch.deadline) |current| @min(current, value) else value;
            }
            const entry = &c.batch.entries[c.batch.len];
            entry.admitted = c.request_state.admitted;
            if (c.request_state.observation.active) {
                entry.observation = c.request_state.observation;
            } else {
                // Admission outlives the request arena even when no observation is needed.
                entry.observation.active = false;
            }
            c.batch.len += 1;
            c.batch.close_after = !c.request_state.keep_alive or c.server.draining;
            c.request_state.admitted = false;
            c.request_state.observation = .{};
            c.removeInput(c.request_state.consumed);
            c.request_state.reset(&c.server.budget, c.server.config.request_arena_retain_bytes);
            c.worker.resetResponse();
            c.mode = .reading;
            return true;
        }

        fn respond(c: *Connection, response: response_types.Response) ResponseError!void {
            c.request_state.response = response;
            // Keep the close hook reachable even if pipeline detachment runs out of memory.
            try c.pinInput();
            if (c.batch.len != 0) {
                c.deferred_dispatch = .{ .response = response };
                return;
            }
            _ = c.recordHandlerFailure();
            c.request_state.observation.status = @intCast(@backingInt(response.status));
            c.mode = .response;
            if (@backingInt(response.status) < 200 and response.ws_handler == null) {
                try c.fail(.internal_server_error);
                return;
            }
            if (response.ws_handler != null) {
                return c.startWebSocket(response);
            }
            if (response.sse_handler != null and !c.headOnly()) {
                return c.startSse(response);
            }
            if (response.stream != null) {
                return c.startStream(response);
            }
            if (response.file_path.len != 0) {
                return c.startFile(response);
            }
            try c.headers(response, response.body.len, false);
            if (!c.headOnly()) {
                try c.transport.output.appendSlice(c.allocator(), response.body);
            }
            try c.flush();
        }

        fn startWebSocket(c: *Connection, response: response_types.Response) !void {
            const handler = response.ws_handler orelse unreachable;
            const req = c.request_state.request orelse return error.InvalidUpgrade;
            const bytes = wire.websocketUpgrade(
                c.request_state.arena.allocator(),
                &req,
            ) catch |err| {
                c.recordError(err);
                try c.fail(switch (err) {
                    error.InvalidHandshake => .bad_request,
                    error.OutOfMemory => .service_unavailable,
                });
                return;
            };
            if (!c.server.admission.acquireWebSocket()) {
                return c.respond(.{
                    .status = .service_unavailable,
                    .body = "service unavailable",
                });
            }
            c.websocket.admitted = true;
            c.releaseHttpAdmission();
            c.websocket.handler = handler;
            c.mode = .websocket;
            c.request_state.observation.status = 101;
            try c.transport.output.appendSlice(c.allocator(), bytes);
            if (response.blocking_ws != null and response.body.len != 0) {
                try wsSend(c, .text, response.body);
            }
            try c.flush();
        }

        fn startSse(c: *Connection, response: response_types.Response) !void {
            if (!c.chunkedAllowed()) {
                try c.fail(.http_version_not_supported);
                return;
            }
            c.mode = .sse;
            c.request_state.keep_alive = false;
            var response_ = response;
            response_.content_type = "text/event-stream";
            try c.headers(response_, 0, c.chunkedAllowed());
            try c.flush();
        }

        fn startStream(c: *Connection, response: response_types.Response) !void {
            if (!c.chunkedAllowed() and !c.headOnly()) {
                try c.fail(.http_version_not_supported);
                return;
            }
            c.mode = if (c.headOnly()) .response else .stream;
            c.stream_done = false;
            try c.headers(response, 0, c.chunkedAllowed());
            try c.flush();
        }

        fn startFile(c: *Connection, response: response_types.Response) !void {
            if (c.server.config.assets) |assets| {
                if (assets.readFile(
                    std.mem.trimStart(u8, response.file_path, "/"),
                ) catch null) |data| {
                    try c.headers(response, data.len, false);
                    if (!c.headOnly()) {
                        try c.transport.output.appendSlice(c.allocator(), data);
                    }
                    try c.flush();
                    return;
                }
            }
            c.mode = .file;
            _ = try c.server.loop.openFileAsync(response.file_path, .{}, c.options());
            c.transport.pending += 1;
            return;
        }

        fn formatHttpDate(buffer: *[29]u8, seconds: i64) []const u8 {
            const clamped: u64 = @intCast(std.math.clamp(seconds, 0, 253402300799));
            const epoch: std.time.epoch.EpochSeconds = .{ .secs = clamped };
            const epoch_day = epoch.getEpochDay();
            const year_day = epoch_day.calculateYearDay();
            const month_day = year_day.calculateMonthDay();
            const day_seconds = epoch.getDaySeconds();
            const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
            const months = [_][]const u8{
                "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
            };
            return std.fmt.bufPrint(
                buffer,
                "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT",
                .{
                    weekdays[(epoch_day.day + 4) % 7],
                    @as(u8, month_day.day_index) + 1,
                    months[@as(usize, month_day.month.numeric() - 1)],
                    year_day.year,
                    day_seconds.getHoursIntoDay(),
                    day_seconds.getMinutesIntoHour(),
                    day_seconds.getSecondsIntoMinute(),
                },
            ) catch unreachable;
        }

        fn parseHttpDate(value: []const u8) ?i64 {
            var parts = std.mem.splitScalar(u8, value, ' ');
            const weekday = parts.next() orelse return null;
            const day_text = parts.next() orelse return null;
            const month_text = parts.next() orelse return null;
            const year_text = parts.next() orelse return null;
            const time_text = parts.next() orelse return null;
            if (parts.next() != null or weekday.len != 4 or !std.mem.eql(u8, weekday[3..], ",") or time_text.len < 3 or
                !std.mem.eql(u8, time_text[time_text.len - 3 ..], "GMT")) return null;

            const day = std.fmt.parseInt(u8, day_text, 10) catch return null;
            const year = std.fmt.parseInt(u16, year_text, 10) catch return null;
            if (day == 0 or year < 1970 or month_text.len != 3 or time_text.len != 12) return null;
            const month_names = [_][]const u8{
                "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
            };
            var month: u8 = 0;
            for (month_names, 0..) |name, index| {
                if (std.mem.eql(u8, name, month_text)) {
                    month = @intCast(index + 1);
                    break;
                }
            }
            if (month == 0 or time_text[2] != ':' or time_text[5] != ':' or
                !std.ascii.isDigit(time_text[0]) or !std.ascii.isDigit(time_text[1]) or
                !std.ascii.isDigit(time_text[3]) or !std.ascii.isDigit(time_text[4]) or
                !std.ascii.isDigit(time_text[6]) or !std.ascii.isDigit(time_text[7])) return null;
            const hour = std.fmt.parseInt(u8, time_text[0..2], 10) catch return null;
            const minute = std.fmt.parseInt(u8, time_text[3..5], 10) catch return null;
            const second = std.fmt.parseInt(u8, time_text[6..8], 10) catch return null;
            if (hour > 23 or minute > 59 or second > 59) return null;

            var days: i64 = 0;
            var current_year: u16 = 1970;
            while (current_year < year) : (current_year += 1) {
                days += if (std.time.epoch.isLeapYear(current_year)) 366 else 365;
            }
            var current_month: u8 = 1;
            while (current_month < month) : (current_month += 1) {
                days += std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(current_month)));
            }
            if (day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return null;
            days += @as(i64, day) - 1;
            return days * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
        }

        fn etagMatches(value: []const u8, etag: []const u8) bool {
            var values = std.mem.splitScalar(u8, value, ',');
            while (values.next()) |candidate_raw| {
                const candidate = std.mem.trim(u8, candidate_raw, " \t");
                if (std.mem.eql(u8, candidate, "*") or std.mem.eql(u8, candidate, etag)) return true;
                if (candidate.len > 2 and std.mem.startsWith(u8, candidate, "W/") and
                    std.mem.eql(u8, candidate[2..], etag)) return true;
            }
            return false;
        }

        fn addFileHeaders(c: *Connection, info: t.FileInfo) ![]const u8 {
            var etag_buffer: [64]u8 = undefined;
            const etag = std.fmt.bufPrint(
                &etag_buffer,
                "\"{x}-{x}\"",
                .{ info.size, @as(u64, @intCast(@max(info.modified.seconds, 0))) },
            ) catch unreachable;
            var date_buffer: [29]u8 = undefined;
            const last_modified = formatHttpDate(&date_buffer, info.modified.seconds);
            const arena_allocator = c.request_state.arena.allocator();
            const owned_etag = try arena_allocator.dupe(u8, etag);

            const generated_count: usize = 3;
            const generated_headers = try c.request_state.arena.allocator().alloc(
                response_types.Header,
                c.request_state.response.headers.len + generated_count,
            );
            @memcpy(generated_headers[0..c.request_state.response.headers.len], c.request_state.response.headers);
            var index = c.request_state.response.headers.len;
            generated_headers[index] = .{ .name = "etag", .value = owned_etag };
            index += 1;
            generated_headers[index] = .{ .name = "last-modified", .value = try c.request_state.arena.allocator().dupe(u8, last_modified) };
            index += 1;
            generated_headers[index] = .{ .name = "accept-ranges", .value = "bytes" };
            c.request_state.response.headers = generated_headers;
            return owned_etag;
        }

        fn prepareFile(c: *Connection, info: t.FileInfo) !void {
            const request = c.request_state.request.?;
            const etag = try c.addFileHeaders(info);
            if (request.header("if-none-match")) |value| {
                if (etagMatches(value, etag)) {
                    c.request_state.response.status = .not_modified;
                    c.file.size = 0;
                    c.file.offset = 0;
                    return;
                }
            } else if (request.header("if-modified-since")) |value| {
                if (parseHttpDate(value)) |since| {
                    if (info.modified.seconds <= since) {
                        c.request_state.response.status = .not_modified;
                        c.file.size = 0;
                        c.file.offset = 0;
                        return;
                    }
                }
            }

            c.file.total_size = info.size;
            c.file.size = info.size;
            c.file.offset = 0;
            c.file.start_offset = 0;
            if (request.header("range")) |value| {
                if (!std.mem.startsWith(u8, value, "bytes=") or std.mem.indexOfScalar(u8, value[6..], ',') != null) {
                    c.request_state.response.status = .range_not_satisfiable;
                    c.request_state.response.headers = try c.addUnsatisfiableRange(info.size);
                    c.file.size = 0;
                    return;
                }
                const spec = value[6..];
                const dash = std.mem.indexOfScalar(u8, spec, '-') orelse {
                    c.request_state.response.status = .range_not_satisfiable;
                    c.request_state.response.headers = try c.addUnsatisfiableRange(info.size);
                    c.file.size = 0;
                    return;
                };
                const start_text = std.mem.trim(u8, spec[0..dash], " \t");
                const end_text = std.mem.trim(u8, spec[dash + 1 ..], " \t");
                var start: u64 = 0;
                var end: u64 = info.size;
                if (start_text.len == 0) {
                    const suffix = std.fmt.parseInt(u64, end_text, 10) catch 0;
                    if (suffix == 0 or info.size == 0) {
                        c.request_state.response.status = .range_not_satisfiable;
                        c.request_state.response.headers = try c.addUnsatisfiableRange(info.size);
                        c.file.size = 0;
                        return;
                    }
                    start = if (suffix >= info.size) 0 else info.size - suffix;
                    end = info.size - 1;
                } else {
                    start = std.fmt.parseInt(u64, start_text, 10) catch info.size;
                    if (start >= info.size) {
                        c.request_state.response.status = .range_not_satisfiable;
                        c.request_state.response.headers = try c.addUnsatisfiableRange(info.size);
                        c.file.size = 0;
                        return;
                    }
                    if (end_text.len != 0) end = std.fmt.parseInt(u64, end_text, 10) catch info.size;
                    if (end < start) {
                        c.request_state.response.status = .range_not_satisfiable;
                        c.request_state.response.headers = try c.addUnsatisfiableRange(info.size);
                        c.file.size = 0;
                        return;
                    }
                    end = @min(end, info.size - 1);
                }
                c.file.offset = start;
                c.file.start_offset = start;
                c.file.size = end - start + 1;
                c.request_state.response.status = .partial_content;
                c.request_state.response.headers = try c.addContentRange(start, end, info.size);
            }
        }
        fn addUnsatisfiableRange(c: *Connection, total: u64) ![]const response_types.Header {
            const arena_allocator = c.request_state.arena.allocator();
            const range_headers = try arena_allocator.alloc(response_types.Header, c.request_state.response.headers.len + 1);
            @memcpy(range_headers[0..c.request_state.response.headers.len], c.request_state.response.headers);
            const value = try std.fmt.allocPrint(arena_allocator, "bytes */{d}", .{total});
            range_headers[range_headers.len - 1] = .{ .name = "content-range", .value = value };
            return range_headers;
        }

        fn addContentRange(c: *Connection, start: u64, end: u64, total: u64) ![]const response_types.Header {
            const arena_allocator = c.request_state.arena.allocator();
            const range_headers = try arena_allocator.alloc(response_types.Header, c.request_state.response.headers.len + 1);
            @memcpy(range_headers[0..c.request_state.response.headers.len], c.request_state.response.headers);
            const value = try std.fmt.allocPrint(arena_allocator, "bytes {d}-{d}/{d}", .{ start, end, total });
            range_headers[range_headers.len - 1] = .{ .name = "content-range", .value = value };
            return range_headers;
        }
        fn afterSend(c: *Connection) !void {
            if (c.batch.len != 0) {
                const close_after = c.batch.close_after;
                c.finishBatch(true);
                c.batch.close_after = false;
                if (c.transport.read_ahead and c.transport.receiving and
                    c.server.config.idle_timeout_ms != 0)
                {
                    c.transport.read_ahead_deadline = c.options().deadline;
                }
                if (close_after or (c.server.draining and c.deferred_dispatch == null and
                    c.request_state.request == null))
                {
                    c.close();
                    return;
                }
                if (c.deferred_dispatch) |result| {
                    c.deferred_dispatch = null;
                    try c.dispatch(result);
                } else {
                    try c.process();
                }
                return;
            }
            if (c.transport.output.items.len != 0) {
                try c.flush();
                return;
            }
            switch (c.mode) {
                .response => try c.finish(),
                .stream => {
                    if (c.stream_done) {
                        try c.finish();
                        return;
                    }
                    var writer: response_types.StreamWriter = .{
                        .buffer = &c.transport.response_buffer,
                    };
                    const stream = c.request_state.response.stream.?;
                    stream.next(stream.state, &writer) catch |err| {
                        c.closeWithError(err);
                        return;
                    };
                    if (writer.len == 0 and !writer.finished) {
                        return error.EmptyStreamChunk;
                    }
                    if (writer.len != 0) {
                        try wire.appendChunk(
                            c.allocator(),
                            &c.transport.output,
                            c.transport.response_buffer[0..writer.len],
                        );
                    }
                    if (writer.finished) {
                        try wire.finishChunks(c.allocator(), &c.transport.output);
                        c.stream_done = true;
                    }
                    try c.flush();
                },
                .file => {
                    if (c.headOnly() or c.file.offset - c.file.start_offset == c.file.size) {
                        c.closeHandle(&c.file.handle);
                        try c.finish();
                        return;
                    }

                    const length: usize = @intCast(@min(
                        c.transport.response_buffer.len,
                        c.file.size - (c.file.offset - c.file.start_offset),
                    ));
                    _ = try c.server.loop.readAt(
                        c.file.handle.?,
                        c.transport.response_buffer[0..length],
                        c.file.offset,
                        c.options(),
                    );
                    c.transport.pending += 1;
                },
                .websocket => {
                    if (c.websocket.closing and c.websocket.deadline == 0) {
                        c.close();
                    } else {
                        try c.processWs();
                    }
                },
                .sse => {
                    try c.receive();
                    try c.pumpSse();
                },
                else => {},
            }
        }

        fn wsSend(
            ptr: *anyopaque,
            opcode: websocket_types.WsOpcode,
            data: []const u8,
        ) websocket_types.WsSendError!void {
            const c: *Connection = @ptrCast(@alignCast(ptr));
            if (c.transport.closing or c.websocket.closing) {
                return error.Closed;
            }
            if (data.len > c.server.config.ws_max_message_size) {
                return error.MessageTooLarge;
            }
            if (opcode == .text and !std.unicode.utf8ValidateSlice(data)) {
                return error.InvalidUtf8;
            }
            wire.appendFrame(
                c.allocator(),
                &c.transport.output,
                opcode,
                data,
                c.server.config.ws_max_queue_size -| c.transport.tx.items.len,
            ) catch |err| return switch (err) {
                error.QueueFull => error.QueueFull,
                else => error.OutOfMemory,
            };
        }

        fn wsClose(ptr: *anyopaque) void {
            const c: *Connection = @ptrCast(@alignCast(ptr));
            c.endWs(1000);
        }

        fn endWs(c: *Connection, code: u16) void {
            if (c.websocket.closing or c.transport.closing) {
                return;
            }
            var payload: [2]u8 = undefined;
            std.mem.writeInt(u16, &payload, code, .big);
            wire.appendFrame(
                c.allocator(),
                &c.transport.output,
                .close,
                &payload,
                c.server.config.ws_max_queue_size -| c.transport.tx.items.len,
            ) catch |err| {
                c.closeWithError(err);
                return;
            };
            c.websocket.closing = true;
            c.websocket.deadline = c.server.loop.now() + 5_000_000_000;
        }

        fn runWs(ptr: ?*anyopaque, _: usize) io.Error!usize {
            const c: *Connection = @ptrCast(@alignCast(ptr.?));
            c.worker.result = c.request_state.response.blocking_ws.?(
                c.request_state.response.ws_state,
                c.worker.arena.?.allocator(),
                c.worker.message,
            ) catch |err| {
                c.worker.failure = err;
                return 0;
            };
            return 0;
        }

        fn startWsWork(c: *Connection, message: websocket_types.WsMessage) !void {
            c.worker.arena = std.heap.ArenaAllocator.init(c.allocator());
            errdefer {
                c.worker.arena.?.deinit();
                c.worker.arena = null;
            }
            c.worker.message = .{
                .opcode = message.opcode,
                .data = try c.worker.arena.?.allocator().dupe(u8, message.data),
            };
            c.worker.id = try c.server.loop.work(.{ .context = c, .run = runWs }, c.options());
            c.worker.active = true;
            c.worker.kind = .websocket;
            c.transport.pending += 1;
        }

        const FrameAction = enum { next, stop, finish };

        fn processWs(c: *Connection) !void {
            if (c.worker.active) {
                return;
            }
            if (c.request_state.consumed != 0) {
                c.removeInput(c.request_state.consumed);
                c.request_state.consumed = 0;
            }
            while (true) {
                const frame = ws.parseWithLimit(
                    c.input(),
                    c.server.config.ws_max_message_size,
                ) catch |err| {
                    c.endWs(if (err == error.MessageTooLarge) 1009 else 1002);
                    break;
                } orelse break;
                ws.unmask(frame);
                const handle: websocket_types.WsConn = .{
                    .ptr = c,
                    .vtable = &.{ .send = wsSend, .close = wsClose },
                };
                const action: FrameAction = switch (frame.opcode) {
                    .close => try c.wsCloseFrame(frame, handle),
                    .ping, .pong => try c.wsPingFrame(frame, handle),
                    .text, .binary, .continuation => try c.wsDataFrame(frame, handle),
                    else => unreachable,
                };
                if (action == .stop) {
                    break;
                }
                if (action == .finish) {
                    try c.flush();
                    return;
                }
            }
            try c.flush();
            if (c.websocket.deadline != 0 and c.server.loop.now() >= c.websocket.deadline) {
                c.close();
            }
            if (!c.transport.closing and !c.transport.receiving) {
                try c.receive();
            }
            if (c.websocket.closing and c.websocket.deadline == 0 and !c.transport.sending) {
                c.close();
            }
        }

        fn wsCloseFrame(
            c: *Connection,
            frame: ws.Frame,
            handle: websocket_types.WsConn,
        ) !FrameAction {
            ws.validateClose(frame.payload) catch |err| {
                // Unmasking mutates the input in place. Retire this invalid frame before
                // a send completion re-enters the parser; only a new valid Close may
                // acknowledge our protocol-error close and notify the application.
                c.removeInput(frame.consumed);
                c.endWs(if (err == error.InvalidUtf8) 1007 else 1002);
                return .stop;
            };

            const already_sent = c.websocket.closing;
            c.websocket.closing = true;
            c.websocket.deadline = 0;
            if (!already_sent) {
                try wire.appendFrame(
                    c.allocator(),
                    &c.transport.output,
                    .close,
                    frame.payload,
                    c.server.config.ws_max_queue_size -| c.transport.tx.items.len,
                );
            }
            c.websocket.handler.?(handle, .{ .opcode = .close, .data = frame.payload });
            c.removeInput(frame.consumed);
            return .stop;
        }

        fn wsPingFrame(
            c: *Connection,
            frame: ws.Frame,
            handle: websocket_types.WsConn,
        ) !FrameAction {
            if (frame.opcode == .ping) {
                try wire.appendFrame(
                    c.allocator(),
                    &c.transport.output,
                    .pong,
                    frame.payload,
                    c.server.config.ws_max_queue_size -| c.transport.tx.items.len,
                );
            }
            c.websocket.handler.?(handle, .{ .opcode = frame.opcode, .data = frame.payload });
            c.removeInput(frame.consumed);
            return .next;
        }

        // Terminal frame errors leave the bytes unconsumed; endWs closes the session instead.
        fn wsDataFrame(
            c: *Connection,
            frame: ws.Frame,
            handle: websocket_types.WsConn,
        ) !FrameAction {
            if (c.websocket.closing) {
                c.removeInput(frame.consumed);
                return .next;
            }
            if ((frame.opcode == .continuation) != (c.websocket.fragment_opcode != null)) {
                c.endWs(1002);
                return .stop;
            }

            const opcode = c.websocket.fragment_opcode orelse frame.opcode;
            if (opcode == .text and (!c.websocket.utf8.feed(frame.payload) or (frame.final and
                c.websocket.utf8.remaining != 0)))
            {
                c.endWs(1007);
                return .stop;
            }
            const remaining_message_bytes = c.server.config.ws_max_message_size -|
                c.websocket.fragments.items.len;
            if (frame.payload.len > remaining_message_bytes) {
                c.endWs(1009);
                return .stop;
            }
            if (c.websocket.fragment_opcode != null or !frame.final) {
                try c.websocket.fragments.appendSlice(c.allocator(), frame.payload);
                c.websocket.fragment_opcode = opcode;
                if (!frame.final) {
                    c.removeInput(frame.consumed);
                    return .next;
                }
            }

            const message: websocket_types.WsMessage = .{
                .opcode = opcode,
                .data = if (c.websocket.fragment_opcode != null)
                    c.websocket.fragments.items
                else
                    frame.payload,
            };
            if (c.request_state.response.blocking_ws != null) {
                try c.startWsWork(message);
            } else {
                c.websocket.handler.?(handle, message);
            }
            c.websocket.fragments.clearRetainingCapacity();
            c.websocket.fragment_opcode = null;
            c.websocket.utf8 = .{};
            if (c.worker.active) {
                c.removeInput(frame.consumed);
                return .finish;
            }
            c.removeInput(frame.consumed);
            return .next;
        }

        fn sseSend(ptr: *anyopaque, event: []const u8, data: []const u8) void {
            const c: *Connection = @ptrCast(@alignCast(ptr));
            if (c.transport.closing or c.sse.finished) {
                return;
            }
            var encoded: std.ArrayListUnmanaged(u8) = .empty;
            defer encoded.deinit(c.allocator());
            wire.appendSse(c.allocator(), &encoded, event, data) catch |err| {
                c.closeWithError(err);
                return;
            };
            if (encoded.items.len > 64 * 1024 -| c.transport.output.items.len) {
                c.closeWithError(error.SseOutputLimit);
                return;
            }
            wire.appendChunk(c.allocator(), &c.transport.output, encoded.items) catch |err| {
                c.closeWithError(err);
            };
        }

        fn sseTick(ptr: *anyopaque, ms: u32) void {
            const c: *Connection = @ptrCast(@alignCast(ptr));
            c.sse.tick = ms;
        }

        fn sseClose(ptr: *anyopaque) void {
            const c: *Connection = @ptrCast(@alignCast(ptr));
            c.sse.finished = true;
        }

        fn pumpSse(c: *Connection) !void {
            if (c.sse.finished) {
                if (c.stream_done) {
                    try c.finish();
                    return;
                }
                try wire.finishChunks(c.allocator(), &c.transport.output);
                c.stream_done = true;
                try c.flush();
                return;
            }
            c.sse.due = 0;
            const keep = c.request_state.response.sse_handler.?(.{
                .ptr = c,
                .vtable = &.{ .send = sseSend, .set_tick = sseTick, .close = sseClose },
            });
            if (c.transport.closing) {
                return;
            }
            if (!keep or c.sse.finished) {
                c.sse.finished = true;
                try wire.finishChunks(c.allocator(), &c.transport.output);
                c.stream_done = true;
            } else if (c.transport.output.items.len == 0 and c.sse.tick != 0) {
                c.sse.due = c.server.loop.now() + @as(u64, c.sse.tick) * 1_000_000;
            }
            try c.flush();
        }

        fn startProxy(c: *Connection, proxy_options: routing.ProxyOptions) !void {
            c.mode = .proxy;
            c.request_state.keep_alive = false;
            c.upstream.deadline = if (proxy_options.timeout_ms == 0)
                null
            else
                c.server.loop.now() + @as(u64, proxy_options.timeout_ms) * 1_000_000;
            if (c.options().deadline) |deadline| {
                c.upstream.deadline = if (c.upstream.deadline) |proxy_deadline|
                    @min(deadline, proxy_deadline)
                else
                    deadline;
            }
            c.upstream.request = try proxy.buildRequest(
                c.request_state.arena.allocator(),
                c.request_state.request.?,
            );
            const family = proxy_options.address.family();
            c.upstream.handle = c.server.loop.openStream(family) catch |err| {
                c.recordError(err);
                try c.fail(.bad_gateway);
                return;
            };
            _ = c.server.loop.connect(
                c.upstream.handle.?,
                proxy_options.address,
                .{ .tag = @intFromPtr(c), .deadline = c.upstream.deadline },
            ) catch |err| {
                c.recordError(err);
                c.closeHandle(&c.upstream.handle);
                try c.fail(.bad_gateway);
                return;
            };
            c.transport.pending += 1;
        }

        fn proxyReceive(c: *Connection) !void {
            _ = try c.server.loop.recv(
                c.upstream.handle.?,
                &c.transport.response_buffer,
                .{ .tag = @intFromPtr(c), .deadline = c.upstream.deadline },
            );
            c.transport.pending += 1;
        }

        fn completed(c: *Connection, result: t.Completion) !void {
            if (result.kind == .work) {
                return c.completeWorker(result);
            }
            if (result.kind == .close) {
                result.check() catch |err| c.recordError(err);
                return;
            }
            if (c.transport.closing) {
                if (result.opened) |h| {
                    c.file.handle = h;
                    c.closeHandle(&c.file.handle);
                }
                return;
            }

            const is_upstream = if (c.upstream.handle) |h|
                h.index == result.handle.index and h.generation == result.handle.generation
            else
                false;
            if (is_upstream) {
                return c.completeProxy(result);
            }
            return c.completeClient(result);
        }

        fn completeClient(c: *Connection, result: t.Completion) !void {
            const read_timed_out = result.kind == .recv and c.transport.read_ahead_timed_out and
                result.status == .canceled;
            if (result.kind == .recv) {
                c.transport.receiving = false;
                c.transport.read_ahead = false;
                c.transport.read_ahead_deadline = null;
                c.transport.read_ahead_id = null;
                c.transport.read_ahead_timed_out = false;
            }
            if (read_timed_out) {
                c.closeWithError(error.TimedOut);
                return;
            }
            const eof = (result.kind == .read or result.kind == .recv) and result.status == .eof;
            if (result.status != .ok and !eof) {
                result.check() catch |err| c.recordError(err);
                if (result.kind == .open and result.status != .timed_out and
                    result.status != .canceled)
                {
                    try c.fail(.not_found);
                    return;
                }
                c.close();
                return;
            }
            switch (result.kind) {
                .recv => {
                    if (result.bytes == 0 or result.status == .eof) {
                        c.transport.read_eof = true;
                        // Receiving EOF only closes the peer's send direction; SSE owns
                        // its remaining output until the producer ends or a write fails.
                        if (c.mode == .sse) return;
                    }
                    if (result.bytes == 0) {
                        // A peer may half-close as soon as its last request is written.
                        // SEND still owns the batch and its admission/observation entries.
                        if (c.transport.sending and c.batch.len != 0) return;
                        if (c.mode == .reading and c.input().len != 0) {
                            try c.process();
                        } else {
                            c.close();
                        }
                        return;
                    }
                    if (c.mode == .sse) {
                        c.close();
                        return;
                    }
                    if (c.mode == .reading and c.needsRequestObservation()) {
                        c.request_state.observation.start(
                            c.server.loop.now() / 1_000_000,
                            c.server.config.metrics,
                        );
                    }
                    c.compactInput();
                    try c.transport.input.appendSlice(
                        c.allocator(),
                        c.transport.scratch[0..result.bytes],
                    );
                    // At most one scratch-sized read can arrive while the copied batch is
                    // sending. Do not parse, acquire admission or pin input until SEND retires.
                    if (c.transport.sending and c.batch.len != 0) return;
                    if (c.mode == .websocket) {
                        try c.processWs();
                    } else {
                        try c.process();
                    }
                },
                .send => {
                    c.transport.sending = false;
                    c.transport.tx.clearRetainingCapacity();
                    try c.afterSend();
                },
                .open => {
                    c.file.handle = result.opened orelse return error.MissingFile;
                    _ = try c.server.loop.stat(c.file.handle.?, c.options());
                    c.transport.pending += 1;
                },
                .stat => {
                    if (result.file_info.kind != .file) {
                        c.closeHandle(&c.file.handle);
                        try c.fail(.not_found);
                        return;
                    }
                    try c.prepareFile(result.file_info);
                    try c.headers(c.request_state.response, c.file.size, false);
                    try c.flush();
                },
                .read => {
                    if (result.bytes == 0 or result.bytes > c.file.size - (c.file.offset - c.file.start_offset)) {
                        c.close();
                        return;
                    }
                    c.file.offset += result.bytes;
                    try c.transport.output.appendSlice(
                        c.allocator(),
                        c.transport.response_buffer[0..result.bytes],
                    );
                    try c.flush();
                },
                else => unreachable,
            }
        }

        fn completeWorker(c: *Connection, result: t.Completion) !void {
            c.worker.active = false;
            c.worker.id = null;
            // A callback can report a specific failure even after cancellation was requested.
            const callback_failed = c.recordHandlerFailure();
            result.check() catch |err| c.recordError(err);
            if (c.transport.closing or result.status != .ok) {
                // A completed callback can return a stream after cancellation.
                // Retain it for releaseRequest so its close hook still runs once.
                if (c.worker.kind == .http) {
                    c.request_state.response = c.worker.response;
                }
                c.close();
                return;
            }
            if (c.worker.kind == .websocket) {
                c.worker.kind = .http;
                if (callback_failed) {
                    c.endWs(1011);
                } else {
                    try wsSend(c, .text, c.worker.result);
                }
                c.worker.arena.?.deinit();
                c.worker.arena = null;
                try c.flush();
                try c.processWs();
            } else {
                if (c.worker_proxy) |proxy_options| {
                    c.worker_proxy = null;
                    try c.dispatch(.{ .proxy = proxy_options });
                } else {
                    try c.dispatch(.{ .response = c.worker.response });
                }
            }
            return;
        }

        fn completeProxy(c: *Connection, result: t.Completion) !void {
            if (result.status != .ok and result.status != .eof) {
                result.check() catch |err| c.recordError(err);
                c.closeHandle(&c.upstream.handle);
                try c.fail(if (result.status == .timed_out) .gateway_timeout else .bad_gateway);
                return;
            }
            switch (result.kind) {
                .connect => {
                    _ = try c.server.loop.sendAll(
                        c.upstream.handle.?,
                        c.upstream.request,
                        .{ .tag = @intFromPtr(c), .deadline = c.upstream.deadline },
                    );
                    c.transport.pending += 1;
                },
                .send => try c.proxyReceive(),
                .recv => {
                    const limit = c.request_state.entry.?.proxy.?.max_response_bytes;
                    if (result.bytes > limit -| c.upstream.input.items.len) {
                        c.recordError(error.UpstreamResponseTooLarge);
                        c.closeHandle(&c.upstream.handle);
                        try c.fail(.bad_gateway);
                        return;
                    }
                    try c.upstream.input.appendSlice(
                        c.allocator(),
                        c.transport.response_buffer[0..result.bytes],
                    );
                    const done = framing.complete(
                        c.upstream.input.items,
                        result.status == .eof or result.bytes == 0,
                        c.request_state.request.?.method == .HEAD,
                    ) catch |err| {
                        c.recordError(err);
                        c.closeHandle(&c.upstream.handle);
                        try c.fail(.bad_gateway);
                        return;
                    };
                    if (done) {
                        c.closeHandle(&c.upstream.handle);
                        const forwarded = proxy.forwardResponse(
                            c.request_state.arena.allocator(),
                            c.upstream.input.items,
                        ) catch |err| {
                            c.recordError(err);
                            try c.fail(.bad_gateway);
                            return;
                        };
                        c.mode = .response;
                        c.request_state.observation.status = finalProxyStatus(
                            c.upstream.input.items,
                        );
                        try c.transport.output.appendSlice(c.allocator(), forwarded);
                        try c.flush();
                    } else {
                        try c.proxyReceive();
                    }
                },
                else => unreachable,
            }
            return;
        }
    };

    fn init(self: *Self, config: config_types.Config) !void {
        self.* = .{
            .config = config,
            .loop = undefined,
            .budget = .{ .backing = config.gpa, .limit = config.max_memory_bytes },
            .router = undefined,
            .admission = .{
                .max_inflight = config.max_inflight_requests,
                .max_websockets = config.max_websocket_connections,
                .max_per_second = config.max_requests_per_second,
            },
        };
        self.router = try routing.Router.init(self.budget.allocator(), config.routes);
        errdefer self.router.deinit();
        try self.loop.init(std.heap.page_allocator, try loopOptions(config));
        errdefer self.loop.deinit() catch
            @panic("initialized empty server loop could not be released");
        self.listener = try self.loop.listen(config.address, .{ .backlog = 256 });
    }

    fn accept(self: *Self) !void {
        if (self.draining or self.accepting or
            self.connections.items.len >= self.config.max_connections or
            self.loop.now() < self.retry_accept)
        {
            return;
        }
        _ = try self.loop.accept(self.listener.?, .{});
        // The backoff only gates resubmission. A new failed completion will arm it again.
        self.retry_accept = 0;
        self.accepting = true;
        self.listener_pending += 1;
    }

    fn beginDrain(self: *Self, immediate: bool) void {
        if (!self.draining) {
            self.draining = true;
            const shutdown_timeout_ns = @as(u64, self.config.shutdown_timeout_ms) * 1_000_000;
            self.drain_until = self.loop.now() + shutdown_timeout_ns;
            if (self.config.control) |control| {
                control.state.store(.draining, .release);
            }
            if (self.listener) |h| {
                self.loop.close(h, .{}) catch |err| if (err != error.NativeFailure) {
                    @panic("invalid listener");
                };
                self.listener = null;
                self.listener_pending += 1;
            }
        }
        for (self.connections.items) |c| {
            if (immediate or (c.request_state.request == null and c.batch.len == 0)) {
                c.close();
            }
        }
    }

    // Application timers and unsignaled control changes still need the historical
    // 20 ms polling bound. Native operation deadlines are enforced by IoRuntime.
    fn needsPeriodicPoll(self: *const Self, memory_pressure: bool) bool {
        if (self.config.control != null or self.draining or self.retry_accept != 0 or
            memory_pressure) return true;
        for (self.connections.items) |c| {
            if (c.transport.read_ahead_deadline != null) return true;
            if (c.transport.closing) continue;
            if (c.mode == .sse and c.sse.due != 0) return true;
            if (c.mode == .websocket and c.websocket.deadline != 0) return true;
        }
        return false;
    }

    fn run(self: *Self) !void {
        if (self.config.ready) |callback| {
            callback(try self.loop.localAddress(self.listener.?));
        }
        try self.accept();
        var failure: ?io.Error = null;
        var poll_recovery: PollRecovery = .{};
        while (!self.draining or self.connections.items.len != 0 or self.listener_pending != 0) {
            if (self.config.control) |control| {
                switch (control.command.load(.acquire)) {
                    .none => {},
                    .shutdown => self.beginDrain(false),
                    .close => self.beginDrain(true),
                }
            }
            if (self.draining and self.loop.now() >= self.drain_until) {
                self.beginDrain(true);
            }
            const memory_pressure = self.budget.isUnderPressure();
            var wait: t.Wait = .forever;
            if (self.needsPeriodicPoll(memory_pressure)) {
                // One snapshot bounds this pass; queued success still wins cancellation races.
                // Sampling per connection adds linear clock overhead to every keepalive batch.
                const poll_now = self.loop.now();
                var poll_until = poll_now + 20_000_000;
                for (self.connections.items) |c| {
                    if (c.transport.read_ahead_deadline != null) {
                        if (c.readAheadDeadline(poll_now)) |deadline| {
                            poll_until = @min(poll_until, deadline);
                        }
                    }
                    // Pending receives use scratch, not idle arena storage. A
                    // parsed request or worker still pins its arena until finish.
                    if (memory_pressure and !c.transport.closing and c.mode == .reading and
                        c.request_state.request == null and !c.worker.active)
                    {
                        _ = c.request_state.arena.reset(.free_all);
                    }
                    if (!c.transport.closing and c.mode == .sse and c.sse.due != 0 and
                        self.loop.now() >= c.sse.due)
                    {
                        c.pumpSse() catch |err| c.closeWithError(err);
                    }
                    if (!c.transport.closing and c.mode == .websocket and c.websocket.deadline != 0 and
                        self.loop.now() >= c.websocket.deadline)
                    {
                        c.close();
                    }
                }
                wait = .{ .until = poll_until };
            }
            var results: [128]t.Completion = undefined;
            const count = self.loop.poll(
                &results,
                wait,
            ) catch |err| {
                const detail = self.loop.failure();
                failure = err;
                self.beginDrain(true);
                poll_recovery.onFailure(.running, err, detail, self.config.on_diagnostic);
                continue;
            };
            poll_recovery = .{};
            for (results[0..count]) |result| {
                if (result.tag == 0) {
                    self.listener_pending -= 1;
                    if (result.kind == .accept) {
                        self.accepting = false;
                        if (result.accepted) |h| {
                            const c = self.budget.allocator().create(Connection) catch {
                                self.loop.close(h, .{}) catch |err|
                                    if (err != error.NativeFailure) {
                                        return err;
                                    };
                                self.listener_pending += 1;
                                continue;
                            };
                            c.* = .{
                                .server = self,
                                .peer = result.peer,
                                .transport = .{ .handle = h },
                                .request_state = .{
                                    .arena = std.heap.ArenaAllocator.init(self.budget.allocator()),
                                },
                            };
                            self.connections.append(self.budget.allocator(), c) catch {
                                self.budget.allocator().destroy(c);
                                self.loop.close(h, .{}) catch |err|
                                    if (err != error.NativeFailure) {
                                        return err;
                                    };
                                self.listener_pending += 1;
                                continue;
                            };
                            if (self.config.metrics) |collector| {
                                collector.connectionOpened();
                            }
                            self.loop.noDelay(h, true) catch |err| {
                                // TCP_NODELAY is optional; keep the usable connection and
                                // record the failure.
                                diagnostics.notify(self.config.on_diagnostic, .{
                                    .event = .tcp_nodelay_failed,
                                    .level = .warn,
                                    .error_name = @errorName(err),
                                    .native = if (self.loop.failure()) |detail|
                                        detail.native
                                    else
                                        null,
                                });
                            };
                            if (self.draining) {
                                c.close();
                            } else {
                                c.receive() catch |err| c.closeWithError(err);
                            }
                        } else if (!self.draining) {
                            self.retry_accept = self.loop.now() + @as(
                                u64,
                                self.config.accept_backoff_ms,
                            ) * 1_000_000;
                        }
                    }
                } else {
                    const c: *Connection = @ptrFromInt(result.tag);
                    c.transport.pending -= 1;
                    c.completed(result) catch |err| c.closeWithError(err);
                }
            }
            self.reap();
            self.accept() catch |err| {
                failure = err;
                self.beginDrain(true);
            };
        }
        if (self.config.control) |control| {
            control.state.store(.stopped, .release);
        }
        if (failure) |err| {
            return err;
        }
    }

    fn reap(self: *Self) void {
        var i: usize = 0;
        while (i < self.connections.items.len) {
            const c = self.connections.items[i];
            if (!c.transport.closing or c.transport.pending != 0) {
                i += 1;
                continue;
            }
            c.releaseRequest(c.stream_end_on_close);
            c.finishBatch(false);
            c.finishObservation(false);
            if (c.worker.arena) |*arena| {
                arena.deinit();
            }
            c.request_state.deinit(&c.server.budget);
            c.transport.input.deinit(c.allocator());
            c.transport.output.deinit(c.allocator());
            c.transport.tx.deinit(c.allocator());
            c.websocket.fragments.deinit(c.allocator());
            c.upstream.input.deinit(c.allocator());
            if (self.config.metrics) |collector| {
                collector.connectionClosed();
            }
            _ = self.connections.swapRemove(i);
            self.budget.allocator().destroy(c);
        }
    }

    fn deinit(self: *Self) void {
        // Exceptional exits use the same retirement rule as graceful and forced shutdown.
        self.beginDrain(true);
        var poll_recovery: PollRecovery = .{};
        while (self.connections.items.len != 0 or self.listener_pending != 0) {
            var results: [128]t.Completion = undefined;
            const count = self.loop.poll(&results, .forever) catch |err| {
                poll_recovery.onFailure(
                    .cleanup,
                    err,
                    self.loop.failure(),
                    self.config.on_diagnostic,
                );
                continue;
            };
            poll_recovery = .{};
            for (results[0..count]) |result| {
                if (result.tag == 0) {
                    self.listener_pending -= 1;
                    if (result.accepted) |h| {
                        self.loop.close(h, .{}) catch |err| if (err != error.NativeFailure) {
                            @panic("invalid accepted handle");
                        };
                        self.listener_pending += 1;
                    }
                } else {
                    const c: *Connection = @ptrFromInt(result.tag);
                    c.transport.pending -= 1;
                    c.completed(result) catch |err| c.closeWithError(err);
                }
            }
            self.reap();
        }
        self.loop.deinit() catch @panic("unretired I/O resources");
        self.connections.deinit(self.budget.allocator());
        self.router.deinit();
        std.debug.assert(self.budget.used == 0);
        if (self.config.control) |control| {
            control.state.store(.stopped, .release);
        }
    }
};

fn finalProxyStatus(bytes: []const u8) u16 {
    // Framing has already validated every informational head and the final response, including
    // each status line and its terminator.
    var offset: usize = 0;
    while (true) {
        std.debug.assert(bytes.len >= offset + 12);
        const digits = bytes[offset + 9 ..][0..3];
        std.debug.assert(std.ascii.isDigit(digits[0]) and std.ascii.isDigit(digits[1]) and
            std.ascii.isDigit(digits[2]));
        const status = std.fmt.parseInt(u16, digits, 10) catch unreachable;
        if (status >= 200) {
            return status;
        }
        offset = (std.mem.indexOfPos(u8, bytes, offset, "\r\n\r\n") orelse unreachable) + 4;
    }
}

test "accept recovery clears backoff only after a retry is submitted" {
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();

    const future = server.loop.now() + 5_000_000_000;
    server.retry_accept = future;
    try server.accept();
    try std.testing.expectEqual(future, server.retry_accept);
    try std.testing.expect(!server.accepting);
    try std.testing.expect(server.needsPeriodicPoll(false));

    server.retry_accept = 1;
    try server.accept();
    try std.testing.expect(server.accepting);
    try std.testing.expectEqual(@as(usize, 1), server.listener_pending);
    try std.testing.expectEqual(@as(u64, 0), server.retry_accept);
    try std.testing.expect(!server.needsPeriodicPoll(false));
}

test "invalid websocket close is consumed once and awaits a fresh acknowledgement" {
    const Probe = struct {
        var closes: usize = 0;

        fn handle(_: websocket_types.WsConn, message: websocket_types.WsMessage) void {
            if (message.opcode == .close) closes += 1;
        }
    };
    Probe.closes = 0;
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();
    var connection: Server.Connection = .{
        .server = &server,
        .transport = .{ .handle = null, .sending = true, .receiving = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(server.budget.allocator()) },
        .mode = .websocket,
        .websocket = .{ .handler = Probe.handle },
    };
    defer connection.request_state.deinit(&server.budget);
    defer connection.transport.input.deinit(connection.allocator());
    defer connection.transport.output.deinit(connection.allocator());

    try connection.transport.input.appendSlice(
        connection.allocator(),
        &.{ 0x88, 0x82, 0x01, 0x01, 0, 0, 0x03, 0xe8 },
    );
    try connection.processWs();
    const deadline = connection.websocket.deadline;
    try std.testing.expect(deadline > server.loop.now());
    try std.testing.expect(connection.websocket.closing);
    try std.testing.expectEqual(@as(usize, 0), connection.input().len);
    try std.testing.expectEqualSlices(u8, &.{ 0x88, 2, 0x03, 0xea }, connection.transport.output.items);

    try connection.processWs();
    try std.testing.expectEqual(@as(usize, 0), Probe.closes);
    try std.testing.expectEqual(deadline, connection.websocket.deadline);
    try std.testing.expect(!connection.transport.closing);

    try connection.transport.input.appendSlice(
        connection.allocator(),
        &.{ 0x88, 0x82, 0, 0, 0, 0, 0x03, 0xe8 },
    );
    try connection.processWs();
    try std.testing.expectEqual(@as(usize, 1), Probe.closes);
    try std.testing.expectEqual(@as(u64, 0), connection.websocket.deadline);
    try std.testing.expectEqual(@as(usize, 0), connection.input().len);
}

test "SSE read EOF preserves writes while websocket EOF still closes" {
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();
    for ([_]state.Mode{ .sse, .websocket }) |mode| {
        var connection: Server.Connection = .{
            .server = &server,
            .transport = .{ .handle = null, .receiving = true },
            .request_state = .{ .arena = std.heap.ArenaAllocator.init(server.budget.allocator()) },
            .mode = mode,
        };
        defer connection.request_state.deinit(&server.budget);
        try connection.completeClient(.{
            .id = null,
            .handle = t.invalid_handle,
            .kind = .recv,
            .status = .eof,
        });
        try std.testing.expect(connection.transport.read_eof);
        try std.testing.expect(!connection.transport.receiving);
        try std.testing.expectEqual(mode == .websocket, connection.transport.closing);
        if (mode == .sse) {
            // afterSend calls receive before the producer: this must remain a no-op.
            try connection.receive();
            try std.testing.expect(!connection.transport.closing);
            try std.testing.expect(!connection.transport.receiving);
        }
    }
}

test "server polls periodically only for application timers control and memory pressure" {
    var server: Server = .{
        .config = .{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
        },
        .loop = undefined,
        .budget = undefined,
        .router = undefined,
        .admission = .{},
    };
    try std.testing.expect(!server.needsPeriodicPoll(false));
    try std.testing.expect(server.needsPeriodicPoll(true));

    var control: @import("control.zig").ServerControl = .{};
    server.config.control = &control;
    try std.testing.expect(server.needsPeriodicPoll(false));
    server.config.control = null;
    server.draining = true;
    try std.testing.expect(server.needsPeriodicPoll(false));
    server.draining = false;
    server.retry_accept = 1;
    try std.testing.expect(server.needsPeriodicPoll(false));
    server.retry_accept = 0;
    try std.testing.expect(!server.needsPeriodicPoll(false));

    // Only initialized timer and transport fields are inspected by the selector.
    var connection: Server.Connection = .{
        .server = &server,
        .transport = .{ .handle = null },
        .request_state = undefined,
    };
    var connections = [_]*Server.Connection{&connection};
    server.connections = .empty;
    server.connections.items = &connections;
    server.connections.capacity = connections.len;
    try std.testing.expect(!server.needsPeriodicPoll(false));
    connection.transport.read_ahead_deadline = 1;
    try std.testing.expect(server.needsPeriodicPoll(false));
    connection.transport.read_ahead_deadline = null;

    connection.sse.due = 1;
    connection.websocket.deadline = 1;
    try std.testing.expect(!server.needsPeriodicPoll(false));
    connection.mode = .sse;
    try std.testing.expect(server.needsPeriodicPoll(false));
    connection.sse.due = 0;
    try std.testing.expect(!server.needsPeriodicPoll(false));
    connection.mode = .websocket;
    try std.testing.expect(server.needsPeriodicPoll(false));
    connection.websocket.deadline = 0;
    try std.testing.expect(!server.needsPeriodicPoll(false));

    connection.sse.due = 1;
    connection.websocket.deadline = 1;
    connection.transport.closing = true;
    try std.testing.expect(!server.needsPeriodicPoll(false));
    connection.mode = .sse;
    try std.testing.expect(!server.needsPeriodicPoll(false));
}

test "proxy observation skips informational status heads" {
    try std.testing.expectEqual(
        @as(u16, 201),
        finalProxyStatus("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 201 Created\r\ncontent-length: 0\r\n\r\n"),
    );
}

test "streaming uploads release wire storage and keep one deadline and lifecycle" {
    const Probe = struct {
        inits: usize = 0,
        deinits: usize = 0,
        finals: usize = 0,
        bytes: usize = 0,
        guards: usize = 0,

        fn guard(ctx: *context_types.Context) !?response_types.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx.application_state.?));
            self.guards += 1;
            return null;
        }

        fn init(ctx: *context_types.Context) !?*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(ctx.application_state.?));
            self.inits += 1;
            return self;
        }

        fn body(_: *context_types.Context, ptr: ?*anyopaque, data: []const u8, final: bool) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.bytes += data.len;
            if (final) self.finals += 1;
        }

        fn deinit(_: *context_types.Context, ptr: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.deinits += 1;
        }

        fn handle(_: *context_types.Context) !response_types.Response {
            return .{};
        }
    };
    var probe: Probe = .{};
    const routes = [_]routing.Route{.{
        .method = .POST,
        .path = "/upload",
        .handler = Probe.handle,
        .before_body = Probe.guard,
        .on_body = Probe.body,
        .body_stream_init = Probe.init,
        .body_stream_deinit = Probe.deinit,
    }};
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &routes,
        .application_state = &probe,
        .executor = .disabled,
        .max_connections = 1,
        .max_body_size = 1024 * 1024,
        .request_timeout_ms = 50,
    });
    defer server.deinit();
    var connection: Server.Connection = .{
        .server = &server,
        // Receives are deliberately parked; feed each fragment through the actual
        // request path without needing a native peer or resetting request time.
        .transport = .{ .handle = null, .receiving = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) },
    };
    defer connection.request_state.deinit(&connection.server.budget);
    defer connection.transport.input.deinit(connection.allocator());
    defer connection.finishObservation(false);
    defer connection.releaseRequest(.cancelled);
    try connection.transport.input.appendSlice(
        connection.allocator(),
        "POST /upload HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n100000\r\n",
    );
    try std.testing.expect(try connection.readHead());
    const deadline = connection.options().deadline;
    try std.testing.expect(deadline != null);
    try std.testing.expect(!try connection.readBody());
    const payload: [1024]u8 = @splat('a');
    for (0..1024) |_| {
        try connection.transport.input.appendSlice(connection.allocator(), &payload);
        try std.testing.expect(!try connection.readBody());
        try std.testing.expectEqual(@as(usize, 0), connection.transport.input.items.len);
        try std.testing.expect(connection.transport.input.capacity <= 2048);
        try std.testing.expectEqual(deadline, connection.options().deadline);
    }
    try std.testing.expectEqual(@as(usize, 1024 * 1024), probe.bytes);
    try std.testing.expectEqual(@as(usize, 0), probe.finals);
    try connection.transport.input.appendSlice(connection.allocator(), "\r\n0\r\nX: ok\r\n\r\nNEXT");
    try std.testing.expect(try connection.readBody());
    // Re-entering body processing cannot deliver a second final notification.
    try std.testing.expect(try connection.readBody());
    try std.testing.expectEqualStrings("NEXT", connection.input());
    try std.testing.expectEqual(@as(usize, 1), probe.inits);
    try std.testing.expectEqual(@as(usize, 1), probe.guards);
    try std.testing.expectEqual(@as(usize, 1), probe.finals);
    try std.testing.expectEqual(@as(usize, 0), probe.deinits);
    connection.releaseRequest(.complete);
    connection.releaseRequest(.cancelled);
    try std.testing.expectEqual(@as(usize, 1), probe.deinits);
}

test "chunked body allocation failure returns 503 and size rejection returns 413" {
    const allocator = std.testing.allocator;
    var server: Server = undefined;
    try server.init(.{
        .gpa = allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();

    const head = "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n";
    const parsed = http.parseHeadWithLimit(head, 5);
    try std.testing.expect(parsed == .request);

    const cases = [_]struct {
        limit: usize,
        status: std.http.Status,
        error_name: ?[]const u8,
    }{
        .{ .limit = 4, .status = .payload_too_large, .error_name = null },
        .{ .limit = 5, .status = .service_unavailable, .error_name = "OutOfMemory" },
    };
    for (cases) |scenario| {
        server.config.max_body_size = scenario.limit;
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        var connection: Server.Connection = .{
            .server = &server,
            // Hold writes in the output queue without submitting native I/O.
            .transport = .{ .handle = null, .sending = true },
            .request_state = .{
                .arena = std.heap.ArenaAllocator.init(failing.allocator()),
                .request = parsed.request,
            },
        };
        defer connection.request_state.deinit(&connection.server.budget);
        defer connection.transport.input.deinit(connection.allocator());
        defer connection.transport.output.deinit(connection.allocator());
        try connection.transport.input.appendSlice(
            connection.allocator(),
            "5\r\nhello\r\n0\r\n\r\n",
        );

        try std.testing.expect(!try connection.readBody());

        try std.testing.expectEqual(scenario.status, connection.request_state.response.status);
        const observed_error = connection.request_state.observation.error_name;
        if (scenario.error_name) |name| {
            try std.testing.expect(observed_error != null);
            try std.testing.expectEqualStrings(name, observed_error.?);
        } else {
            try std.testing.expectEqual(null, observed_error);
        }
        try std.testing.expect(connection.transport.output.items.len != 0);
    }
}

test "websocket upgrade separates allocation failure and preserves the first error" {
    const handlers = struct {
        fn ignore(_: websocket_types.WsConn, _: websocket_types.WsMessage) void {}
    };
    const allocator = std.testing.allocator;
    var server: Server = undefined;
    try server.init(.{
        .gpa = allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();

    const valid = "GET / HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n" ++
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    const cases = [_]struct {
        input: []const u8,
        status: std.http.Status,
        cause: anyerror,
    }{
        .{
            .input = "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
            .status = .bad_request,
            .cause = error.InvalidHandshake,
        },
        .{ .input = valid, .status = .service_unavailable, .cause = error.OutOfMemory },
    };
    for (cases) |scenario| {
        const parsed = http.parse(scenario.input);
        try std.testing.expect(parsed == .request);
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        var connection: Server.Connection = .{
            .server = &server,
            .transport = .{ .handle = null, .sending = true },
            .request_state = .{
                .arena = std.heap.ArenaAllocator.init(failing.allocator()),
                .request = parsed.request,
            },
        };
        defer connection.request_state.deinit(&connection.server.budget);
        defer connection.transport.output.deinit(connection.allocator());
        connection.request_state.observation.start(0, null);

        try connection.startWebSocket(response_types.Response.upgrade(handlers.ignore));
        connection.closeWithError(error.SecondaryFailure);
        const event = connection.request_state.observation.finish(1, false).?;

        try std.testing.expectEqual(@backingInt(scenario.status), event.status);
        try std.testing.expectEqualStrings(@errorName(scenario.cause), event.error_name.?);
        try std.testing.expect(connection.transport.closing);
    }
}

const ProxyDispatchTest = struct {
    entry: routing.Entry = undefined,
    server: Server = undefined,
    connection: Server.Connection = undefined,

    const route = routing.proxyRoute(.GET, "/", .{ .address = t.Address.loopback(0) });
    const middleware = @import("../middleware.zig");
    const guarded_route: routing.Route = .{
        .method = .GET,
        .path = "/",
        .handler = middleware.compose(
            .{middleware.requireHeader("authorization", "allowed")},
            route.handler,
        ),
        .proxy = route.proxy,
    };

    fn init(self: *ProxyDispatchTest, selected: routing.Route, request: []const u8) !void {
        self.entry = .{
            .method = selected.method,
            .path = selected.path,
            .handler = selected.handler,
            .proxy = selected.proxy,
        };
        try self.server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
            .executor = .disabled,
            .max_connections = 1,
        });
        self.connection = .{
            .server = &self.server,
            // Keep client writes queued, as in the neighboring response tests.
            .transport = .{ .handle = null, .sending = true },
            .request_state = .{
                .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
                .request = http.parse(request).request,
                .entry = &self.entry,
            },
        };
    }

    fn deinit(self: *ProxyDispatchTest) void {
        self.connection.request_state.deinit(&self.server.budget);
        self.connection.transport.output.deinit(self.connection.allocator());
        self.server.deinit();
    }

    fn execute(self: *ProxyDispatchTest, worker: bool) !void {
        if (worker) {
            _ = try Server.Connection.runHandler(&self.connection, 0);
            try self.connection.completed(.{
                .id = null,
                .handle = t.invalid_handle,
                .kind = .work,
                .status = .ok,
            });
        } else {
            try self.connection.process();
        }
    }
};

test "proxy middleware rejection responds before any upstream dispatch on loop and worker" {
    for ([_]bool{ false, true }) |worker| {
        var fixture: ProxyDispatchTest = .{};
        try fixture.init(
            ProxyDispatchTest.guarded_route,
            "GET / HTTP/1.1\r\nHost: upstream\r\n\r\n",
        );
        defer fixture.deinit();

        try fixture.execute(worker);

        const connection = &fixture.connection;
        try std.testing.expectEqual(.response, connection.mode);
        try std.testing.expectEqual(.unauthorized, connection.request_state.response.status);
        try std.testing.expect(std.mem.endsWith(
            u8,
            connection.transport.output.items,
            "unauthorized\n",
        ));
        try std.testing.expectEqual(null, connection.upstream.handle);
        try std.testing.expectEqualStrings("", connection.upstream.request);
        try std.testing.expectEqual(@as(usize, 0), connection.transport.pending);
        try std.testing.expectEqual(null, connection.worker_proxy);
        try std.testing.expectEqual(null, connection.request_state.observation.error_name);
    }
}

test "authorized and bare proxy handlers dispatch without mapping the proxy sentinel" {
    for ([_]routing.Route{ ProxyDispatchTest.guarded_route, ProxyDispatchTest.route }) |route| {
        for ([_]bool{ false, true }) |worker| {
            var fixture: ProxyDispatchTest = .{};
            try fixture.init(
                route,
                "GET / HTTP/1.1\r\nHost: upstream\r\n" ++
                    "Authorization: allowed\r\n\r\n",
            );
            defer fixture.deinit();

            // Probe proxy target validation only after parsing a valid HTTP request.
            fixture.connection.request_state.request.?.target = "/#fragment";

            try std.testing.expectError(error.InvalidRequest, fixture.execute(worker));

            const connection = &fixture.connection;
            try std.testing.expectEqual(.proxy, connection.mode);
            try std.testing.expectEqual(@as(usize, 0), connection.transport.output.items.len);
            try std.testing.expectEqual(null, connection.upstream.handle);
            try std.testing.expectEqual(null, connection.worker_proxy);
            try std.testing.expectEqual(null, connection.worker.failure);
            try std.testing.expectEqual(null, connection.request_state.observation.error_name);
        }
    }
}

test "proxy policy errors and a sentinel without proxy options retain handler error mapping" {
    const handler = struct {
        fn fail(_: *context_types.Context) !response_types.Response {
            return error.ProxyPolicyFailure;
        }
    };
    const cases = [_]struct { route: routing.Route, cause: anyerror }{
        .{
            .route = .{
                .method = .GET,
                .path = "/",
                .handler = handler.fail,
                .proxy = ProxyDispatchTest.route.proxy,
            },
            .cause = error.ProxyPolicyFailure,
        },
        .{
            .route = .{
                .method = .GET,
                .path = "/",
                .handler = ProxyDispatchTest.route.handler,
            },
            .cause = error.ProxyRouteDispatchedByServer,
        },
    };
    for (cases) |scenario| {
        for ([_]bool{ false, true }) |worker| {
            var fixture: ProxyDispatchTest = .{};
            try fixture.init(scenario.route, "GET / HTTP/1.1\r\nHost: upstream\r\n\r\n");
            defer fixture.deinit();

            try fixture.execute(worker);

            const connection = &fixture.connection;
            try std.testing.expectEqual(.response, connection.mode);
            try std.testing.expectEqual(
                .internal_server_error,
                connection.request_state.response.status,
            );
            try std.testing.expectEqualStrings(
                @errorName(scenario.cause),
                connection.request_state.observation.error_name.?,
            );
            try std.testing.expectEqual(null, connection.upstream.handle);
            try std.testing.expectEqualStrings("", connection.upstream.request);
            try std.testing.expectEqual(null, connection.worker.failure);
        }
    }
}

test "handler failures keep the original error in server observations only" {
    const handlers = struct {
        fn route(_: *context_types.Context) !response_types.Response {
            return error.InternalRouteFailure;
        }

        fn missing(_: *context_types.Context) !response_types.Response {
            return error.InternalFallbackFailure;
        }
    };

    const allocator = std.testing.allocator;
    var collector: @import("metrics.zig").Collector = .{};
    var server: Server = undefined;
    try server.init(.{
        .gpa = allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
        .metrics = &collector,
        .not_found = handlers.missing,
    });
    defer server.deinit();

    const parsed = http.parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try std.testing.expect(parsed == .request);
    const cases = [_]struct { entry: ?*const routing.Entry, cause: anyerror }{
        .{
            .entry = &.{ .method = .GET, .handler = handlers.route },
            .cause = error.InternalRouteFailure,
        },
        .{ .entry = null, .cause = error.InternalFallbackFailure },
    };
    for (cases) |scenario| {
        var connection: Server.Connection = .{
            .server = &server,
            .transport = .{ .handle = null, .sending = true },
            .request_state = .{
                .arena = std.heap.ArenaAllocator.init(allocator),
                .request = parsed.request,
                .entry = scenario.entry,
            },
        };
        defer connection.request_state.deinit(&connection.server.budget);
        defer connection.transport.output.deinit(connection.allocator());

        const response = (try connection.callHandler()).response;
        try connection.respond(response);

        const error_name = @errorName(scenario.cause);
        try std.testing.expectEqual(.internal_server_error, response.status);
        try std.testing.expectEqualStrings("application/json", response.content_type);
        try std.testing.expect(std.mem.indexOf(u8, response.body, error_name) == null);
        const payload = try std.json.parseFromSlice(
            struct { code: []const u8, message: []const u8 },
            allocator,
            response.body,
            .{},
        );
        defer payload.deinit();
        try std.testing.expectEqualStrings("internal_server_error", payload.value.code);
        try std.testing.expectEqualStrings("Internal server error", payload.value.message);

        const observed_error = connection.request_state.observation.error_name;
        try std.testing.expect(observed_error != null);
        try std.testing.expectEqualStrings(error_name, observed_error.?);
    }
    try std.testing.expectEqual(cases.len, collector.total_errors.load(.monotonic));
}

test "worker completion publishes callback and operation errors on the loop" {
    const allocator = std.testing.allocator;
    var collector: @import("metrics.zig").Collector = .{};
    var server: Server = undefined;
    try server.init(.{
        .gpa = allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
        .metrics = &collector,
    });
    defer server.deinit();

    const cases = [_]struct {
        status: t.Status,
        expected: anyerror,
        callback_error: ?anyerror = null,
        earlier_error: ?anyerror = null,
        websocket: bool = false,
    }{
        .{ .status = .timed_out, .expected = error.TimedOut },
        .{ .status = .failed, .expected = error.NativeFailure },
        .{
            .status = .ok,
            .expected = error.MessageHandlerFailure,
            .callback_error = error.MessageHandlerFailure,
            .websocket = true,
        },
        .{
            .status = .canceled,
            .expected = error.RequestHandlerFailure,
            .callback_error = error.RequestHandlerFailure,
        },
        .{
            .status = .canceled,
            .expected = error.EarlierFailure,
            .callback_error = error.RequestHandlerFailure,
            .earlier_error = error.EarlierFailure,
        },
    };
    for (cases) |scenario| {
        var connection: Server.Connection = .{
            .server = &server,
            .mode = if (scenario.websocket) .websocket else .reading,
            .transport = .{ .handle = null, .sending = true, .receiving = true },
            .request_state = .{ .arena = std.heap.ArenaAllocator.init(allocator) },
            .worker = .{
                .active = true,
                .kind = if (scenario.websocket) .websocket else .http,
                .failure = scenario.callback_error,
                .arena = if (scenario.websocket) std.heap.ArenaAllocator.init(allocator) else null,
            },
        };
        defer connection.request_state.deinit(&connection.server.budget);
        defer connection.transport.output.deinit(connection.allocator());
        defer {
            if (connection.worker.arena) |*arena| {
                arena.deinit();
            }
        }
        connection.request_state.observation.start(0, &collector);
        if (scenario.earlier_error) |err| {
            connection.closeWithError(err);
        }

        try connection.completed(.{
            .id = null,
            .handle = t.invalid_handle,
            .kind = .work,
            .status = scenario.status,
            .failure = if (scenario.status == .failed) .{ .kind = error.NativeFailure } else null,
        });
        const event = connection.request_state.observation.finish(1, false).?;
        try std.testing.expectEqualStrings(@errorName(scenario.expected), event.error_name.?);
        try std.testing.expect(!connection.worker.active and connection.worker.failure == null);
        if (scenario.websocket) {
            try std.testing.expect(connection.websocket.closing);
            try std.testing.expectEqualSlices(
                u8,
                &.{ 0x88, 2, 0x03, 0xf3 },
                connection.transport.output.items,
            );
        } else {
            try std.testing.expect(connection.transport.closing);
        }
    }
    try std.testing.expectEqual(@as(u64, 3), collector.total_errors.load(.monotonic));
}

test "stream close distinguishes delivery, interruption, and server output failure" {
    const Stream = response_types.Stream;
    const Probe = struct {
        producer_fails: bool,
        ends: usize = 0,
        end: ?Stream.End = null,

        fn next(raw: *anyopaque, writer: *response_types.StreamWriter) anyerror!void {
            const probe: *const @This() = @ptrCast(@alignCast(raw));
            if (probe.producer_fails) {
                return error.ProducerFailure;
            }
            try writer.writeAll("chunk");
        }

        fn close(raw: *anyopaque, end: Stream.End) void {
            const probe: *@This() = @ptrCast(@alignCast(raw));
            probe.ends += 1;
            probe.end = end;
        }
    };
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        end: Stream.End,
        cause: ?[]const u8 = null,
        deny_output: bool = false,
        producer_fails: bool = false,
    }{
        .{ .end = .complete },
        .{ .end = .cancelled, .cause = "TimedOut" },
        .{ .end = .failed, .cause = "OutOfMemory", .deny_output = true },
        .{ .end = .failed, .cause = "ProducerFailure", .producer_fails = true },
    };
    for (cases) |scenario| {
        var probe: Probe = .{ .producer_fails = scenario.producer_fails };
        var server: Server = undefined;
        try server.init(.{
            .gpa = allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
            .executor = .disabled,
            .max_connections = 1,
        });
        defer server.deinit();

        const gpa = server.budget.allocator();
        const connection = try gpa.create(Server.Connection);
        connection.* = .{
            .server = &server,
            .mode = .stream,
            .stream_done = scenario.end == .complete,
            .transport = .{ .handle = null, .sending = true },
            .request_state = .{
                .arena = std.heap.ArenaAllocator.init(gpa),
                .response = .{ .stream = .{
                    .state = &probe,
                    .next = Probe.next,
                    .close = Probe.close,
                } },
            },
        };
        server.connections.append(gpa, connection) catch |err| {
            connection.request_state.deinit(&connection.server.budget);
            gpa.destroy(connection);
            return err;
        };
        if (scenario.deny_output) {
            // Reject the first chunk allocation after the previous send has retired.
            server.budget.limit = server.budget.used;
        }

        connection.completed(.{
            .id = null,
            .handle = t.invalid_handle,
            .kind = .send,
            .status = if (scenario.end == .cancelled) .timed_out else .ok,
        }) catch |err| connection.closeWithError(err);
        try std.testing.expect(connection.transport.closing);
        if (scenario.end == .cancelled) {
            connection.closeWithError(error.SecondaryFailure);
        }
        try std.testing.expectEqualDeep(
            scenario.cause,
            connection.request_state.observation.error_name,
        );

        const expected_before_reap: usize = if (scenario.end == .complete) 1 else 0;
        try std.testing.expectEqual(expected_before_reap, probe.ends);

        server.reap();
        try std.testing.expectEqual(@as(usize, 0), server.connections.items.len);
        try std.testing.expectEqual(@as(?Stream.End, scenario.end), probe.end);
        try std.testing.expectEqual(@as(usize, 1), probe.ends);
    }
}

test "request deadlines remain active without metrics or lifecycle callbacks" {
    var application_state: u32 = 42;
    var limiter: @import("../middleware/rate_limit.zig").RateLimitState = .{};
    var request_ids: @import("../middleware/logging.zig").RequestIds = .{};
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .application_state = &application_state,
        .rate_limit_state = &limiter,
        .request_ids = &request_ids,
        .executor = .disabled,
        .max_connections = 2,
        .idle_timeout_ms = 5000,
        .request_timeout_ms = 50,
    });
    defer server.deinit();
    var connection: Server.Connection = .{
        .server = &server,
        .transport = .{ .handle = null },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) },
    };
    defer connection.request_state.deinit(&connection.server.budget);
    defer connection.transport.input.deinit(connection.allocator());
    defer connection.finishObservation(false);
    try connection.transport.input.appendSlice(
        connection.allocator(),
        "GET /clock HTTP/1.1\r\nHost: localhost\r\n\r\n",
    );
    try std.testing.expect(try connection.readHead());
    const ctx = connection.context();
    try std.testing.expect(ctx.application_state.? == @as(*anyopaque, &application_state));
    try std.testing.expect(ctx.rate_limit_state.? == &limiter);
    try std.testing.expect(ctx.request_ids.? == &request_ids);
    try std.testing.expect(connection.request_state.observation.active);
    try std.testing.expectEqual(@as(u64, 0), connection.request_state.observation.id);
    try std.testing.expectEqual(
        @as(?u64, connection.request_state.observation.started_ms * 1_000_000 + 50_000_000),
        connection.options().deadline,
    );
}

test "request contexts and observations retain route templates without parameter values" {
    const handler = struct {
        fn handle(_: *context_types.Context) !response_types.Response {
            return .{};
        }
    };
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{.{ .method = .GET, .path = "/users/:id", .handler = handler.handle }},
        .executor = .disabled,
        .max_connections = 2,
    });
    defer server.deinit();

    for ([_][]const u8{
        "GET /users/private-user?token=private-query HTTP/1.1\r\nHost: localhost\r\n\r\n",
        "HEAD /users/private-user HTTP/1.1\r\nHost: localhost\r\n\r\n",
        "GET /missing/private-user HTTP/1.1\r\nHost: localhost\r\n\r\n",
    }, 0..) |request, index| {
        var connection: Server.Connection = .{
            .server = &server,
            .transport = .{ .handle = null },
            .request_state = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) },
        };
        defer connection.request_state.deinit(&connection.server.budget);
        defer connection.transport.input.deinit(connection.allocator());
        defer connection.finishObservation(false);
        try connection.transport.input.appendSlice(connection.allocator(), request);
        try std.testing.expect(try connection.readHead());
        const ctx = connection.context();
        const expected = if (index == 2) "(unmatched)" else "/users/:id";
        try std.testing.expectEqualStrings(expected, ctx.route_path orelse "(unmatched)");
        const observation = &connection.request_state.observation;
        try std.testing.expectEqualStrings(expected, observation.path[0..observation.path_len]);
    }
}

test "poll recovery caps delays without overflowing and resets after success" {
    var recovery: PollRecovery = .{};
    try std.testing.expectEqual(@as(u32, 1), recovery.nextDelayMs());
    try std.testing.expectEqual(@as(u32, 2), recovery.nextDelayMs());
    for (0..32) |_| {
        const delay_ms = recovery.nextDelayMs();
        try std.testing.expect(delay_ms > 0 and delay_ms <= 1000);
    }
    try std.testing.expectEqual(@as(u32, 1000), recovery.nextDelayMs());

    recovery.attempts = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(u32, 1000), recovery.nextDelayMs());
    try std.testing.expectEqual(std.math.maxInt(u32), recovery.attempts);

    recovery = .{};
    try std.testing.expectEqual(@as(u32, 1), recovery.nextDelayMs());
}

test "server cleanup retains owned state across a poll failure and finishes retirement" {
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 2,
    });
    var initialized = true;
    defer {
        if (initialized) {
            server.deinit();
        }
    }

    const allocator = server.budget.allocator();
    const connection = try allocator.create(Server.Connection);
    connection.* = .{
        .server = &server,
        .transport = .{ .handle = null },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(allocator) },
    };
    server.connections.append(allocator, connection) catch |err| {
        allocator.destroy(connection);
        return err;
    };
    server.beginDrain(true);

    const RetainedState = struct {
        server: *Server,
        retained: bool = false,

        fn observe(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.retained = self.server.connections.items.len == 1 and
                self.server.listener_pending != 0 and self.server.budget.used != 0;
        }
    };
    var observed: RetainedState = .{ .server = &server };
    var fault: io.testing.PollFailure = .{};
    try fault.install(&server.loop, .{
        .on_poll = .{ .context = &observed, .run = RetainedState.observe },
    });
    defer fault.deinit();

    server.deinit();
    initialized = false;
    try std.testing.expect(fault.fired());
    try std.testing.expect(observed.retained);
    try std.testing.expectEqual(@as(usize, 0), server.budget.used);
    try std.testing.expectEqual(@as(usize, 0), server.listener_pending);
}

test "bounded pipeline owns output, observation paths and admission until delivery" {
    const Handler = struct {
        fn handle(ctx: *context_types.Context) !response_types.Response {
            return .{ .body = try std.fmt.allocPrint(ctx.gpa, "{s}:{s}", .{
                ctx.param("id").?, ctx.body,
            }) };
        }
    };
    var collector: @import("metrics.zig").Collector = .{};
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{.{ .method = .POST, .path = "/item/:id", .handler = Handler.handle }},
        .executor = .disabled,
        .max_connections = 1,
        .metrics = &collector,
    });
    defer server.deinit();
    var c: Server.Connection = .{
        .server = &server,
        .transport = .{ .handle = null, .sending = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) },
        .batching = true,
    };
    defer c.request_state.deinit(&c.server.budget);
    defer c.transport.input.deinit(c.allocator());
    defer c.transport.output.deinit(c.allocator());
    defer c.finishObservation(false);
    defer c.finishBatch(false);
    for (0..17) |index| {
        var buffer: [200]u8 = undefined;
        const request = try std.fmt.bufPrint(
            &buffer,
            "POST /item/{d} HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabc",
            .{index},
        );
        try c.transport.input.appendSlice(c.allocator(), request);
    }
    for (0..16) |_| try c.processOne();
    try std.testing.expectEqual(@as(usize, 16), c.batch.len);
    try std.testing.expectEqual(@as(usize, 16), server.admission.active);
    try std.testing.expectEqual(@as(u64, 0), collector.completed_requests.load(.monotonic));
    try std.testing.expect(c.transport.output.items.len <= state.ResponseBatch.max_bytes);
    try std.testing.expect(c.input().len != 0);
    for (c.batch.entries[0..c.batch.len]) |entry| {
        try std.testing.expectEqualStrings(
            "/item/:id",
            entry.observation.path[0..entry.observation.path_len],
        );
    }
    try std.testing.expect(std.mem.indexOf(u8, c.transport.output.items, "0:abcHTTP/1.1") != null);
    try std.testing.expect(std.mem.endsWith(u8, c.transport.output.items, "15:abc"));
    const deadline = c.batch.deadline.?;
    try std.testing.expect(deadline <= c.server.loop.now() + 30_000_000_000);
    c.finishBatch(true);
    c.finishBatch(false);
    try std.testing.expectEqual(@as(usize, 0), server.admission.active);
    try std.testing.expectEqual(@as(u64, 16), collector.completed_requests.load(.monotonic));
    c.transport.output.clearRetainingCapacity();
    try c.processOne();
    c.recordError(error.TimedOut);
    c.finishBatch(false);
    c.finishBatch(false);
    try std.testing.expectEqual(@as(usize, 0), server.admission.active);
    try std.testing.expectEqual(@as(u64, 1), collector.aborted_requests.load(.monotonic));
}

test "batch byte limit defers large responses and malformed requests preserve ordering" {
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();
    var c: Server.Connection = .{
        .server = &server,
        .transport = .{ .handle = null, .sending = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) },
        .batching = true,
    };
    defer c.request_state.deinit(&c.server.budget);
    defer c.transport.input.deinit(c.allocator());
    defer c.transport.output.deinit(c.allocator());
    defer c.finishObservation(false);
    defer c.finishBatch(false);
    try c.transport.input.appendSlice(c.allocator(), "GET / HTTP/1.1\r\nHost: x\r\n\r\n" ++
        "GET / HTTP/1.1\r\nHost: x\r\n\r\nINVALID\r\n\r\n");
    try c.processOne();
    try std.testing.expect(try c.readHead());
    const large_body: [state.ResponseBatch.max_bytes]u8 = @splat('x');
    try std.testing.expect(!try c.queueResponse(.{ .body = &large_body }));
    try std.testing.expectEqual(@as(usize, 1), c.batch.len);
    try std.testing.expect(try c.queueResponse(.{ .body = "second" }));
    try c.processOne();
    try std.testing.expectEqual(@as(usize, 2), c.batch.len);
    try std.testing.expectEqual(.bad_request, c.deferred_dispatch.?.response.status);
    c.finishBatch(true);
    c.deferred_dispatch = null;
    try c.respond(.{ .status = .bad_request, .body = "bad_request" });
    try std.testing.expect(std.mem.endsWith(u8, c.transport.output.items, "bad_request"));
}

test "batch output allocation failure rolls back bytes and cancellation aborts each request once" {
    var collector: @import("metrics.zig").Collector = .{};
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
        .metrics = &collector,
    });
    defer server.deinit();
    var c: Server.Connection = .{
        .server = &server,
        .transport = .{ .handle = null, .sending = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) },
        .batching = true,
    };
    defer c.request_state.deinit(&c.server.budget);
    defer c.transport.input.deinit(c.allocator());
    defer c.transport.output.deinit(c.allocator());
    defer c.finishObservation(false);
    defer c.finishBatch(false);
    try c.transport.input.appendSlice(c.allocator(), "GET / HTTP/1.1\r\nHost: x\r\n\r\n" ++
        "GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try c.processOne();
    try std.testing.expect(try c.readHead());
    const before = c.transport.output.items.len;
    // Permit the header append, then refuse the body growth through the real memory budget.
    try c.transport.output.ensureTotalCapacity(c.allocator(), before + 256);
    const body = try std.testing.allocator.alloc(u8, 32 * 1024);
    defer std.testing.allocator.free(body);
    @memset(body, 'x');
    server.budget.limit = server.budget.used;
    try std.testing.expectError(error.OutOfMemory, c.queueResponse(.{ .body = body }));
    try std.testing.expectEqual(before, c.transport.output.items.len);
    try std.testing.expectEqual(@as(usize, 1), c.batch.len);
    try std.testing.expectEqual(@as(usize, 2), server.admission.active);
    // sendAll reports a single terminal error even if a prefix was written. None of the
    // unresolved requests may emit a successful lifecycle event for that partial prefix.
    try c.completeClient(.{
        .id = null,
        .handle = t.invalid_handle,
        .kind = .send,
        .status = .canceled,
        .bytes = 10,
    });
    try std.testing.expect(c.transport.closing);
    c.finishBatch(false);
    c.finishObservation(false);
    c.finishBatch(false);
    c.finishObservation(false);
    try std.testing.expectEqual(@as(usize, 0), server.admission.active);
    try std.testing.expectEqual(@as(u64, 2), collector.aborted_requests.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), collector.completed_requests.load(.monotonic));
}

test "queued responses release admission before parsing the next pipelined head" {
    for ([_]usize{ 1, 2 }) |limit| {
        var collector: @import("metrics.zig").Collector = .{};
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
            .executor = .disabled,
            .max_connections = 1,
            .max_inflight_requests = limit,
            .metrics = &collector,
        });
        defer server.deinit();
        var c: Server.Connection = .{
            .server = &server,
            .transport = .{ .handle = null, .sending = true },
            .request_state = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) },
            .batching = true,
        };
        defer c.request_state.deinit(&c.server.budget);
        defer c.transport.input.deinit(c.allocator());
        defer c.transport.output.deinit(c.allocator());
        defer c.finishObservation(false);
        defer c.finishBatch(false);
        for (0..limit + 1) |_| {
            try c.transport.input.appendSlice(c.allocator(), "GET / HTTP/1.1\r\nHost: x\r\n\r\n");
        }
        for (0..limit) |_| try c.processOne();
        const pending_head = c.input();
        try c.processOne();
        try std.testing.expectEqualStrings(pending_head, c.input());
        try std.testing.expect(c.request_state.request == null);
        try std.testing.expect(c.deferred_dispatch == null);
        try std.testing.expectEqual(limit, c.batch.len);
        try std.testing.expectEqual(limit, server.admission.active);
        try std.testing.expectEqual(@as(u64, 0), collector.completed_requests.load(.monotonic));

        c.finishBatch(true);
        c.transport.output.clearRetainingCapacity();
        try c.processOne();
        try std.testing.expectEqual(@as(usize, 1), c.batch.len);
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        try std.testing.expectEqual(@as(usize, 0), c.input().len);
        try std.testing.expect(c.deferred_dispatch == null);
        c.finishBatch(true);
        try std.testing.expectEqual(@as(usize, 0), server.admission.active);
        try std.testing.expectEqual(
            @as(u64, @intCast(limit + 1)),
            collector.completed_requests.load(.monotonic),
        );
        try std.testing.expectEqual(@as(u64, 0), collector.aborted_requests.load(.monotonic));
    }
}

test "inactive observations preserve pipeline admission ordering and shutdown retirement" {
    const Handler = struct {
        fn handle(ctx: *context_types.Context) !response_types.Response {
            return .{ .body = ctx.param("id").? };
        }
    };
    for ([_]bool{ false, true }) |immediate| {
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{.{ .method = .GET, .path = "/item/:id", .handler = Handler.handle }},
            .executor = .disabled,
            .max_connections = 1,
            .max_inflight_requests = 2,
            .request_timeout_ms = 0,
            .idle_timeout_ms = 0,
            .metrics = null,
            .on_request_complete = null,
        });
        defer server.deinit();
        const gpa = server.budget.allocator();
        const c = try gpa.create(Server.Connection);
        c.* = .{
            .server = &server,
            .transport = .{ .handle = null, .sending = true },
            .request_state = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
            .batching = true,
        };
        server.connections.append(gpa, c) catch |err| {
            c.request_state.deinit(&server.budget);
            gpa.destroy(c);
            return err;
        };
        defer {
            server.beginDrain(true);
            server.reap();
        }
        try c.transport.input.appendSlice(gpa, "GET /item/first HTTP/1.1\r\nHost: x\r\n\r\n" ++
            "GET /item/second HTTP/1.1\r\nHost: x\r\n\r\n" ++
            "GET /item/third HTTP/1.1\r\nHost: x\r\n\r\n");
        try c.processOne();
        try c.processOne();
        const pending_head = c.input();
        try c.processOne();
        try std.testing.expectEqualStrings(pending_head, c.input());
        try std.testing.expect(c.request_state.request == null);
        try std.testing.expectEqual(@as(usize, 2), c.batch.len);
        try std.testing.expectEqual(@as(usize, 2), server.admission.active);
        try std.testing.expectEqual(null, c.batch.deadline);
        try std.testing.expectEqual(null, c.options().deadline);
        try std.testing.expect(!c.request_state.observation.active);
        for (c.batch.entries[0..c.batch.len]) |*entry| {
            try std.testing.expect(!entry.observation.active);
            try std.testing.expectEqual(null, entry.observation.finish(0, true));
            try std.testing.expect(entry.admitted);
        }
        try std.testing.expect(std.mem.indexOf(u8, c.transport.output.items, "firstHTTP/1.1") != null);
        try std.testing.expect(std.mem.endsWith(u8, c.transport.output.items, "second"));
        std.mem.swap(std.ArrayListUnmanaged(u8), &c.transport.output, &c.transport.tx);
        // Model the outstanding SEND borrow: neither shutdown nor reap may release it.
        {
            c.transport.pending = 1;
            defer c.transport.pending = 0;
            server.beginDrain(immediate);
            server.reap();
            try std.testing.expectEqual(@as(usize, 1), server.connections.items.len);
            try std.testing.expectEqual(@as(usize, 2), server.admission.active);
            try std.testing.expectEqual(immediate, c.transport.closing);
        }
        try c.completeClient(.{
            .id = null,
            .handle = t.invalid_handle,
            .kind = .send,
            .status = if (immediate) .canceled else .ok,
        });
        try std.testing.expect(c.transport.closing);
        try std.testing.expectEqual(@as(usize, if (immediate) 2 else 0), server.admission.active);
        server.reap();
        server.reap();
        try std.testing.expectEqual(@as(usize, 0), server.connections.items.len);
        try std.testing.expectEqual(@as(usize, 0), server.admission.active);
    }
}

test "shutdown retires queued batch before reclaiming connection admission" {
    for ([_]bool{ false, true }) |immediate| {
        var collector: @import("metrics.zig").Collector = .{};
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
            .executor = .disabled,
            .max_connections = 1,
            .metrics = &collector,
        });
        defer server.deinit();
        const gpa = server.budget.allocator();
        const c = try gpa.create(Server.Connection);
        c.* = .{
            .server = &server,
            .transport = .{ .handle = null, .sending = true },
            .request_state = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
            .batching = true,
        };
        server.connections.append(gpa, c) catch |err| {
            c.request_state.deinit(&c.server.budget);
            gpa.destroy(c);
            return err;
        };
        collector.connectionOpened();
        try c.transport.input.appendSlice(gpa, "GET / HTTP/1.1\r\nHost: x\r\n\r\n");
        try c.processOne();
        std.mem.swap(std.ArrayListUnmanaged(u8), &c.transport.output, &c.transport.tx);

        server.beginDrain(immediate);
        try std.testing.expectEqual(immediate, c.transport.closing);
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        if (!immediate) {
            try c.completeClient(.{
                .id = null,
                .handle = t.invalid_handle,
                .kind = .send,
                .status = .ok,
            });
            try std.testing.expect(c.transport.closing);
        }
        server.reap();
        server.reap();
        try std.testing.expectEqual(@as(usize, 0), server.connections.items.len);
        try std.testing.expectEqual(@as(usize, 0), server.admission.active);
        try std.testing.expectEqual(
            @as(u64, if (immediate) 0 else 1),
            collector.completed_requests.load(.monotonic),
        );
        try std.testing.expectEqual(
            @as(u64, if (immediate) 1 else 0),
            collector.aborted_requests.load(.monotonic),
        );
        try std.testing.expectEqual(@as(u64, 0), collector.active_requests.load(.monotonic));
    }
}

test "borrowed request aliases are copied before the pipeline input is reused" {
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();
    var c: Server.Connection = .{
        .server = &server,
        .transport = .{ .handle = null, .sending = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) },
    };
    defer c.request_state.deinit(&server.budget);
    defer c.transport.input.deinit(c.allocator());
    defer c.transport.output.deinit(c.allocator());
    defer c.finishObservation(false);
    defer c.finishBatch(false);
    try c.transport.input.appendSlice(
        c.allocator(),
        "POST /first HTTP/1.1\r\nHost: original\r\nContent-Length: 4\r\n\r\nbody" ++
            "GET /next HTTP/1.1\r\nHost: next\r\n\r\n",
    );
    const original = c.input().ptr;
    try std.testing.expect(try c.readHead());
    try std.testing.expect(try c.readBody());
    try std.testing.expect(c.request_state.borrowed_head);
    try std.testing.expect(c.request_state.request.?.head.ptr == original);
    const headers = [_]response_types.Header{.{
        .name = "x-echo",
        .value = c.request_state.request.?.header("host").?,
    }};
    try std.testing.expect(try c.queueResponse(.{
        .body = c.request_state.request.?.body,
        .headers = &headers,
    }));
    c.compactInput();
    try std.testing.expect(try c.readHead());
    try std.testing.expectEqualStrings("/next", c.request_state.request.?.path);
    try std.testing.expect(try c.queueResponse(.{ .body = c.request_state.request.?.target }));
    @memset(c.transport.input.allocatedSlice(), 'z');
    try std.testing.expect(std.mem.indexOf(
        u8,
        c.transport.output.items,
        "x-echo: original\r\n\r\nbodyHTTP/1.1",
    ) != null);
    try std.testing.expect(std.mem.endsWith(u8, c.transport.output.items, "/next"));
}

test "detached request preserves stream aliases across input growth and shutdown" {
    const Probe = struct {
        bytes: []const u8,
        closed: bool = false,

        fn next(raw: *anyopaque, writer: *response_types.StreamWriter) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try writer.writeAll(self.bytes);
            writer.finish();
        }

        fn close(raw: *anyopaque, end: response_types.Stream.End) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(end == .cancelled);
            std.debug.assert(std.mem.eql(u8, self.bytes, "retained"));
            self.closed = true;
        }
    };
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();
    var c: Server.Connection = .{
        .server = &server,
        .transport = .{ .handle = null, .sending = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) },
    };
    defer c.request_state.deinit(&server.budget);
    defer c.transport.input.deinit(c.allocator());
    defer c.finishObservation(false);
    const first = "POST /stream HTTP/1.1\r\nHost: original\r\nContent-Length: 8\r\n\r\nretained";
    const second = "GET /next HTTP/1.1\r\nHost: next\r\n\r\n";
    try c.transport.input.appendSlice(c.allocator(), first ++ second);
    try std.testing.expect(try c.readHead());
    var probe: Probe = .{ .bytes = c.request_state.request.?.body };
    const response: response_types.Response = .{ .stream = .{
        .state = &probe,
        .next = Probe.next,
        .close = Probe.close,
    } };
    // Failed detachment must preserve the input and the stream close hook.
    server.budget.limit = server.budget.used;
    try std.testing.expectError(error.OutOfMemory, c.dispatch(.{ .response = response }));
    try std.testing.expect(c.request_state.borrowed_head);
    try std.testing.expectEqualStrings(first ++ second, c.input());
    try std.testing.expect(c.request_state.response.stream != null);
    server.budget.limit = 0;
    try c.pinInput();
    try std.testing.expectEqualStrings(second, c.input());
    try c.transport.input.ensureTotalCapacity(c.allocator(), 128 * 1024);
    @memset(c.transport.input.allocatedSlice(), 'z');
    try std.testing.expectEqualStrings("/stream", c.request_state.request.?.path);
    try std.testing.expectEqualStrings("original", c.request_state.request.?.header("host").?);
    var buffer: [32]u8 = undefined;
    var writer: response_types.StreamWriter = .{ .buffer = &buffer };
    try response.stream.?.next(response.stream.?.state, &writer);
    try std.testing.expectEqualStrings("retained", buffer[0..writer.len]);
    c.close();
    c.releaseRequest(.cancelled);
    c.releaseRequest(.cancelled);
    try std.testing.expect(probe.closed);
}

test "direct batch headers preserve queued bytes on validation errors and size fallback" {
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();
    var c: Server.Connection = .{
        .server = &server,
        .transport = .{ .handle = null, .sending = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) },
    };
    defer c.request_state.deinit(&server.budget);
    defer c.transport.input.deinit(c.allocator());
    defer c.transport.output.deinit(c.allocator());
    defer c.finishObservation(false);
    try c.transport.input.appendSlice(c.allocator(), "GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try std.testing.expect(try c.readHead());
    const prefix_len = state.ResponseBatch.max_bytes - 128;
    try c.transport.output.resize(c.allocator(), prefix_len);
    @memset(c.transport.output.items, 'p');
    const field: [512]u8 = @splat('h');
    try std.testing.expect(!try c.queueResponse(.{
        .headers = &.{.{ .name = "x-large", .value = &field }},
    }));
    try std.testing.expectError(error.InvalidHeader, c.queueResponse(.{
        .headers = &.{.{ .name = "content-length", .value = "0" }},
    }));
    const oversized: [state.ResponseBatch.max_bytes]u8 = @splat('h');
    try std.testing.expectError(error.NoSpaceLeft, c.queueResponse(.{
        .headers = &.{.{ .name = "x-large", .value = &oversized }},
    }));
    try std.testing.expectEqual(prefix_len, c.transport.output.items.len);
    for (c.transport.output.items) |byte| try std.testing.expectEqual(@as(u8, 'p'), byte);
    try std.testing.expectEqual(@as(usize, 0), c.batch.len);
    try std.testing.expect(c.request_state.borrowed_head);
    try std.testing.expectEqualStrings("/", c.request_state.request.?.path);
}

test "deferred stream survives batch retirement and closes once on header allocation failure" {
    const Stream = response_types.Stream;
    const Probe = struct {
        nexts: usize = 0,
        closes: usize = 0,
        end: ?Stream.End = null,

        fn next(raw: *anyopaque, _: *response_types.StreamWriter) anyerror!void {
            const probe: *@This() = @ptrCast(@alignCast(raw));
            probe.nexts += 1;
            return error.UnexpectedProducerCall;
        }

        fn close(raw: *anyopaque, end: Stream.End) void {
            const probe: *@This() = @ptrCast(@alignCast(raw));
            probe.closes += 1;
            probe.end = end;
        }
    };
    var probe: Probe = .{};
    var collector: @import("metrics.zig").Collector = .{};
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
        .metrics = &collector,
    });
    defer server.deinit();
    const gpa = server.budget.allocator();
    const c = try gpa.create(Server.Connection);
    c.* = .{
        .server = &server,
        .transport = .{ .handle = null, .sending = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
        .batching = true,
    };
    server.connections.append(gpa, c) catch |err| {
        c.request_state.deinit(&c.server.budget);
        gpa.destroy(c);
        return err;
    };
    collector.connectionOpened();
    try c.transport.input.appendSlice(gpa, "GET / HTTP/1.1\r\nHost: x\r\n\r\n" ++
        "GET /stream HTTP/1.1\r\nHost: x\r\n\r\n");
    try c.processOne();
    try std.testing.expect(try c.readHead());
    try c.dispatch(.{ .response = .{ .stream = .{
        .state = &probe,
        .next = Probe.next,
        .close = Probe.close,
    } } });
    try std.testing.expectEqual(@as(usize, 1), c.batch.len);
    try std.testing.expectEqual(@as(usize, 2), server.admission.active);
    try std.testing.expectEqual(@as(usize, 0), probe.closes);
    try std.testing.expect(c.request_state.response.stream != null);

    // Model the real output/tx ownership transfer: the batch is delivered, but the
    // deferred response must allocate its own headers after that send retires.
    std.mem.swap(std.ArrayListUnmanaged(u8), &c.transport.output, &c.transport.tx);
    server.budget.limit = server.budget.used;
    c.completeClient(.{
        .id = null,
        .handle = t.invalid_handle,
        .kind = .send,
        .status = .ok,
    }) catch |err| c.closeWithError(err);
    try std.testing.expect(c.transport.closing);
    try std.testing.expectEqualStrings("OutOfMemory", c.request_state.observation.error_name.?);
    try std.testing.expectEqual(@as(usize, 0), c.batch.len);
    try std.testing.expectEqual(@as(usize, 1), server.admission.active);
    try std.testing.expectEqual(@as(u64, 1), collector.completed_requests.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), collector.aborted_requests.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), probe.nexts);
    try std.testing.expectEqual(@as(usize, 0), probe.closes);

    server.reap();
    server.reap();
    try std.testing.expectEqual(@as(?Stream.End, .failed), probe.end);
    try std.testing.expectEqual(@as(usize, 1), probe.closes);
    try std.testing.expectEqual(@as(usize, 0), server.connections.items.len);
    try std.testing.expectEqual(@as(usize, 0), server.admission.active);
    try std.testing.expectEqual(@as(u64, 1), collector.completed_requests.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), collector.aborted_requests.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), collector.active_requests.load(.monotonic));
}

// Real handles keep submission and retirement contracts in these tests; terminal results
// for the initial batch/read are injected to choose both completion orders deterministically.
fn testReadAheadConnection(server: *Server) !struct { c: *Server.Connection, client: t.Handle } {
    const listener = server.listener.?;
    const client = try server.loop.openStream(.ipv4);
    _ = try server.loop.accept(listener, .{});
    _ = try server.loop.connect(client, try server.loop.localAddress(listener), .{});
    var peer: ?t.Handle = null;
    const deadline = server.loop.now() + 5_000_000_000;
    for (0..2) |_| {
        var results: [1]t.Completion = undefined;
        if (try server.loop.poll(&results, .{ .until = deadline }) == 0)
            return error.TestTimedOut;
        try results[0].check();
        if (results[0].kind == .accept) peer = results[0].accepted;
    }
    const gpa = server.budget.allocator();
    const c = try gpa.create(Server.Connection);
    c.* = .{
        .server = server,
        .transport = .{ .handle = peer.?, .sending = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
        .batching = true,
    };
    try server.connections.append(gpa, c);
    if (server.config.metrics) |collector| collector.connectionOpened();
    try c.transport.input.appendSlice(gpa, "GET /first HTTP/1.1\r\nHost: x\r\n\r\n");
    try c.processOne();
    std.mem.swap(std.ArrayListUnmanaged(u8), &c.transport.output, &c.transport.tx);
    return .{ .c = c, .client = client };
}

fn testCloseReadAheadClient(server: *Server, client: t.Handle) void {
    server.loop.close(client, .{}) catch unreachable;
    server.listener_pending += 1;
}

test "read ahead defers dispatch and admission until send in either completion order" {
    for ([_]bool{ false, true }) |receive_first| {
        var collector: @import("metrics.zig").Collector = .{};
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
            .executor = .disabled,
            .max_connections = 1,
            .max_inflight_requests = 1,
            .metrics = &collector,
        });
        defer server.deinit();
        const pair = try testReadAheadConnection(&server);
        defer testCloseReadAheadClient(&server, pair.client);
        const c = pair.c;
        try std.testing.expect(c.canReadAhead());
        const send_deadline = c.batch.deadline;
        c.transport.receiving = true;
        c.transport.read_ahead = true;
        const request = "GET /second HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
        @memcpy(c.transport.scratch[0..request.len], request);
        const received: t.Completion = .{
            .id = null,
            .handle = c.transport.handle.?,
            .kind = .recv,
            .status = .ok,
            .bytes = request.len,
        };
        const sent: t.Completion = .{
            .id = null,
            .handle = c.transport.handle.?,
            .kind = .send,
            .status = .ok,
        };
        if (receive_first) {
            try c.completeClient(received);
            try std.testing.expectEqualStrings(request, c.input());
            try std.testing.expect(c.request_state.request == null);
            try std.testing.expectEqual(send_deadline, c.batch.deadline);
            try std.testing.expectEqual(@as(usize, 1), server.admission.active);
            try std.testing.expectEqual(@as(u64, 0), collector.completed_requests.load(.monotonic));
            try std.testing.expect(!c.transport.receiving);
            try std.testing.expect(!c.canReadAhead());
            try c.completeClient(sent);
        } else {
            const before = server.loop.now();
            try c.completeClient(sent);
            try std.testing.expect(c.transport.receiving);
            try std.testing.expect(c.transport.read_ahead_deadline.? >= before + 60_000_000_000);
            try std.testing.expectEqual(@as(usize, 0), server.admission.active);
            try c.completeClient(received);
        }
        try std.testing.expectEqual(@as(u64, 1), collector.completed_requests.load(.monotonic));
        try std.testing.expectEqual(@as(u64, 0), collector.aborted_requests.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        try std.testing.expectEqual(@as(usize, 1), c.batch.len);
        try std.testing.expect(c.batch.close_after);
        try std.testing.expect(c.transport.sending);
        try std.testing.expect(c.transport.read_ahead_deadline == null);
        try std.testing.expect(c.input().len == 0);
        try std.testing.expect(std.mem.startsWith(u8, c.transport.tx.items, "HTTP/1.1 404"));
    }
}

test "read ahead EOF preserves the preceding response and complete buffered requests" {
    for ([_]bool{ false, true }) |with_request| {
        var collector: @import("metrics.zig").Collector = .{};
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
            .executor = .disabled,
            .max_connections = 1,
            .metrics = &collector,
        });
        defer server.deinit();
        const pair = try testReadAheadConnection(&server);
        defer testCloseReadAheadClient(&server, pair.client);
        const c = pair.c;
        c.transport.receiving = true;
        c.transport.read_ahead = true;
        const request = "GET /last HTTP/1.1\r\nHost: x\r\n\r\n";
        @memcpy(c.transport.scratch[0..request.len], request);
        try c.completeClient(.{
            .id = null,
            .handle = c.transport.handle.?,
            .kind = .recv,
            .status = .eof,
            .bytes = if (with_request) request.len else 0,
        });
        try std.testing.expect(c.transport.read_eof);
        try std.testing.expect(!c.transport.closing);
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        try std.testing.expectEqual(@as(u64, 0), collector.completed_requests.load(.monotonic));
        try c.completeClient(.{
            .id = null,
            .handle = c.transport.handle.?,
            .kind = .send,
            .status = .ok,
        });
        try std.testing.expectEqual(@as(u64, 1), collector.completed_requests.load(.monotonic));
        try std.testing.expectEqual(!with_request, c.transport.closing);
        if (with_request) {
            try std.testing.expectEqual(@as(usize, 1), c.batch.len);
            try std.testing.expect(c.transport.sending);
            try std.testing.expect(!c.canReadAhead());
            var results: [1]t.Completion = undefined;
            const deadline = server.loop.now() + 5_000_000_000;
            try std.testing.expectEqual(
                @as(usize, 1),
                try server.loop.poll(&results, .{ .until = deadline }),
            );
            try std.testing.expectEqual(t.Kind.send, results[0].kind);
            c.transport.pending -= 1;
            try c.completed(results[0]);
            try std.testing.expect(c.transport.closing);
            try std.testing.expectEqual(@as(usize, 0), server.admission.active);
            try std.testing.expectEqual(@as(u64, 2), collector.completed_requests.load(.monotonic));
        } else {
            try std.testing.expectEqual(@as(usize, 0), server.admission.active);
        }
    }
}

test "read ahead cancellation and timeout retain admission until terminal retirement" {
    for ([_]t.Status{ .canceled, .timed_out }) |status| {
        var collector: @import("metrics.zig").Collector = .{};
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
            .executor = .disabled,
            .max_connections = 1,
            .metrics = &collector,
        });
        defer server.deinit();
        const pair = try testReadAheadConnection(&server);
        defer testCloseReadAheadClient(&server, pair.client);
        const c = pair.c;
        c.transport.receiving = true;
        c.transport.read_ahead = true;
        try c.completeClient(.{
            .id = null,
            .handle = c.transport.handle.?,
            .kind = .recv,
            .status = status,
        });
        try std.testing.expect(c.transport.closing);
        try std.testing.expect(!c.transport.receiving);
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        try std.testing.expectEqual(@as(u64, 0), collector.aborted_requests.load(.monotonic));
        try c.completed(.{
            .id = null,
            .handle = t.invalid_handle,
            .kind = .send,
            .status = .canceled,
        });
        c.finishBatch(false);
        c.finishBatch(false);
        try std.testing.expectEqual(@as(usize, 0), server.admission.active);
        try std.testing.expectEqual(@as(u64, 1), collector.aborted_requests.load(.monotonic));
        try std.testing.expectEqual(@as(u64, 0), collector.completed_requests.load(.monotonic));
    }
}

test "read ahead idle timeout starts after send and expires without a new read submission" {
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
        .idle_timeout_ms = 1,
    });
    defer server.deinit();
    const pair = try testReadAheadConnection(&server);
    defer testCloseReadAheadClient(&server, pair.client);
    const c = pair.c;
    try c.readAhead();
    try std.testing.expect(c.transport.read_ahead_deadline == null);
    try c.completeClient(.{
        .id = null,
        .handle = c.transport.handle.?,
        .kind = .send,
        .status = .ok,
    });
    const deadline = c.transport.read_ahead_deadline.?;
    try std.testing.expectEqual(@as(?u64, deadline), c.readAheadDeadline(deadline - 1));
    try std.testing.expect(!c.transport.closing);
    try std.testing.expectEqual(@as(?u64, null), c.readAheadDeadline(deadline));
    try std.testing.expect(!c.transport.closing);
    try std.testing.expect(c.transport.read_ahead_timed_out);
    try std.testing.expect(c.transport.read_ahead_deadline == null);
    try std.testing.expectEqual(@as(?u64, null), c.readAheadDeadline(deadline + 1));
    var results: [1]t.Completion = undefined;
    try std.testing.expectEqual(
        @as(usize, 1),
        try server.loop.poll(&results, .{ .until = server.loop.now() + 5_000_000_000 }),
    );
    try std.testing.expectEqual(t.Kind.recv, results[0].kind);
    c.transport.pending -= 1;
    try c.completed(results[0]);
    try std.testing.expect(c.transport.closing);
    try std.testing.expectEqualStrings("TimedOut", c.request_state.observation.error_name.?);
}

test "read ahead excludes pinned requests buffered input deferred dispatch and closing modes" {
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();
    const pair = try testReadAheadConnection(&server);
    defer testCloseReadAheadClient(&server, pair.client);
    const c = pair.c;
    try std.testing.expect(c.canReadAhead());
    c.batch.close_after = true;
    try std.testing.expect(!c.canReadAhead());
    c.batch.close_after = false;
    server.draining = true;
    try std.testing.expect(!c.canReadAhead());
    server.draining = false;
    c.worker.active = true;
    try std.testing.expect(!c.canReadAhead());
    c.worker.active = false;
    c.deferred_dispatch = .{ .response = .{} };
    try std.testing.expect(!c.canReadAhead());
    c.deferred_dispatch = null;
    for ([_]state.Mode{ .response, .stream, .file, .websocket, .sse, .proxy }) |mode| {
        c.mode = mode;
        try std.testing.expect(!c.canReadAhead());
    }
    c.mode = .reading;
    try c.transport.input.appendSlice(c.allocator(), "GET /pinned HTTP/1.1\r\nHost: x\r\n\r\n");
    try std.testing.expect(!c.canReadAhead());
    try std.testing.expect(try c.readHead());
    try c.pinInput();
    try std.testing.expect(c.input().len == 0);
    try std.testing.expect(!c.canReadAhead());
}

test "partial read ahead keeps batch admission until delivery then resumes bounded input" {
    for ([_]usize{ 1, 2 }) |limit| {
        var collector: @import("metrics.zig").Collector = .{};
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
            .executor = .disabled,
            .max_connections = 1,
            .max_inflight_requests = limit,
            .metrics = &collector,
        });
        defer server.deinit();
        const pair = try testReadAheadConnection(&server);
        defer testCloseReadAheadClient(&server, pair.client);
        const c = pair.c;
        if (limit == 2) {
            try c.transport.input.appendSlice(c.allocator(), "GET /batch HTTP/1.1\r\nHost: x\r\n\r\n");
            try c.processOne();
            try c.transport.tx.appendSlice(c.allocator(), c.transport.output.items);
            c.transport.output.clearRetainingCapacity();
        }
        try std.testing.expectEqual(limit, c.batch.len);
        const prefix = "GET /partial HTTP/1.1\r\nHost:";
        @memcpy(c.transport.scratch[0..prefix.len], prefix);
        c.transport.receiving = true;
        c.transport.read_ahead = true;
        try c.completeClient(.{
            .id = null,
            .handle = c.transport.handle.?,
            .kind = .recv,
            .status = .ok,
            .bytes = prefix.len,
        });
        try std.testing.expectEqualStrings(prefix, c.input());
        try std.testing.expect(c.request_state.request == null);
        try std.testing.expectEqual(limit, server.admission.active);
        try std.testing.expectEqual(limit, c.batch.len);
        try std.testing.expectEqual(@as(u64, 0), collector.completed_requests.load(.monotonic));
        try std.testing.expect(!c.transport.receiving);
        try c.completeClient(.{
            .id = null,
            .handle = c.transport.handle.?,
            .kind = .send,
            .status = .ok,
        });
        try std.testing.expect(c.transport.receiving);
        try std.testing.expect(!c.transport.read_ahead);
        try std.testing.expectEqual(@as(usize, 0), server.admission.active);
        try std.testing.expectEqual(@as(u64, @intCast(limit)), collector.completed_requests.load(.monotonic));
        try std.testing.expectEqualStrings(prefix, c.input());
        // Complete the real continuation read, so close must retire both live operations.
        const suffix = " x\r\nConnection: close\r\n\r\n";
        _ = try server.loop.sendAll(pair.client, suffix, .{});
        server.listener_pending += 1;
        const deadline = server.loop.now() + 5_000_000_000;
        while (c.batch.len == 0) {
            var results: [1]t.Completion = undefined;
            if (try server.loop.poll(&results, .{ .until = deadline }) == 0)
                return error.TestTimedOut;
            if (results[0].tag == 0) {
                server.listener_pending -= 1;
                try results[0].check();
            } else {
                c.transport.pending -= 1;
                try c.completed(results[0]);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        try std.testing.expect(c.batch.close_after);
        try std.testing.expectEqual(@as(u64, 0), collector.aborted_requests.load(.monotonic));
    }
}

test "read ahead allocation failure closes without releasing batch or its borrowed send" {
    var collector: @import("metrics.zig").Collector = .{};
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
        .metrics = &collector,
    });
    defer server.deinit();
    const pair = try testReadAheadConnection(&server);
    defer testCloseReadAheadClient(&server, pair.client);
    const c = pair.c;
    // Force real input growth while SEND still owns its separate tx allocation.
    c.transport.input.deinit(c.allocator());
    c.transport.input = .empty;
    server.budget.limit = server.budget.used;
    c.transport.receiving = true;
    c.transport.read_ahead = true;
    @memset(&c.transport.scratch, 'x');
    const tx = c.transport.tx.items;
    c.completeClient(.{
        .id = null,
        .handle = c.transport.handle.?,
        .kind = .recv,
        .status = .ok,
        .bytes = c.transport.scratch.len,
    }) catch |err| c.closeWithError(err);
    try std.testing.expect(c.transport.closing);
    try std.testing.expect(!c.transport.receiving);
    try std.testing.expectEqualStrings("OutOfMemory", c.request_state.observation.error_name.?);
    try std.testing.expectEqual(tx.ptr, c.transport.tx.items.ptr);
    try std.testing.expectEqual(tx.len, c.transport.tx.items.len);
    try std.testing.expectEqual(@as(usize, 1), server.admission.active);
    try std.testing.expectEqual(@as(u64, 0), collector.aborted_requests.load(.monotonic));
    // Reap cannot release admission/storage until the close result retires the handle.
    server.reap();
    try std.testing.expectEqual(@as(usize, 1), server.connections.items.len);
    try std.testing.expectEqual(@as(usize, 1), server.admission.active);
}

test "queued read ahead success wins expiry after the preceding send completes" {
    const Clock = struct {
        fn read(raw: ?*anyopaque) error{ ClockUnavailable, ClockOverflow, ClockRegression }!u64 {
            const value: *u64 = @ptrCast(@alignCast(raw.?));
            return value.*;
        }
    };
    for ([_]bool{ false, true }) |adapter_queued| {
        var collector: @import("metrics.zig").Collector = .{};
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
            .executor = .disabled,
            .max_connections = 1,
            .max_inflight_requests = 1,
            .metrics = &collector,
        });
        defer server.deinit();
        const pair = try testReadAheadConnection(&server);
        defer testCloseReadAheadClient(&server, pair.client);
        const c = pair.c;
        var clock_value = server.loop.now();
        server.loop.runtime.clock = .{ .context = &clock_value, .read = Clock.read };
        const request = "GET /queued HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
        const sent = try server.loop.sendAll(pair.client, request, .{});
        const wait_until = io.wallTimeMs() + 5000;
        // Drain the client write before submitting RECV. BSD writes can finish inline,
        // and its native loop does not poll kqueue while a completion awaits delivery.
        while (true) {
            if (io.wallTimeMs() >= wait_until) return error.TestTimedOut;
            var results: [1]t.Completion = undefined;
            if (try server.loop.poll(&results, .{ .until = server.loop.now() + 20_000_000 }) == 0)
                continue;
            try std.testing.expectEqual(sent, results[0].id.?);
            try std.testing.expectEqual(t.Kind.send, results[0].kind);
            try results[0].check();
            try std.testing.expectEqual(request.len, results[0].bytes);
            break;
        }

        try c.readAhead();
        const id = c.transport.read_ahead_id.?;
        const native_id = server.loop.operations[id.index].native_id.?;
        const native_slot = &server.loop.runtime.loop.operations.slots[native_id.slot];
        // Observe this receive's terminal state, rather than a platform-dependent
        // completion count. Neither queue may deliver it to the server before expiry.
        while (native_slot.state != .completed) {
            if (io.wallTimeMs() >= wait_until) return error.TestTimedOut;
            try server.loop.runtime.runOnce(20_000_000);
        }
        try std.testing.expectEqual(native_id.generation, native_slot.generation);
        try std.testing.expect(native_slot.result == .read);
        try std.testing.expect(native_slot.result.read == .bytes);
        const received_len = native_slot.result.read.bytes;
        try std.testing.expect(received_len > 0);
        try std.testing.expect(received_len <= request.len);
        try std.testing.expectEqualStrings(request[0..received_len], c.transport.scratch[0..received_len]);
        if (adapter_queued) {
            try std.testing.expectEqual(@as(usize, 0), try server.loop.poll(&.{}, .none));
            try std.testing.expectEqual(.done, server.loop.operations[id.index].state);
            try std.testing.expectEqual(t.Status.ok, server.loop.operations[id.index].result.status);
            try std.testing.expectEqual(received_len, server.loop.operations[id.index].result.bytes);
        }
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        // SEND's callback and expiry run before this already-successful RECV is delivered.
        try c.completeClient(.{
            .id = null,
            .handle = c.transport.handle.?,
            .kind = .send,
            .status = .ok,
        });
        const deadline = c.transport.read_ahead_deadline.?;
        try std.testing.expect(server.loop.now() < deadline);
        clock_value = deadline + 1;
        try std.testing.expectEqual(@as(?u64, null), c.readAheadDeadline(server.loop.now()));
        try std.testing.expect(!c.transport.closing);
        try std.testing.expect(!c.transport.read_ahead_timed_out);
        const delivery_until = io.wallTimeMs() + 5000;
        var queued_delivered = false;
        while (c.batch.len == 0) {
            if (io.wallTimeMs() >= delivery_until) return error.TestTimedOut;
            var results: [1]t.Completion = undefined;
            if (try server.loop.poll(&results, .{ .until = server.loop.now() + 20_000_000 }) == 0)
                continue;
            try std.testing.expectEqual(@intFromPtr(c), results[0].tag);
            try std.testing.expectEqual(t.Kind.recv, results[0].kind);
            try std.testing.expectEqual(t.Status.ok, results[0].status);
            if (!queued_delivered) {
                try std.testing.expectEqual(id, results[0].id.?);
                try std.testing.expectEqual(received_len, results[0].bytes);
                queued_delivered = true;
            }
            c.transport.pending -= 1;
            try c.completed(results[0]);
        }
        try std.testing.expect(queued_delivered);
        try std.testing.expect(!c.transport.closing);
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        try std.testing.expectEqual(@as(u64, 1), collector.completed_requests.load(.monotonic));
        try std.testing.expectEqual(@as(u64, 0), collector.aborted_requests.load(.monotonic));
        try std.testing.expect(c.request_state.observation.error_name == null);
        try std.testing.expect(c.batch.close_after);
    }
}

test "send timeout cancels a live speculative read before batch storage is reclaimed" {
    var collector: @import("metrics.zig").Collector = .{};
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
        .metrics = &collector,
    });
    var initialized = true;
    defer if (initialized) server.deinit();
    const pair = try testReadAheadConnection(&server);
    const c = pair.c;
    try c.readAhead();
    try std.testing.expect(c.transport.receiving and c.transport.read_ahead);
    try std.testing.expectEqual(@as(usize, 1), c.transport.pending);
    try c.completeClient(.{
        .id = null,
        .handle = c.transport.handle.?,
        .kind = .send,
        .status = .timed_out,
        .bytes = 10,
    });
    try std.testing.expect(c.transport.closing);
    try std.testing.expectEqual(@as(usize, 2), c.transport.pending);
    server.reap();
    try std.testing.expectEqual(@as(usize, 1), server.connections.items.len);
    try std.testing.expectEqual(@as(usize, 1), server.admission.active);
    try std.testing.expectEqual(@as(u64, 0), collector.aborted_requests.load(.monotonic));
    testCloseReadAheadClient(&server, pair.client);
    server.deinit();
    initialized = false;
    try std.testing.expectEqual(@as(usize, 0), server.budget.used);
    try std.testing.expectEqual(@as(usize, 0), server.admission.active);
    try std.testing.expectEqual(@as(u64, 1), collector.aborted_requests.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), collector.completed_requests.load(.monotonic));
}
