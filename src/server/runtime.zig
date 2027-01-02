//! Completion-driven connections; buffers survive all operation and close results.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("iobolt");
const diagnostics = @import("../diagnostics.zig");

const t = io;
const invalid_handle: io.Handle = .{ .index = ~@as(u32, 0), .generation = 0 };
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
const file_response = @import("file_response.zig");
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
        io.time.sleepMs(delay_ms);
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

fn loopOptions(config: config_types.Config) !io.Loop.Options {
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
        .uring_spin_after_write = config.uring_spin_after_write,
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
    deadlines: io.core.DeadlineQueue = undefined,
    retired: ?*Connection = null,
    forced: bool = false,
    next_trim_ns: u64 = 0,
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

        // These phases are mutually exclusive. A timer never outlives its connection.
        const Timer = struct {
            const Kind = enum { handler, read_ahead, sse, ws_close };
            id: io.core.TimerId,
            kind: Kind,
        };

        server: *Self,
        index: ?usize = null,
        next_retired: ?*Connection = null,
        timer: ?Timer = null,
        peer: t.Peer = .unknown,
        transport: Transport,
        request_state: RequestState,
        worker: Worker = .{},
        canceled: std.atomic.Value(bool) = .init(false),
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
            // The HTTP deadline includes the 101 send and ends before session frames.
            const observation = &c.request_state.observation;
            const timeout = cfg.request_timeout_ms;
            const deadline = if (c.mode != .sse and observation.active and timeout != 0)
                (observation.started_ms +| timeout) *| std.time.ns_per_ms
            else
                null;
            return .{ .tag = @intFromPtr(c), .deadline = deadline };
        }

        fn receiveOptions(c: *Connection) t.SubmitOptions {
            var opts = c.options();
            const idle = c.server.config.idle_timeout_ms;
            if (idle != 0 and c.mode == .reading and c.request_state.request == null and
                c.input().len == 0)
            {
                opts.deadline = c.server.loop.now() +| @as(u64, idle) * std.time.ns_per_ms;
            }
            return opts;
        }

        fn context(c: *Connection) context_types.Context {
            return .{
                .gpa = c.request_state.arena.allocator(),
                .metrics = c.server.config.metrics,
                .application_state = c.server.config.application_state,
                .state_type = c.server.config.state_type,
                .deadline_ns = c.options().deadline,
                .cancellation = &c.canceled,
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
            _ = try c.server.loop.recv(
                c.transport.handle.?,
                &c.transport.scratch,
                c.receiveOptions(),
            );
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

        fn expireReadAhead(c: *Connection) void {
            // Cancellation retires the borrow. A success already queued still wins.
            c.transport.read_ahead_timed_out = c.server.loop.cancel(
                c.transport.read_ahead_id.?,
            ) catch |err| {
                c.closeWithError(err);
                return;
            } == .requested;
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
            _ = try c.server.loop.sendAll(
                c.transport.handle.?,
                c.transport.tx.items,
                submit_options,
            );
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
            c.canceled.store(true, .release);
            c.stream_end_on_close = stream_end;
            c.cancelTimer();
            if (c.worker.id) |id| {
                _ = c.server.loop.cancel(id) catch |err| switch (err) {
                    // poll() retires the entire batch before callbacks run. The worker's
                    // result may follow this failure in that batch; it still pins storage.
                    error.StaleOperation => .already_completed,
                    else => @panic(
                        "worker cancellation violated loop ownership or operation lifetime",
                    ),
                };
            }
            c.closeHandle(&c.transport.handle);
            c.closeHandle(&c.file.handle);
            c.closeHandle(&c.upstream.handle);
            c.retireIfIdle();
        }

        // Enter the list either on close with no outstanding borrows or on the
        // last completion after close. Reap only after the current batch returns.
        fn retireIfIdle(c: *Connection) void {
            if (c.transport.pending != 0 or c.index == null) return;
            c.next_retired = c.server.retired;
            c.server.retired = c;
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
                if (c.batch.len == previous or c.batch.close_after or c.input().len == 0 or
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

            if (c.server.config.blocking_handlers) return c.submitHandler(null);
            const result = try c.callHandler();
            if (result == .response and c.batching and try c.queueResponse(result.response)) return;
            try c.dispatch(result);
        }

        fn schedule(c: *Connection, kind: Timer.Kind, deadline_ns: u64) !void {
            std.debug.assert(c.timer == null and !c.transport.closing);
            c.timer = .{
                .kind = kind,
                .id = try c.server.deadlines.schedule(deadline_ns, @intFromPtr(c)),
            };
        }

        fn cancelTimer(c: *Connection) void {
            const timer = c.timer orelse return;
            const removed = c.server.deadlines.cancel(timer.id);
            std.debug.assert(removed);
            c.timer = null;
        }

        fn submitHandler(c: *Connection, body_error: ?anyerror) !void {
            // Publish an earlier callback failure before handing the request to a worker.
            c.worker.failure = body_error;
            const opts = c.options();
            if (opts.deadline) |deadline| {
                try c.schedule(.handler, deadline);
            }
            c.worker.id = c.server.loop.work(
                .{ .context = c, .run = runHandler },
                opts,
            ) catch |err| {
                c.cancelTimer();
                if (err == error.Capacity) {
                    return c.respond(.{
                        .status = .service_unavailable,
                        .body = "service unavailable",
                    });
                }
                return err;
            };
            // The pending work pins request storage until completion, even on cancellation.
            c.worker.active = true;
            c.transport.pending += 1;
        }

        fn handleBodyError(
            c: *Connection,
            ctx: *context_types.Context,
            err: anyerror,
        ) !bool {
            // Any unread upload bytes must never be parsed as another request.
            c.request_state.keep_alive = false;
            if (c.server.config.blocking_handlers) {
                try c.submitHandler(err);
            } else {
                try c.respond(c.mapHandlerError(ctx, err));
            }
            return false;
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
            switch (c.request_state.head_parser.parse(c.input(), limit)) {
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
                            const rejection = callback(&ctx) catch |err|
                                return c.handleBodyError(&ctx, err);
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
                                callback(&ctx) catch |err| return c.handleBodyError(&ctx, err)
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
                    ) catch |err| return c.handleBodyError(&ctx, err);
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
                    ) catch |err| return c.handleBodyError(&ctx, err);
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
            if (c.server.config.blocking_handlers) {
                c.worker.stream_cleanup.arena = &c.request_state.arena;
                ctx.stream_cleanup = &c.worker.stream_cleanup;
                if (c.worker.failure) |err| {
                    return .{ .response = c.server.config.error_handler(&ctx, err) };
                }
            }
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
                const bytes = http.serialize(
                    head,
                    keep_alive,
                    true,
                    tail,
                ) catch |err| switch (err) {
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
            if (response.sse_handler != null) {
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
                response.headers,
            ) catch |err| {
                c.recordError(err);
                try c.fail(switch (err) {
                    error.InvalidHandshake => .bad_request,
                    error.InvalidHeader => .internal_server_error,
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
            // HEAD uses the same stream metadata without entering the producer loop.
            c.mode = if (c.headOnly()) .response else .sse;
            if (!c.headOnly()) c.request_state.keep_alive = false;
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
            _ = try c.server.loop.openFile(response.file_path, .{}, c.options());
            c.transport.pending += 1;
            return;
        }

        fn afterSend(c: *Connection) !void {
            if (c.batch.len != 0) {
                const close_after = c.batch.close_after;
                c.finishBatch(true);
                c.batch.close_after = false;
                if (c.transport.read_ahead and c.transport.receiving and
                    c.server.config.idle_timeout_ms != 0)
                {
                    // Only SEND delivery starts the next idle interval.
                    try c.schedule(.read_ahead, c.receiveOptions().deadline.?);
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
                } else if (!c.transport.read_ahead) {
                    // A pending read-ahead owns the next input and will resume parsing.
                    // A skipped or already completed read still needs this drive.
                    try c.process();
                }
                return;
            }
            // Only a successful handshake send completes the HTTP request. The
            // upgraded session keeps its own admission until the connection retires.
            if (c.mode == .websocket and c.request_state.observation.active) {
                c.finishObservation(true);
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
                    if (c.headOnly() or c.file.remaining == 0) {
                        c.closeHandle(&c.file.handle);
                        try c.finish();
                        return;
                    }

                    const length: usize = @intCast(@min(
                        c.transport.response_buffer.len,
                        c.file.remaining,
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
                    if (c.websocket.closing and c.timer == null) {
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
            const deadline = c.server.loop.now() +| 5 * std.time.ns_per_s;
            c.schedule(.ws_close, deadline) catch |err| c.closeWithError(err);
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
            if (!c.transport.closing and !c.transport.receiving) {
                try c.receive();
            }
            if (c.websocket.closing and c.timer == null and !c.transport.sending) {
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
            c.cancelTimer();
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
            // A finished producer queued the final chunk on its last invocation.
            if (c.sse.finished) return c.finish();

            const keep = c.request_state.response.sse_handler.?(.{
                .ptr = c,
                .vtable = &.{ .send = sseSend, .set_tick = sseTick, .close = sseClose },
            });
            if (c.transport.closing) {
                return;
            }
            // With neither queued bytes nor a tick there is no next producer call.
            const silent = c.transport.output.items.len == 0;
            if (!keep or c.sse.finished or (silent and c.sse.tick == 0)) {
                c.sse.finished = true;
                try wire.finishChunks(c.allocator(), &c.transport.output);
            } else if (silent) {
                const delay = @as(u64, c.sse.tick) * std.time.ns_per_ms;
                try c.schedule(.sse, c.server.loop.now() +| delay);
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
            c.upstream.request = proxy.buildRequest(
                c.request_state.arena.allocator(),
                c.request_state.request.?,
            ) catch |err| switch (err) {
                error.InvalidRequest, error.IncompleteRequest => {
                    c.recordError(err);
                    try c.fail(.bad_request);
                    return;
                },
                else => return err,
            };
            _ = c.server.loop.dial(
                proxy_options.address,
                .{ .tag = @intFromPtr(c), .deadline = c.upstream.deadline },
            ) catch |err| {
                c.recordError(err);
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
            const was_closing = c.transport.closing;
            defer if (was_closing) c.retireIfIdle();
            if (result.kind() == .work) {
                return c.completeWorker(result);
            }
            if (result.kind() == .close) {
                result.check() catch |err| c.recordError(err);
                return;
            }
            if (c.transport.closing) {
                if (result.ownedHandle()) |h| {
                    c.server.loop.close(h, .{ .tag = @intFromPtr(c) }) catch |err|
                        if (err != error.NativeFailure) @panic("invalid acquired handle");
                    c.transport.pending += 1;
                }
                return;
            }

            if (result.kind() == .dial) return c.completeProxy(result);
            const is_upstream = if (c.upstream.handle) |h|
                if (result.source) |source|
                    h.index == source.index and h.generation == source.generation
                else
                    false
            else
                false;
            if (is_upstream) {
                return c.completeProxy(result);
            }
            return c.completeClient(result);
        }

        fn completeClient(c: *Connection, result: t.Completion) !void {
            const read_timed_out = result.kind() == .recv and c.transport.read_ahead_timed_out and
                result.status == .canceled;
            if (result.kind() == .recv) {
                c.transport.receiving = false;
                if (c.transport.read_ahead) c.cancelTimer();
                c.transport.read_ahead = false;
                c.transport.read_ahead_id = null;
                c.transport.read_ahead_timed_out = false;
            }
            if (read_timed_out) {
                c.closeWithError(error.TimedOut);
                return;
            }
            const is_read = result.kind() == .read or result.kind() == .recv;
            const eof = is_read and result.status == .eof;
            if (result.status != .ok and !eof) {
                result.check() catch |err| c.recordError(err);
                if (result.kind() == .open and result.status != .timed_out and
                    result.status != .canceled)
                {
                    try c.fail(.not_found);
                    return;
                }
                c.close();
                return;
            }
            switch (result.kind()) {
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
                    c.file.handle = result.acquired() catch return error.MissingFile;
                    _ = try c.server.loop.stat(c.file.handle.?, c.options());
                    c.transport.pending += 1;
                },
                .stat => {
                    const info = result.fileInfo() catch |err| return err;
                    if (info.kind != .file) {
                        c.closeHandle(&c.file.handle);
                        try c.fail(.not_found);
                        return;
                    }
                    const request = &c.request_state;
                    const selection = try file_response.prepare(
                        request.arena.allocator(),
                        &request.request.?,
                        &request.response,
                        info,
                    );
                    c.file.offset = selection.offset;
                    c.file.remaining = selection.length;
                    request.observation.status = @intCast(@backingInt(request.response.status));
                    try c.headers(request.response, selection.length, false);
                    try c.flush();
                },
                .read => {
                    if (result.bytes == 0 or result.bytes > c.file.remaining) {
                        c.close();
                        return;
                    }
                    c.file.offset += result.bytes;
                    c.file.remaining -= result.bytes;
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
            if (c.worker.kind == .http) c.cancelTimer();
            c.worker.active = false;
            c.worker.id = null;
            // A discarded stream and the replacement error response have independent
            // lifetimes. Retire the former even when shutdown overtook worker completion.
            c.worker.stream_cleanup.drain();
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
            switch (result.kind()) {
                .dial => {
                    c.upstream.handle = try result.acquired();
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
                    const done = c.upstream.parser.complete(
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
                            c.request_state.request.?.version,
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
        self.deadlines = try io.core.DeadlineQueue.init(
            self.budget.allocator(),
            config.max_connections,
        );
        errdefer self.deadlines.deinit();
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

    fn track(self: *Self, c: *Connection) !void {
        try self.connections.append(self.budget.allocator(), c);
        c.index = self.connections.items.len - 1;
    }

    fn beginDrain(self: *Self, immediate: bool) void {
        // Control commands are sticky. Only an escalation needs another pass.
        if (self.draining and (!immediate or self.forced)) return;
        self.forced = immediate;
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

    // Control changes have no native wakeup. Check them at least every 20 ms.
    fn needsPeriodicPoll(self: *const Self, memory_pressure: bool) bool {
        return self.config.control != null or self.draining or self.retry_accept != 0 or
            memory_pressure;
    }

    fn trimIdleArenas(self: *Self, now: u64) void {
        if (now < self.next_trim_ns) return;
        self.next_trim_ns = now +| 20 * std.time.ns_per_ms;
        for (self.connections.items) |c| {
            // Pending receives use scratch. Parsed requests and workers pin the arena.
            if (!c.transport.closing and c.mode == .reading and
                c.request_state.request == null and !c.worker.active)
            {
                _ = c.request_state.arena.reset(.free_all);
            }
        }
    }

    fn expireTimers(self: *Self, now: u64) !void {
        var expired: [128]io.core.Expiration = undefined;
        for (try self.deadlines.advance(now, &expired)) |event| {
            const c: *Connection = @ptrFromInt(event.user_data);
            const timer = c.timer.?;
            std.debug.assert(std.meta.eql(timer.id, event.id));
            c.timer = null;
            switch (timer.kind) {
                // The socket closes now. A pending worker still pins its request.
                .handler => {
                    c.recordError(error.TimedOut);
                    c.close();
                },
                .read_ahead => c.expireReadAhead(),
                .sse => c.pumpSse() catch |err| c.closeWithError(err),
                .ws_close => c.close(),
            }
        }
    }

    fn timerWait(self: *Self, wait: t.Wait) !t.Wait {
        if (self.retired != null) return .none;
        const next = self.deadlines.nextDeadline() orelse return wait;
        const now = self.loop.now();
        if (next <= now) {
            try self.expireTimers(now);
            return .none;
        }
        return switch (wait) {
            .none => .none,
            .forever => .{ .until = next },
            .until => |limit| .{ .until = @min(next, limit) },
        };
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
                const now = self.loop.now();
                if (memory_pressure) self.trimIdleArenas(now);
                wait = .{ .until = now +| 20 * std.time.ns_per_ms };
            }
            var results: [128]t.Completion = undefined;
            const batch = self.loop.poll(
                &results,
                try self.timerWait(wait),
            ) catch |err| {
                const detail = self.loop.failure();
                failure = err;
                self.beginDrain(true);
                poll_recovery.onFailure(.running, err, detail, self.config.on_diagnostic);
                continue;
            };
            poll_recovery = .{};
            for (batch) |result| {
                if (result.tag == 0) {
                    self.listener_pending -= 1;
                    if (result.kind() == .accept) {
                        self.accepting = false;
                        if (result.result.accept) |accepted| {
                            const h = accepted.stream;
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
                                .peer = accepted.peer,
                                .transport = .{ .handle = h },
                                .request_state = .{
                                    .arena = std.heap.ArenaAllocator.init(self.budget.allocator()),
                                },
                            };
                            self.track(c) catch {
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
        while (self.retired) |c| {
            self.retired = c.next_retired;
            const index = c.index.?;
            std.debug.assert(c.transport.closing and c.transport.pending == 0 and c.timer == null);
            std.debug.assert(self.connections.items[index] == c);
            c.releaseRequest(c.stream_end_on_close);
            c.finishBatch(false);
            c.finishObservation(false);
            if (c.websocket.admitted) self.admission.releaseWebSocket();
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
            _ = self.connections.swapRemove(index);
            if (index < self.connections.items.len) self.connections.items[index].index = index;
            self.budget.allocator().destroy(c);
        }
    }

    fn deinit(self: *Self) void {
        // Exceptional exits use the same retirement rule as graceful and forced shutdown.
        self.beginDrain(true);
        var poll_recovery: PollRecovery = .{};
        while (self.connections.items.len != 0 or self.listener_pending != 0) {
            var results: [128]t.Completion = undefined;
            // A retired connection may be the only remaining work. Keep its
            // storage until a successful poll, even if the driver needs recovery.
            const wait: t.Wait = if (self.retired != null) .none else .forever;
            const batch = self.loop.poll(&results, wait) catch |err| {
                poll_recovery.onFailure(
                    .cleanup,
                    err,
                    self.loop.failure(),
                    self.config.on_diagnostic,
                );
                continue;
            };
            poll_recovery = .{};
            for (batch) |result| {
                if (result.tag == 0) {
                    self.listener_pending -= 1;
                    if (result.result == .accept) {
                        if (result.result.accept) |accepted| {
                            self.loop.close(accepted.stream, .{}) catch |err| {
                                if (err != error.NativeFailure) @panic("invalid accepted handle");
                            };
                            self.listener_pending += 1;
                        }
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
        self.deadlines.deinit();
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
    const deadline = server.deadlines.nextDeadline().?;
    try std.testing.expect(deadline > server.loop.now());
    try std.testing.expect(connection.websocket.closing);
    try std.testing.expectEqual(@as(usize, 0), connection.input().len);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x88, 2, 0x03, 0xea },
        connection.transport.output.items,
    );

    try connection.processWs();
    try std.testing.expectEqual(@as(usize, 0), Probe.closes);
    try std.testing.expectEqual(deadline, server.deadlines.nextDeadline().?);
    try std.testing.expect(!connection.transport.closing);

    try connection.transport.input.appendSlice(
        connection.allocator(),
        &.{ 0x88, 0x82, 0, 0, 0, 0, 0x03, 0xe8 },
    );
    try connection.processWs();
    try std.testing.expectEqual(@as(usize, 1), Probe.closes);
    try std.testing.expectEqual(null, server.deadlines.nextDeadline());
    try std.testing.expectEqual(@as(usize, 0), connection.input().len);
}

test "SSE HEAD preserves GET stream headers without starting the producer" {
    const Producer = struct {
        var calls: usize = 0;

        fn produce(_: response_types.SseWriter) bool {
            calls += 1;
            return false;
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
    for ([_][]const u8{ "HTTP/1.0", "HTTP/1.1" }) |version| {
        for ([_]std.http.Method{ .GET, .HEAD }) |method| {
            const request = try std.fmt.allocPrint(
                std.testing.allocator,
                "{s} /events {s}\r\nHost: x\r\n\r\n",
                .{ @tagName(method), version },
            );
            defer std.testing.allocator.free(request);
            var c: Server.Connection = .{
                .server = &server,
                .transport = .{ .handle = null, .sending = true },
                .request_state = .{
                    .arena = std.heap.ArenaAllocator.init(server.budget.allocator()),
                    .request = http.parse(request).request,
                },
            };
            defer c.request_state.deinit(&server.budget);
            defer c.transport.output.deinit(c.allocator());
            Producer.calls = 0;

            try c.respond(response_types.Response.sse(Producer.produce));

            const output = c.transport.output.items;
            try std.testing.expectEqual(@as(usize, 0), Producer.calls);
            if (std.mem.eql(u8, version, "HTTP/1.0")) {
                try std.testing.expectEqual(
                    .http_version_not_supported,
                    c.request_state.response.status,
                );
                try std.testing.expectEqual(.response, c.mode);
                continue;
            }
            try std.testing.expectEqual(if (method == .HEAD) state.Mode.response else .sse, c.mode);
            try std.testing.expect(std.mem.indexOf(
                u8,
                output,
                "content-type: text/event-stream\r\n",
            ) != null);
            try std.testing.expect(std.mem.indexOf(u8, output, "content-length:") == null);
            try std.testing.expect(std.mem.indexOf(
                u8,
                output,
                "transfer-encoding: chunked\r\n",
            ) != null);
            try std.testing.expect(std.mem.endsWith(u8, output, "\r\n\r\n"));
        }
    }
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
            .source = invalid_handle,
            .result = .recv,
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

test "SSE ends after a silent callback disables ticks even after read EOF" {
    const Producer = struct {
        fn quiet(writer: response_types.SseWriter) bool {
            writer.setTick(0);
            return true;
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
    const pair = try testConnection(&server);
    defer testCloseReadAheadClient(&server, pair.client);
    const c = pair.c;
    try c.transport.input.appendSlice(c.allocator(), "GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try std.testing.expect(try c.readHead());
    try std.testing.expectEqual(1, server.admission.active);
    c.transport.read_eof = true;
    try c.respond(response_types.Response.sse(Producer.quiet));

    const limit = server.loop.now() + 5 * std.time.ns_per_s;
    while (server.connections.items.len != 0) {
        try std.testing.expect(c.transport.pending != 0);
        var results: [1]t.Completion = undefined;
        if ((try server.loop.poll(&results, .{ .until = limit })).len == 0)
            return error.TestTimedOut;
        c.transport.pending -= 1;
        try c.completed(results[0]);
        if (c.sse.finished and c.transport.sending) {
            try std.testing.expectEqualStrings("0\r\n\r\n", c.transport.tx.items);
        }
        server.reap();
    }
    try std.testing.expectEqual(0, server.admission.active);
}

test "SSE tick after EOF delivers an event before the final chunk" {
    const Producer = struct {
        var calls: usize = 0;

        fn produce(writer: response_types.SseWriter) bool {
            calls += 1;
            if (calls == 1) {
                writer.setTick(10);
                return true;
            }
            writer.send("update", "ready");
            return false;
        }
    };
    Producer.calls = 0;
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
    });
    defer server.deinit();
    const pair = try testConnection(&server);
    defer testCloseReadAheadClient(&server, pair.client);
    const c = pair.c;
    c.mode = .sse;
    c.transport.read_eof = true;
    c.request_state.response = response_types.Response.sse(Producer.produce);

    try c.pumpSse();
    const due = server.deadlines.nextDeadline().?;
    try server.expireTimers(due - 1);
    try std.testing.expectEqual(1, Producer.calls);
    try std.testing.expect(!c.transport.sending);

    try server.expireTimers(due);
    try std.testing.expectEqual(2, Producer.calls);
    try std.testing.expectEqual(null, server.deadlines.nextDeadline());
    try std.testing.expect(c.transport.sending);
    try std.testing.expect(std.mem.endsWith(
        u8,
        c.transport.tx.items,
        "event: update\r\ndata: ready\r\n\r\n\r\n0\r\n\r\n",
    ));
}

test "connection timers respect the startup memory limit without a worker pool" {
    var server: Server = undefined;
    try std.testing.expectError(error.OutOfMemory, server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1024,
        .max_memory_bytes = 1024,
    }));
    try std.testing.expectEqual(0, server.budget.used);
}

test "periodic polling covers control, shutdown, accept retry and memory pressure" {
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
}

test "retirement updates swapped indices before a WebSocket close timeout" {
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 3,
    });
    defer server.deinit();
    const gpa = server.budget.allocator();
    for (0..3) |_| {
        const c = try gpa.create(Server.Connection);
        c.* = .{
            .server = &server,
            .transport = .{ .handle = null },
            .request_state = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
        };
        try server.track(c);
    }
    const first = server.connections.items[0];
    const middle = server.connections.items[1];
    const last = server.connections.items[2];
    middle.close();
    first.close();
    try std.testing.expect((try server.timerWait(.forever)) == .none);
    server.reap();
    try std.testing.expectEqual(1, server.connections.items.len);
    try std.testing.expectEqual(last, server.connections.items[0]);
    try std.testing.expectEqual(0, last.index.?);

    try last.schedule(.ws_close, 100);
    try std.testing.expect(!server.needsPeriodicPoll(false));
    try server.expireTimers(99);
    try std.testing.expect(!last.transport.closing);
    try server.expireTimers(100);
    try std.testing.expect(last.transport.closing);
    server.reap();
    try std.testing.expectEqual(0, server.connections.items.len);
}

test "proxy observation skips informational status heads" {
    try std.testing.expectEqual(
        @as(u16, 201),
        finalProxyStatus(
            "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 201 Created\r\ncontent-length: 0\r\n\r\n",
        ),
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
    try connection.transport.input.appendSlice(
        connection.allocator(),
        "\r\n0\r\nX: ok\r\n\r\nNEXT",
    );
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

test "upload errors use the application error handler and retire initialized state once" {
    const Probe = struct {
        fail_init: bool,
        deinit_count: usize = 0,
        handler_thread: ?u64 = null,

        fn init(ctx: *context_types.Context) !?*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(ctx.application_state.?));
            if (self.fail_init) return error.UploadInit;
            return self;
        }

        fn body(_: *context_types.Context, _: ?*anyopaque, _: []const u8, _: bool) !void {
            return error.UploadWrite;
        }

        fn deinit(_: *context_types.Context, ptr: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.deinit_count += 1;
        }

        fn handle(_: *context_types.Context) !response_types.Response {
            return error.UnexpectedRouteDispatch;
        }

        fn map(ctx: *context_types.Context, err: anyerror) response_types.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx.application_state.?));
            self.handler_thread = io.sync.Thread.currentId();
            if (err == error.UploadInit) return config_types.defaultErrorHandler(ctx, err);
            return .{ .status = .service_unavailable, .body = "upload unavailable" };
        }
    };
    for ([_]bool{ false, true }) |blocking| {
        var probe: Probe = .{ .fail_init = false };
        var metrics: @import("metrics.zig").Collector = .{};
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{.{
                .method = .POST,
                .path = "/",
                .handler = Probe.handle,
                .on_body = Probe.body,
                .body_stream_init = Probe.init,
                .body_stream_deinit = Probe.deinit,
            }},
            .application_state = &probe,
            .metrics = &metrics,
            .error_handler = Probe.map,
            .blocking_handlers = blocking,
            .executor = if (blocking) .{ .threads = 1 } else .disabled,
            .max_connections = 1,
        });
        defer server.deinit();
        const gpa = server.budget.allocator();
        try server.connections.ensureTotalCapacity(gpa, 1);
        for ([_][]const u8{
            "Content-Length: 3\r\n\r\nabc",
            "Content-Length: 4\r\n\r\nabc",
            "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n",
        }, 0..) |payload, i| {
            probe = .{ .fail_init = i == 0 };
            const c = try gpa.create(Server.Connection);
            c.* = .{
                .server = &server,
                .transport = .{ .handle = null, .sending = true },
                .request_state = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
            };
            try server.track(c);
            metrics.connectionOpened();
            try c.transport.input.appendSlice(gpa, "POST / HTTP/1.1\r\nHost: x\r\n");
            try c.transport.input.appendSlice(gpa, payload);
            try c.process();
            const limit = server.loop.now() + 5 * std.time.ns_per_s;
            while (c.worker.active) {
                if (server.loop.now() >= limit) return error.TestTimedOut;
                var results: [1]t.Completion = undefined;
                if ((try server.loop.poll(&results, .{ .until = limit })).len == 0) continue;
                c.transport.pending -= 1;
                try c.completed(results[0]);
            }
            const mapped_on_worker = probe.handler_thread.? != io.sync.Thread.currentId();
            try std.testing.expectEqual(blocking, mapped_on_worker);
            try std.testing.expect(!c.request_state.keep_alive);
            try std.testing.expectEqual(null, c.timer);
            const failure = if (probe.fail_init) "UploadInit" else "UploadWrite";
            try std.testing.expectEqualStrings(failure, c.request_state.observation.error_name.?);
            const status: std.http.Status = if (probe.fail_init)
                .internal_server_error
            else
                .service_unavailable;
            try std.testing.expectEqual(status, c.request_state.response.status);
            try std.testing.expect(std.mem.indexOf(u8, c.transport.output.items, failure) == null);
            c.transport.sending = false;
            c.transport.output.clearRetainingCapacity();
            try c.afterSend();
            server.reap();
            try std.testing.expectEqual(0, server.connections.items.len);
            try std.testing.expectEqual(@intFromBool(!probe.fail_init), probe.deinit_count);
        }
        try std.testing.expectEqual(3, metrics.total_errors.load(.monotonic));
        try std.testing.expectEqual(3, metrics.completed_requests.load(.monotonic));
    }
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

test "HTTP observations finish on 101 delivery and WebSocket admission lasts until close" {
    const handlers = struct {
        fn ignore(_: websocket_types.WsConn, _: websocket_types.WsMessage) void {}
    };
    var metrics: @import("metrics.zig").Collector = .{};
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .metrics = &metrics,
        .max_connections = 1,
        .max_websocket_connections = 1,
    });
    defer server.deinit();
    const gpa = server.budget.allocator();
    try server.connections.ensureTotalCapacity(gpa, 1);
    for ([_]t.Status{ .ok, .canceled }) |status| {
        const c = try gpa.create(Server.Connection);
        c.* = .{
            .server = &server,
            .transport = .{ .handle = null, .sending = true, .receiving = true },
            .request_state = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
        };
        try server.track(c);
        metrics.connectionOpened();
        try c.transport.input.appendSlice(
            gpa,
            "GET / HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n" ++
                "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
        );
        try std.testing.expect(try c.readHead());
        try c.respond(response_types.Response.upgrade(handlers.ignore));
        try std.testing.expectEqual(1, metrics.active_requests.load(.monotonic));
        try std.testing.expect(c.options().deadline != null);
        c.transport.output.clearRetainingCapacity();
        try c.completeClient(.{
            .id = null,
            .source = invalid_handle,
            .result = .send,
            .status = status,
        });
        try std.testing.expectEqual(1, server.admission.active_websockets);
        if (status == .ok) {
            try std.testing.expectEqual(0, metrics.active_requests.load(.monotonic));
            try std.testing.expectEqual(null, c.options().deadline);
            try std.testing.expect(!c.transport.closing);
            c.close();
        }
        server.reap();
        try std.testing.expectEqual(0, server.admission.active_websockets);
    }
    try std.testing.expectEqual(1, metrics.completed_requests.load(.monotonic));
    try std.testing.expectEqual(1, metrics.aborted_requests.load(.monotonic));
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
        self.connection.upstream.input.deinit(self.connection.allocator());
        self.server.deinit();
    }

    fn execute(self: *ProxyDispatchTest, worker: bool) !void {
        if (worker) {
            _ = try Server.Connection.runHandler(&self.connection, 0);
            try self.connection.completed(.{
                .id = null,
                .source = invalid_handle,
                .result = .work,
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

test "invalid proxy targets return bad request on loop and worker" {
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

            try fixture.execute(worker);

            const connection = &fixture.connection;
            try std.testing.expectEqual(.response, connection.mode);
            try std.testing.expectEqual(.bad_request, connection.request_state.response.status);
            try std.testing.expect(std.mem.endsWith(
                u8,
                connection.transport.output.items,
                "bad_request",
            ));
            try std.testing.expectEqual(null, connection.upstream.handle);
            try std.testing.expectEqual(null, connection.worker_proxy);
            try std.testing.expectEqual(null, connection.worker.failure);
            try std.testing.expectEqualStrings(
                "InvalidRequest",
                connection.request_state.observation.error_name.?,
            );
        }
    }
}

test "hostless HTTP 1.0 proxy requests return bad request on loop and worker" {
    for ([_]bool{ false, true }) |worker| {
        var fixture: ProxyDispatchTest = .{};
        try fixture.init(ProxyDispatchTest.route, "GET / HTTP/1.0\r\n\r\n");
        defer fixture.deinit();

        try fixture.execute(worker);

        const c = &fixture.connection;
        try std.testing.expectEqual(.response, c.mode);
        try std.testing.expectEqual(.bad_request, c.request_state.response.status);
        try std.testing.expect(std.mem.startsWith(
            u8,
            c.transport.output.items,
            "HTTP/1.1 400 Bad Request\r\n",
        ));
        try std.testing.expect(!c.request_state.keep_alive);
        try std.testing.expectEqual(null, c.upstream.handle);
        try std.testing.expectEqualStrings("", c.upstream.request);
        try std.testing.expectEqual(@as(usize, 0), c.transport.pending);
    }
}

test "proxy completion applies the downstream HTTP version to chunked upstream responses" {
    const hints = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n";
    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    const chunks = "2\r\nok\r\n0\r\nX-Digest: visible\r\n\r\n";
    for ([_][]const u8{ "HTTP/1.0", "HTTP/1.1" }) |version| {
        for ([_]std.http.Method{ .GET, .HEAD }) |method| {
            const request = try std.fmt.allocPrint(
                std.testing.allocator,
                "{s} / {s}\r\nHost: upstream\r\n\r\n",
                .{ @tagName(method), version },
            );
            defer std.testing.allocator.free(request);
            var fixture: ProxyDispatchTest = .{};
            try fixture.init(ProxyDispatchTest.route, request);
            defer fixture.deinit();
            const c = &fixture.connection;
            c.mode = .proxy;
            const upstream = if (method == .HEAD) hints ++ head else hints ++ head ++ chunks;
            @memcpy(c.transport.response_buffer[0..upstream.len], upstream);

            try c.completeProxy(.{
                .id = null,
                .source = invalid_handle,
                .result = .recv,
                .status = .ok,
                .bytes = upstream.len,
            });

            const output = c.transport.output.items;
            try std.testing.expectEqual(.response, c.mode);
            try std.testing.expectEqual(@as(u16, 200), c.request_state.observation.status);
            try std.testing.expectEqual(null, c.request_state.observation.error_name);
            try std.testing.expect(try framing.complete(output, true, method == .HEAD));
            if (std.mem.eql(u8, version, "HTTP/1.0")) {
                try std.testing.expectEqualStrings(
                    if (method == .HEAD)
                        "HTTP/1.0 200 OK\r\nConnection: close\r\n\r\n"
                    else
                        "HTTP/1.0 200 OK\r\nConnection: close\r\n\r\nok",
                    output,
                );
            } else {
                try std.testing.expectEqualStrings(
                    if (method == .HEAD)
                        hints ++ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                    else
                        hints ++ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++ chunks,
                    output,
                );
            }
        }
    }
}

test "asterisk OPTIONS proxy routes match and preserve the upstream target" {
    const route = routing.proxyRoute(.OPTIONS, "*", .{ .address = t.Address.loopback(0) });
    var router = try routing.Router.init(std.testing.allocator, &.{route});
    defer router.deinit();
    const request = http.parse("OPTIONS * HTTP/1.1\r\nHost: upstream\r\n\r\n").request;
    var params: context_types.Params = .{};

    const entry = router.matchEntryRef(request.method, request.path, &params).?;
    try std.testing.expect(entry.proxy != null);
    const upstream = try proxy.buildRequest(std.testing.allocator, request);
    defer std.testing.allocator.free(upstream);

    try std.testing.expectEqualStrings(
        "OPTIONS * HTTP/1.1\r\nHost: upstream\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        upstream,
    );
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

test "shutdown retains running handler storage and skips queued work across timeout races" {
    const Probe = struct {
        entered: std.atomic.Value(bool) = .init(false),
        released: std.atomic.Value(bool) = .init(false),
        calls: usize = 0,
        closes: usize = 0,
        loop_id: u64,
        failed_closes: usize = 0,
        end: ?response_types.Stream.End = null,
        path_valid: bool = false,

        const Self = @This();
        const StreamState = struct { probe: *Self, path: []const u8 };

        // The completion sink has no context argument and runs on the loop thread.
        threadlocal var canceled: usize = 0;
        threadlocal var timed_out: usize = 0;

        fn observe(event: config_types.RequestEvent) void {
            const cause = event.error_name orelse return;
            if (std.mem.eql(u8, cause, "Canceled")) canceled += 1;
            if (std.mem.eql(u8, cause, "TimedOut")) timed_out += 1;
        }

        fn handle(ctx: *context_types.Context) !response_types.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx.application_state.?));
            self.calls += 1;
            self.entered.store(true, .release);
            while (!self.released.load(.acquire)) io.sync.Thread.yield();
            // Even after forced shutdown the callback still owns the request arena.
            var failing = ctx.*;
            failing.gpa = .failing;
            const wrapped = @import("../middleware/cache.zig").cache(60)(discarded);
            try std.testing.expectError(error.OutOfMemory, wrapped(&failing));
            const stream = try ctx.gpa.create(StreamState);
            stream.* = .{ .probe = self, .path = ctx.request.path };
            return .{ .stream = .{ .state = stream, .next = next, .close = close } };
        }

        fn discarded(ctx: *context_types.Context) !response_types.Response {
            return .{ .stream = .{
                .state = ctx.application_state.?,
                .next = next,
                .close = closeDiscarded,
            } };
        }

        fn closeDiscarded(raw: *anyopaque, end: response_types.Stream.End) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (end == .failed and io.sync.Thread.currentId() == self.loop_id) {
                self.failed_closes += 1;
            }
        }

        fn next(_: *anyopaque, _: *response_types.StreamWriter) anyerror!void {
            return error.UnexpectedStreamDispatch;
        }

        fn close(raw: *anyopaque, end: response_types.Stream.End) void {
            const stream: *StreamState = @ptrCast(@alignCast(raw));
            stream.probe.closes += 1;
            stream.probe.end = end;
            stream.probe.path_valid = std.mem.eql(u8, stream.path, "/work");
        }
    };

    for ([_]bool{ false, true }) |expire_first| {
        var probe: Probe = .{ .loop_id = io.sync.Thread.currentId() };
        Probe.canceled = 0;
        Probe.timed_out = 0;
        var collector: @import("metrics.zig").Collector = .{};
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{.{ .method = .GET, .path = "/work", .handler = Probe.handle }},
            .executor = .{ .threads = 1 },
            .blocking_handlers = true,
            .application_state = &probe,
            .max_connections = 2,
            .request_timeout_ms = 1,
            .metrics = &collector,
            .on_request_complete = Probe.observe,
        });
        {
            defer server.deinit();
            defer probe.released.store(true, .release);
            const gpa = server.budget.allocator();
            try server.connections.ensureTotalCapacity(gpa, 2);
            for (0..2) |_| {
                const c = try gpa.create(Server.Connection);
                c.* = .{
                    .server = &server,
                    .transport = .{ .handle = null },
                    .request_state = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
                };
                try server.track(c);
                collector.connectionOpened();
                try c.transport.input.appendSlice(gpa, "GET /work HTTP/1.1\r\nHost: x\r\n\r\n");
                try c.processOne();
            }
            // The sole worker cannot start the second handler until we release the first.
            const deadline = server.connections.items[1].options().deadline.?;
            const limit = server.loop.now() + 5 * std.time.ns_per_s;
            while (!probe.entered.load(.acquire) or server.loop.now() < deadline) {
                if (server.loop.now() >= limit) return error.TestTimedOut;
                io.sync.Thread.yield();
            }
            if (expire_first) {
                var results: [1]t.Completion = undefined;
                try std.testing.expectEqual(0, (try server.loop.poll(&results, .none)).len);
            }
            server.beginDrain(false);
            for (server.connections.items) |c| try std.testing.expect(!c.transport.closing);
            server.beginDrain(true);
            server.beginDrain(true);
            server.reap();
            try std.testing.expectEqual(2, server.connections.items.len);
            try std.testing.expectEqual(2, server.admission.active);
            try std.testing.expectEqual(2, collector.active_requests.load(.monotonic));
            try std.testing.expectEqual(0, probe.closes);
        }
        try std.testing.expectEqual(1, probe.calls);
        try std.testing.expectEqual(1, probe.closes);
        try std.testing.expectEqual(1, probe.failed_closes);
        try std.testing.expect(probe.path_valid);
        try std.testing.expectEqual(response_types.Stream.End.cancelled, probe.end.?);
        try std.testing.expectEqual(2, if (expire_first) Probe.timed_out else Probe.canceled);
        try std.testing.expectEqual(2, collector.aborted_requests.load(.monotonic));
        try std.testing.expectEqual(0, collector.active_requests.load(.monotonic));
        try std.testing.expectEqual(0, collector.active_conns.load(.monotonic));
        try std.testing.expectEqual(0, server.admission.active);
        try std.testing.expectEqual(0, server.budget.used);
    }
}

test "request deadline closes TCP while a running worker still owns its request" {
    const Probe = struct {
        entered: std.atomic.Value(bool) = .init(false),
        released: std.atomic.Value(bool) = .init(false),
        path_valid: bool = false,
        canceled: bool = false,

        fn handle(ctx: *context_types.Context) !response_types.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx.application_state.?));
            self.entered.store(true, .release);
            while (!self.released.load(.acquire)) io.sync.Thread.yield();
            self.path_valid = std.mem.eql(u8, ctx.request.path, "/blocked");
            self.canceled = ctx.deadline_ns != null and ctx.isCanceled();
            return .{};
        }
    };
    var probe: Probe = .{};
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{.{ .method = .GET, .path = "/blocked", .handler = Probe.handle }},
        .application_state = &probe,
        .executor = .{ .threads = 1 },
        .blocking_handlers = true,
        .request_timeout_ms = 50,
        .max_connections = 1,
    });
    var buffer: [1]u8 = undefined;
    {
        defer server.deinit();
        defer probe.released.store(true, .release);
        const pair = try testConnection(&server);
        defer testCloseReadAheadClient(&server, pair.client);
        const c = pair.c;
        const request = "GET /blocked HTTP/1.1\r\nHost: x\r\n\r\n";
        try c.transport.input.appendSlice(c.allocator(), request);
        try c.process();
        const limit = server.loop.now() + 5 * std.time.ns_per_s;
        while (!probe.entered.load(.acquire)) {
            if (server.loop.now() >= limit) return error.TestTimedOut;
            io.sync.Thread.yield();
        }

        // Count the untagged client receive for safe cleanup on a failed assertion.
        _ = try server.loop.recv(pair.client, &buffer, .{ .deadline = limit });
        server.listener_pending += 1;
        while (true) {
            if (server.loop.now() >= limit) return error.TestTimedOut;
            const wait = try server.timerWait(.{ .until = limit });
            var results: [1]t.Completion = undefined;
            if ((try server.loop.poll(&results, wait)).len == 0) continue;
            const result = results[0];
            if (result.tag == 0) {
                server.listener_pending -= 1;
                try std.testing.expectEqual(t.Status.eof, result.status);
                break;
            }
            c.transport.pending -= 1;
            try c.completed(result);
        }
        server.reap();
        try std.testing.expectEqual(1, server.connections.items.len);
        try std.testing.expect(c.worker.active and c.transport.closing);
        try std.testing.expectEqual(null, c.transport.handle);
        try std.testing.expectEqualStrings("TimedOut", c.request_state.observation.error_name.?);
    }
    try std.testing.expect(probe.path_valid);
    try std.testing.expect(probe.canceled);
}

test "WebSocket send failure retains a worker delivered in the same completion batch" {
    const Echo = struct {
        fn run(
            _: ?*anyopaque,
            arena: std.mem.Allocator,
            message: websocket_types.WsMessage,
        ) ![]const u8 {
            return arena.dupe(u8, message.data);
        }
    };

    for ([_]bool{ true, false }) |send_first| {
        var collector: @import("metrics.zig").Collector = .{};
        var server: Server = undefined;
        try server.init(.{
            .gpa = std.testing.allocator,
            .address = t.Address.loopback(0),
            .routes = &.{},
            .executor = .{ .threads = 1 },
            .max_connections = 1,
            .metrics = &collector,
        });
        {
            defer server.deinit();
            const pair = try testConnection(&server);
            defer testCloseReadAheadClient(&server, pair.client);
            const c = pair.c;
            c.mode = .websocket;
            c.request_state.response = response_types.Response.upgradeBlocking(null, Echo.run);
            try c.transport.output.appendSlice(c.allocator(), &.{ 0x81, 1, 'x' });
            try c.flush();
            var message = "next".*;
            try c.startWsWork(.{ .opcode = .text, .data = &message });

            // Drive real SEND and worker operations without delivering either result yet.
            const deadline = server.loop.now() + 5 * std.time.ns_per_s;
            while (server.loop.stats().queued_results < 2) {
                if (server.loop.now() >= deadline) return error.TestTimedOut;
                _ = try server.loop.poll(&.{}, .none);
                io.sync.Thread.yield();
            }
            var results: [2]t.Completion = undefined;
            const batch = try server.loop.poll(&results, .none);
            try std.testing.expectEqual(@as(usize, 2), batch.len);
            const send_index: usize = if (batch[0].kind() == .send) 0 else 1;
            const work_index = 1 - send_index;
            try batch[send_index].check();
            try batch[work_index].check();
            try std.testing.expectEqual(t.Kind.work, batch[work_index].kind());
            try std.testing.expectError(error.StaleOperation, server.loop.cancel(c.worker.id.?));

            // Inject the transport failure after actual delivery to select both callback orders.
            batch[send_index].status = .failed;
            batch[send_index].failure = .{ .kind = error.NativeFailure };
            const order: [2]usize = if (send_first)
                .{ send_index, work_index }
            else
                .{ work_index, send_index };
            for (order, 0..) |index, dispatched| {
                c.transport.pending -= 1;
                try c.completed(batch[index]);
                if (send_first and dispatched == 0) {
                    server.reap();
                    try std.testing.expectEqual(@as(usize, 1), server.connections.items.len);
                    try std.testing.expect(c.transport.closing and c.worker.active);
                    try std.testing.expect(c.worker.id != null and c.worker.arena != null);
                    try std.testing.expectEqualStrings("next", c.worker.result);
                }
            }
            try std.testing.expect(c.transport.closing and !c.worker.active);
            try std.testing.expectEqual(null, c.worker.id);
            try std.testing.expectEqualStrings(
                "NativeFailure",
                c.request_state.observation.error_name.?,
            );
        }
        try std.testing.expectEqual(@as(usize, 0), server.budget.used);
        try std.testing.expectEqual(@as(u64, 0), collector.active_conns.load(.monotonic));
    }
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
            .source = invalid_handle,
            .result = .work,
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
        server.track(connection) catch |err| {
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
            .source = invalid_handle,
            .result = .send,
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

test "idle timeout only applies while waiting for the next request" {
    var server: Server = undefined;
    try server.init(.{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .executor = .disabled,
        .max_connections = 1,
        .idle_timeout_ms = 1,
        .request_timeout_ms = 0,
    });
    defer server.deinit();
    var c: Server.Connection = .{
        .server = &server,
        .transport = .{ .handle = null, .receiving = true },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(server.budget.allocator()) },
    };
    defer c.request_state.deinit(&server.budget);
    defer c.transport.input.deinit(c.allocator());
    defer c.finishObservation(false);

    try std.testing.expect(c.receiveOptions().deadline != null);
    try c.transport.input.appendSlice(c.allocator(), "POST / HTTP/1.1\r\n");
    try std.testing.expect(!try c.readHead());
    try std.testing.expectEqual(null, c.receiveOptions().deadline);
    try c.transport.input.appendSlice(c.allocator(), "Host: x\r\nContent-Length: 4\r\n\r\n");
    try std.testing.expect(try c.readHead());
    try std.testing.expect(!try c.readBody());
    try std.testing.expectEqual(0, c.input().len);
    try std.testing.expectEqual(null, c.receiveOptions().deadline);
    try std.testing.expectEqual(null, c.options().deadline);
    c.mode = .response;
    try std.testing.expectEqual(null, c.options().deadline);
}

test "request deadlines remain active without metrics or lifecycle callbacks" {
    var application_state: u32 = 42;
    var limiter: @import("../middleware/rate_limit.zig").RateLimitState = .{};
    var request_ids: @import("../middleware/logging.zig").RequestIds = .{};
    var server: Server = undefined;
    const config: config_types.Config = .{
        .gpa = std.testing.allocator,
        .address = t.Address.loopback(0),
        .routes = &.{},
        .rate_limit_state = &limiter,
        .request_ids = &request_ids,
        .executor = .disabled,
        .max_connections = 2,
        .idle_timeout_ms = 5000,
        .request_timeout_ms = 50,
    };
    try server.init(config.withState(&application_state));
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
    try std.testing.expect(try ctx.state(u32) == &application_state);
    try std.testing.expectError(error.InvalidApplicationState, ctx.state(u64));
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
    server.track(connection) catch |err| {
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
        .source = invalid_handle,
        .result = .send,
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
        server.track(c) catch |err| {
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
        try std.testing.expect(
            std.mem.indexOf(u8, c.transport.output.items, "firstHTTP/1.1") != null,
        );
        try std.testing.expect(std.mem.endsWith(u8, c.transport.output.items, "second"));
        std.mem.swap(std.ArrayListUnmanaged(u8), &c.transport.output, &c.transport.tx);
        // Model the outstanding SEND borrow: neither shutdown nor reap may release it.
        {
            c.transport.pending = 1;
            defer {
                c.transport.pending = 0;
                if (c.transport.closing) c.retireIfIdle();
            }
            server.beginDrain(immediate);
            server.reap();
            try std.testing.expectEqual(@as(usize, 1), server.connections.items.len);
            try std.testing.expectEqual(@as(usize, 2), server.admission.active);
            try std.testing.expectEqual(immediate, c.transport.closing);
        }
        try c.completeClient(.{
            .id = null,
            .source = invalid_handle,
            .result = .send,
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
        server.track(c) catch |err| {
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
                .source = invalid_handle,
                .result = .send,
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
    server.track(c) catch |err| {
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
        .source = invalid_handle,
        .result = .send,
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

const TestPair = struct { c: *Server.Connection, client: t.Handle };

fn testConnection(server: *Server) !TestPair {
    const listener = server.listener.?;
    const dial = try server.loop.dial(try server.loop.localAddress(listener), .{});
    _ = try server.loop.accept(listener, .{});
    var peer: ?t.Handle = null;
    var client: ?t.Handle = null;
    const deadline = server.loop.now() + 5_000_000_000;
    for (0..2) |_| {
        var results: [1]t.Completion = undefined;
        if ((try server.loop.poll(&results, .{ .until = deadline })).len == 0)
            return error.TestTimedOut;
        try results[0].check();
        if (results[0].kind() == .accept) peer = try results[0].acquired();
        if (results[0].matches(dial)) client = try results[0].acquired();
    }
    const gpa = server.budget.allocator();
    const c = try gpa.create(Server.Connection);
    c.* = .{
        .server = server,
        .transport = .{ .handle = peer.? },
        .request_state = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
    };
    try server.track(c);
    if (server.config.metrics) |collector| collector.connectionOpened();
    return .{ .c = c, .client = client.? };
}

// Real handles keep submission and retirement contracts in these tests; terminal results
// for the initial batch/read are injected to choose both completion orders deterministically.
fn testReadAheadConnection(server: *Server) !TestPair {
    const pair = try testConnection(server);
    const c = pair.c;
    c.transport.sending = true;
    c.batching = true;
    try c.transport.input.appendSlice(c.allocator(), "GET /first HTTP/1.1\r\nHost: x\r\n\r\n");
    try c.processOne();
    std.mem.swap(std.ArrayListUnmanaged(u8), &c.transport.output, &c.transport.tx);
    return pair;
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
            .source = c.transport.handle.?,
            .result = .recv,
            .status = .ok,
            .bytes = request.len,
        };
        const sent: t.Completion = .{
            .id = null,
            .source = c.transport.handle.?,
            .result = .send,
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
            try std.testing.expect(server.deadlines.nextDeadline().? >= before + 60_000_000_000);
            try std.testing.expectEqual(@as(usize, 0), server.admission.active);
            try c.completeClient(received);
        }
        try std.testing.expectEqual(@as(u64, 1), collector.completed_requests.load(.monotonic));
        try std.testing.expectEqual(@as(u64, 0), collector.aborted_requests.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        try std.testing.expectEqual(@as(usize, 1), c.batch.len);
        try std.testing.expect(c.batch.close_after);
        try std.testing.expect(c.transport.sending);
        try std.testing.expect(c.timer == null);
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
            .source = c.transport.handle.?,
            .result = .recv,
            .status = .eof,
            .bytes = if (with_request) request.len else 0,
        });
        try std.testing.expect(c.transport.read_eof);
        try std.testing.expect(!c.transport.closing);
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        try std.testing.expectEqual(@as(u64, 0), collector.completed_requests.load(.monotonic));
        try c.completeClient(.{
            .id = null,
            .source = c.transport.handle.?,
            .result = .send,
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
            const batch = try server.loop.poll(&results, .{ .until = deadline });
            try std.testing.expectEqual(@as(usize, 1), batch.len);
            try std.testing.expectEqual(t.Kind.send, results[0].kind());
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
            .source = c.transport.handle.?,
            .result = .recv,
            .status = status,
        });
        try std.testing.expect(c.transport.closing);
        try std.testing.expect(!c.transport.receiving);
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        try std.testing.expectEqual(@as(u64, 0), collector.aborted_requests.load(.monotonic));
        try c.completed(.{
            .id = null,
            .source = invalid_handle,
            .result = .send,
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
    try std.testing.expect(c.timer == null);
    try c.completeClient(.{
        .id = null,
        .source = c.transport.handle.?,
        .result = .send,
        .status = .ok,
    });
    const deadline = server.deadlines.nextDeadline().?;
    try server.expireTimers(deadline - 1);
    try std.testing.expectEqual(deadline, server.deadlines.nextDeadline().?);
    try std.testing.expect(!c.transport.closing);
    try server.expireTimers(deadline);
    try std.testing.expect(!c.transport.closing);
    try std.testing.expect(c.transport.read_ahead_timed_out);
    try std.testing.expect(c.timer == null);
    try server.expireTimers(deadline + 1);
    var results: [1]t.Completion = undefined;
    const results_until = server.loop.now() + 5 * std.time.ns_per_s;
    const batch = try server.loop.poll(&results, .{ .until = results_until });
    try std.testing.expectEqual(@as(usize, 1), batch.len);
    try std.testing.expectEqual(t.Kind.recv, results[0].kind());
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
            try c.transport.input.appendSlice(
                c.allocator(),
                "GET /batch HTTP/1.1\r\nHost: x\r\n\r\n",
            );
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
            .source = c.transport.handle.?,
            .result = .recv,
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
            .source = c.transport.handle.?,
            .result = .send,
            .status = .ok,
        });
        try std.testing.expect(c.transport.receiving);
        try std.testing.expect(!c.transport.read_ahead);
        try std.testing.expectEqual(@as(usize, 0), server.admission.active);
        try std.testing.expectEqual(
            @as(u64, @intCast(limit)),
            collector.completed_requests.load(.monotonic),
        );
        try std.testing.expectEqualStrings(prefix, c.input());
        // Complete the real continuation read, so close must retire both live operations.
        const suffix = " x\r\nConnection: close\r\n\r\n";
        _ = try server.loop.sendAll(pair.client, suffix, .{});
        server.listener_pending += 1;
        const deadline = server.loop.now() + 5_000_000_000;
        while (c.batch.len == 0) {
            var results: [1]t.Completion = undefined;
            if ((try server.loop.poll(&results, .{ .until = deadline })).len == 0)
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
        .source = c.transport.handle.?,
        .result = .recv,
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
        const wait_until = io.time.now() + 5 * std.time.ns_per_s;
        // A readiness driver can finish writes inline. Drain the write first so
        // queued completions cannot prevent the next poll from processing RECV.
        while (true) {
            if (io.time.now() >= wait_until) return error.TestTimedOut;
            var results: [1]t.Completion = undefined;
            const poll_until = server.loop.now() + 20 * std.time.ns_per_ms;
            const batch = try server.loop.poll(&results, .{ .until = poll_until });
            if (batch.len == 0) continue;
            try std.testing.expectEqual(sent, results[0].id.?);
            try std.testing.expectEqual(t.Kind.send, results[0].kind());
            try results[0].check();
            try std.testing.expectEqual(request.len, results[0].bytes);
            break;
        }

        try c.readAhead();
        const id = c.transport.read_ahead_id.?;
        const native_id = switch (server.loop.operations[id.index].state) {
            .native => |native_id| native_id,
            else => unreachable,
        };
        const table = io.testing.nativeOperations(&server.loop);
        const native_slot = &table.slots[native_id.slot];
        // Observe this receive's terminal state, rather than a platform-dependent
        // completion count. Neither queue may deliver it to the server before expiry.
        while (native_slot.state != .completed) {
            if (io.time.now() >= wait_until) return error.TestTimedOut;
            try server.loop.runtime.runOnce(20_000_000);
        }
        try std.testing.expectEqual(native_id.generation, native_slot.generation);
        try std.testing.expect(native_slot.result == .read);
        try std.testing.expect(native_slot.result.read == .bytes);
        const received_len = native_slot.result.read.bytes;
        try std.testing.expect(received_len > 0);
        try std.testing.expect(received_len <= request.len);
        try std.testing.expectEqualStrings(
            request[0..received_len],
            c.transport.scratch[0..received_len],
        );
        if (adapter_queued) {
            try std.testing.expectEqual(@as(usize, 0), (try server.loop.poll(&.{}, .none)).len);
            const done = switch (server.loop.operations[id.index].state) {
                .done => |done| done,
                else => unreachable,
            };
            try std.testing.expectEqual(t.Status.ok, done.status);
            try std.testing.expectEqual(received_len, done.bytes);
        }
        try std.testing.expectEqual(@as(usize, 1), server.admission.active);
        // SEND's callback and expiry run before this already-successful RECV is delivered.
        try c.completeClient(.{
            .id = null,
            .source = c.transport.handle.?,
            .result = .send,
            .status = .ok,
        });
        const deadline = server.deadlines.nextDeadline().?;
        try std.testing.expect(server.loop.now() < deadline);
        clock_value = deadline + 1;
        try server.expireTimers(server.loop.now());
        try std.testing.expect(!c.transport.closing);
        try std.testing.expect(!c.transport.read_ahead_timed_out);
        const delivery_until = io.time.now() + 5 * std.time.ns_per_s;
        var queued_delivered = false;
        while (c.batch.len == 0) {
            if (io.time.now() >= delivery_until) return error.TestTimedOut;
            var results: [1]t.Completion = undefined;
            const poll_until = server.loop.now() + 20 * std.time.ns_per_ms;
            const batch = try server.loop.poll(&results, .{ .until = poll_until });
            if (batch.len == 0) continue;
            try std.testing.expectEqual(@intFromPtr(c), results[0].tag);
            try std.testing.expectEqual(t.Kind.recv, results[0].kind());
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
        .source = c.transport.handle.?,
        .result = .send,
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
