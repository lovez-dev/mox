//! Real-network regression fixture. The smoke and soak clients own the server lifetime.

const std = @import("std");
const mox = @import("mox");

const State = struct {
    control: mox.server.ServerControl = .{},
    static_path: []const u8,
    loop_thread_id: u64,
    blocking: bool,
};

fn state(ctx: *mox.server.Context) *State {
    return @ptrCast(@alignCast(ctx.application_state.?));
}

fn index(ctx: *mox.server.Context) !mox.response.Response {
    // This assertion turns blocking_handlers into an observed behavior, rather than
    // merely exercising the same handlers with a different configuration value.
    if (state(ctx).blocking and mox.io.sync.Thread.currentId() == state(ctx).loop_thread_id) {
        return error.HandlerRanOnLoopThread;
    }
    return .{ .body = "hello from io-core\n" };
}

fn echo(ctx: *mox.server.Context) !mox.response.Response {
    return .{ .body = ctx.body, .content_type = "application/octet-stream" };
}

fn value(ctx: *mox.server.Context) !mox.response.Response {
    return .{ .body = try std.fmt.allocPrint(ctx.gpa, "value:{s}\n", .{ctx.param("id").?}) };
}

fn jsonRoundTrip(ctx: *mox.server.Context) !mox.response.Response {
    const Payload = struct { message: []const u8, count: u32 };
    const parsed = try ctx.json(Payload);
    defer parsed.deinit();
    return mox.response.Response.json(ctx.gpa, .{
        .message = parsed.value.message,
        .next = parsed.value.count + 1,
        .accepted = true,
    });
}

fn formValues(ctx: *mox.server.Context) !mox.response.Response {
    return mox.response.Response.json(ctx.gpa, .{
        .raw = try ctx.requireForm("value"),
        .decoded = try ctx.formDecoded("value"),
        .duplicate = try ctx.formDecoded("duplicate"),
        .empty = try ctx.formDecoded("empty"),
        .bare = try ctx.form("bare"),
        .missing = try ctx.form("missing"),
        .encoded_name = try ctx.formDecoded("field name"),
    });
}

fn cookieValue(ctx: *mox.server.Context) !mox.response.Response {
    // Return the borrowed header slice directly: its request must survive queued sends.
    return .{
        .body = ctx.cookie(ctx.param("name").?) orelse return error.MissingCookie,
        .content_type = "application/octet-stream",
    };
}

fn redirectStatic(_: *mox.server.Context) !mox.response.Response {
    return mox.response.Response.redirect("/value/static", .see_other);
}

fn redirectDynamic(ctx: *mox.server.Context) !mox.response.Response {
    const target = try std.fmt.allocPrint(
        ctx.gpa,
        "/value/{s}?from=redirect",
        .{ctx.param("id").?},
    );
    return mox.response.Response.redirectTo(ctx.gpa, target, .temporary_redirect);
}

const Upload = struct {
    initialized: std.atomic.Value(usize) = .init(0),
    deinitialized: std.atomic.Value(usize) = .init(0),
    finals: std.atomic.Value(usize) = .init(0),
    bytes: std.atomic.Value(usize) = .init(0),
    sum: std.atomic.Value(usize) = .init(0),
    parts: std.atomic.Value(usize) = .init(0),
    multipart_complete: std.atomic.Value(usize) = .init(0),
    handlers: std.atomic.Value(usize) = .init(0),
    guard_calls: std.atomic.Value(usize) = .init(0),
    error_calls: std.atomic.Value(usize) = .init(0),
};

const UploadState = struct {
    upload: *Upload,
    parser: ?mox.multipart.StreamParser = null,

    fn part(ptr: ?*anyopaque, event: mox.multipart.StreamEvent) !void {
        const self: *UploadState = @ptrCast(@alignCast(ptr.?));
        switch (event) {
            .part_begin => _ = self.upload.parts.fetchAdd(1, .release),
            .part_data => |bytes| self.add(bytes),
            .complete => _ = self.upload.multipart_complete.fetchAdd(1, .release),
            .part_end => {},
        }
    }

    fn add(self: *UploadState, bytes: []const u8) void {
        var sum: usize = 0;
        for (bytes) |byte| sum += byte;
        _ = self.upload.sum.fetchAdd(sum, .release);
        _ = self.upload.bytes.fetchAdd(bytes.len, .release);
    }
};

fn uploadSlot(ctx: *mox.server.Context) !*Upload {
    const id = try std.fmt.parseInt(usize, ctx.param("id").?, 10);
    if (id >= application(ctx).uploads.len) return error.InvalidUploadId;
    return &application(ctx).uploads[id];
}

fn uploadInit(ctx: *mox.server.Context) !?*anyopaque {
    const upload = try uploadSlot(ctx);
    const consumer = try ctx.gpa.create(UploadState);
    consumer.* = .{ .upload = upload };
    if (std.mem.eql(u8, ctx.route_path.?, "/multipart/:id")) {
        const boundary = mox.multipart.extractBoundary(
            try ctx.requireHeader("content-type"),
        ) orelse return error.MissingBoundary;
        consumer.parser = try mox.multipart.StreamParser.init(ctx.gpa, boundary);
    }
    _ = upload.initialized.fetchAdd(1, .release);
    return consumer;
}

fn uploadBody(
    ctx: *mox.server.Context,
    ptr: ?*anyopaque,
    bytes: []const u8,
    final: bool,
) !void {
    const consumer: *UploadState = @ptrCast(@alignCast(ptr.?));
    if (std.mem.eql(u8, ctx.route_path.?, "/abort/:id")) return error.UploadRejected;
    if (consumer.parser) |*parser| {
        try parser.feed(bytes, final, consumer, UploadState.part);
    } else {
        consumer.add(bytes);
    }
    if (final) _ = consumer.upload.finals.fetchAdd(1, .release);
}

fn uploadDeinit(_: *mox.server.Context, ptr: ?*anyopaque) void {
    const consumer: *UploadState = @ptrCast(@alignCast(ptr.?));
    if (consumer.parser) |*parser| parser.deinit();
    _ = consumer.upload.deinitialized.fetchAdd(1, .release);
}

fn verifyUpload(ctx: *mox.server.Context, token: []const u8) !bool {
    const upload = try uploadSlot(ctx);
    _ = upload.guard_calls.fetchAdd(1, .release);
    if (mox.io.sync.Thread.currentId() != state(ctx).loop_thread_id) {
        return error.GuardRanOffLoopThread;
    }
    if (std.mem.eql(u8, token, "unavailable")) return error.VerifierUnavailable;
    return std.mem.eql(u8, token, "upload-token");
}

fn uploadError(ctx: *mox.server.Context, err: anyerror) mox.response.Response {
    const on_loop = mox.io.sync.Thread.currentId() == state(ctx).loop_thread_id;
    if (on_loop == state(ctx).blocking) {
        return .{ .status = .internal_server_error, .body = "wrong error handler thread" };
    }
    if (err == error.OutOfMemory and std.mem.eql(u8, ctx.request.path, "/stream-failure")) {
        // The replacement stream must survive cleanup of the discarded one.
        var replacement = stream(ctx) catch return .{ .status = .internal_server_error };
        replacement.status = .service_unavailable;
        return replacement;
    }
    if (err == error.VerifierUnavailable) {
        const upload = uploadSlot(ctx) catch return .{ .status = .internal_server_error };
        _ = upload.error_calls.fetchAdd(1, .release);
        return .{ .status = .service_unavailable, .body = "auth unavailable\n" };
    }
    return .{ .status = .internal_server_error, .body = "internal error\n" };
}

fn authUploadStatus(ctx: *mox.server.Context) !mox.response.Response {
    const upload = try uploadSlot(ctx);
    return .{ .body = try std.fmt.allocPrint(ctx.gpa, "{d} {d} {d} {d} {d} {d} {d}\n", .{
        upload.initialized.load(.acquire),
        upload.deinitialized.load(.acquire),
        upload.finals.load(.acquire),
        upload.bytes.load(.acquire),
        upload.handlers.load(.acquire),
        upload.guard_calls.load(.acquire),
        upload.error_calls.load(.acquire),
    }) };
}

fn uploadStatus(ctx: *mox.server.Context) !mox.response.Response {
    const upload = try uploadSlot(ctx);
    return .{ .body = try std.fmt.allocPrint(ctx.gpa, "{d} {d} {d} {d} {d} {d} {d}\n", .{
        upload.initialized.load(.acquire),
        upload.deinitialized.load(.acquire),
        upload.finals.load(.acquire),
        upload.bytes.load(.acquire),
        upload.sum.load(.acquire),
        upload.parts.load(.acquire),
        upload.multipart_complete.load(.acquire),
    }) };
}

fn uploadDone(ctx: *mox.server.Context) !mox.response.Response {
    const upload = try uploadSlot(ctx);
    _ = upload.handlers.fetchAdd(1, .release);
    if (!ctx.request.body_complete or ctx.body.len != 0) return error.CachedStreamingBody;
    if (upload.finals.load(.acquire) != 1) return error.InvalidFinalCount;
    return .{ .body = "uploaded\n" };
}

fn large(ctx: *mox.server.Context) !mox.response.Response {
    const body = try ctx.gpa.alloc(u8, 4 * 1024 * 1024);
    for (body, 0..) |*byte, i| byte.* = @intCast(i % 251);
    return .{ .body = body, .content_type = "application/octet-stream" };
}

fn disk(ctx: *mox.server.Context) !mox.response.Response {
    return .{ .file_path = state(ctx).static_path, .content_type = "application/octet-stream" };
}

const StreamState = struct {
    index: usize = 0,
    closes: *std.atomic.Value(usize),

    fn next(ptr: *anyopaque, writer: *mox.response.StreamWriter) !void {
        const self: *StreamState = @ptrCast(@alignCast(ptr));
        const chunks = [_][]const u8{ "first\n", "second\n", "third\n" };
        if (self.index < chunks.len) {
            try writer.writeAll(chunks[self.index]);
            self.index += 1;
        }
        if (self.index == chunks.len) writer.finish();
    }

    fn close(ptr: *anyopaque, end: mox.response.Stream.End) void {
        const self: *StreamState = @ptrCast(@alignCast(ptr));
        if (end == .complete) _ = self.closes.fetchAdd(1, .release);
    }
};

// Stream callbacks run on the loop; handlers can inspect this counter on workers.
// Keeping it in the application object avoids global mutable test coordination.
const Application = struct {
    server: State,
    stream_closes: std.atomic.Value(usize) = .init(0),
    failed_stream_closes: std.atomic.Value(usize) = .init(0),
    uploads: [32]Upload = @splat(.{}),
};

fn application(ctx: *mox.server.Context) *Application {
    return @fieldParentPtr("server", state(ctx));
}

fn stream(ctx: *mox.server.Context) !mox.response.Response {
    const producer = try ctx.gpa.create(StreamState);
    producer.* = .{ .closes = &application(ctx).stream_closes };
    return .{ .stream = .{
        .state = producer,
        .next = StreamState.next,
        .close = StreamState.close,
    } };
}

const FailedStream = struct {
    fn handle(ctx: *mox.server.Context) !mox.response.Response {
        // Only the cache middleware's header allocation should fail.
        var failing = ctx.*;
        failing.gpa = .failing;
        const wrapped = mox.middleware.cache(60)(produce);
        // Recover and retry in the same dispatch. Neither failed producer may be lost.
        return wrapped(&failing) catch |err| {
            if (err != error.OutOfMemory) return err;
            return wrapped(&failing);
        };
    }

    fn produce(ctx: *mox.server.Context) !mox.response.Response {
        return .{ .stream = .{ .state = application(ctx), .next = next, .close = close } };
    }

    fn next(_: *anyopaque, _: *mox.response.StreamWriter) !void {
        return error.UnexpectedStreamDispatch;
    }

    fn close(ptr: *anyopaque, end: mox.response.Stream.End) void {
        const app: *Application = @ptrCast(@alignCast(ptr));
        if (end == .failed and mox.io.sync.Thread.currentId() == app.server.loop_thread_id) {
            _ = app.failed_stream_closes.fetchAdd(1, .release);
        }
    }

    fn status(ctx: *mox.server.Context) !mox.response.Response {
        const count = application(ctx).failed_stream_closes.load(.acquire);
        return .{ .body = try std.fmt.allocPrint(ctx.gpa, "{d}", .{count}) };
    }
};

fn streamClosed(ctx: *mox.server.Context) !mox.response.Response {
    return .{ .body = try std.fmt.allocPrint(
        ctx.gpa,
        "{d}\n",
        .{application(ctx).stream_closes.load(.acquire)},
    ) };
}

fn events(writer: mox.sse.Writer) bool {
    writer.send("ready", "hello\nworld");
    writer.close();
    return false;
}

// Session callbacks have no application-state argument. These atomics belong to this
// fixture process; delayed-event scenarios open one stream at a time.
var delayed_event_calls: std.atomic.Value(usize) = .init(0);
var websocket_closes: std.atomic.Value(usize) = .init(0);

fn delayedEvents(writer: mox.sse.Writer) bool {
    if (delayed_event_calls.fetchAdd(1, .acq_rel) == 0) {
        writer.setTick(40);
        return true;
    }
    writer.send("delayed", "after half-close");
    writer.close();
    return false;
}

fn delayedSse(_: *mox.server.Context) !mox.response.Response {
    delayed_event_calls.store(0, .release);
    return mox.response.Response.sse(delayedEvents);
}

fn websocketCloseCount(ctx: *mox.server.Context) !mox.response.Response {
    return .{ .body = try std.fmt.allocPrint(
        ctx.gpa,
        "{d}\n",
        .{websocket_closes.load(.acquire)},
    ) };
}

fn sse(_: *mox.server.Context) !mox.response.Response {
    return mox.response.Response.sse(events);
}

fn wsEcho(conn: mox.websocket.Connection, message: mox.websocket.Message) void {
    switch (message.opcode) {
        .text => conn.sendText(message.data) catch conn.close(),
        .binary => conn.sendBinary(message.data) catch conn.close(),
        .close => _ = websocket_closes.fetchAdd(1, .release),
        else => {},
    }
}

fn websocket(_: *mox.server.Context) !mox.response.Response {
    return mox.response.Response.upgrade(wsEcho);
}

fn wsWorker(
    user_state: ?*anyopaque,
    _: std.mem.Allocator,
    message: mox.websocket.Message,
) ![]const u8 {
    const shared: *State = @ptrCast(@alignCast(user_state.?));
    if (mox.io.sync.Thread.currentId() == shared.loop_thread_id) {
        return error.WebSocketHandlerRanOnLoopThread;
    }
    return message.data;
}

fn websocketBlocking(ctx: *mox.server.Context) !mox.response.Response {
    return mox.response.Response.upgradeBlocking(state(ctx), wsWorker);
}

fn shutdown(ctx: *mox.server.Context) !mox.response.Response {
    state(ctx).control.shutdown();
    return .{ .body = "shutting down\n" };
}

fn ready(address: mox.io.Address) void {
    var buffer: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, "READY {d}\n", .{address.port().?}) catch return;
    mox.io.console.write(line);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const soak = args.len > 3 and std.mem.eql(u8, args[args.len - 1], "soak");
    const argc = args.len - @as(usize, @intFromBool(soak));
    if (argc != 3 and (argc != 4 or !std.mem.eql(u8, args[3], "synchronous"))) {
        return error.ExpectedUpstreamPortAndStaticFilePath;
    }
    var metrics: mox.observability.Collector = .{};
    const upstream_port = try std.fmt.parseInt(u16, args[1], 10);
    var app: Application = .{ .server = .{
        .static_path = args[2],
        .loop_thread_id = mox.io.sync.Thread.currentId(),
        .blocking = argc == 3,
    } };
    const routes = [_]mox.router.Route{
        .{ .method = .GET, .path = "/", .handler = index },
        .{ .method = .GET, .path = "/metrics", .handler = mox.observability.metricsHandler },
        .{ .method = .POST, .path = "/echo", .handler = echo },
        .{ .method = .GET, .path = "/value/:id", .handler = value },
        .{ .method = .POST, .path = "/json", .handler = jsonRoundTrip },
        .{ .method = .POST, .path = "/form", .handler = formValues },
        .{ .method = .GET, .path = "/cookie/:name", .handler = cookieValue },
        .{ .method = .GET, .path = "/redirect", .handler = redirectStatic },
        .{ .method = .GET, .path = "/redirect/:id", .handler = redirectDynamic },
        .{ .method = .GET, .path = "/upload-state/:id", .handler = uploadStatus },
        .{ .method = .GET, .path = "/auth-upload-state/:id", .handler = authUploadStatus },
        .{
            .method = .POST,
            .path = "/auth-upload/:id",
            .before_body = mox.middleware.bearerGuard(verifyUpload),
            .handler = uploadDone,
            .on_body = uploadBody,
            .body_stream_init = uploadInit,
            .body_stream_deinit = uploadDeinit,
        },
        .{
            .method = .POST,
            .path = "/upload/:id",
            .handler = uploadDone,
            .on_body = uploadBody,
            .body_stream_init = uploadInit,
            .body_stream_deinit = uploadDeinit,
        },
        .{
            .method = .POST,
            .path = "/multipart/:id",
            .handler = uploadDone,
            .on_body = uploadBody,
            .body_stream_init = uploadInit,
            .body_stream_deinit = uploadDeinit,
        },
        .{
            .method = .POST,
            .path = "/abort/:id",
            .handler = uploadDone,
            .on_body = uploadBody,
            .body_stream_init = uploadInit,
            .body_stream_deinit = uploadDeinit,
        },
        .{ .method = .GET, .path = "/large", .handler = large },
        .{ .method = .GET, .path = "/file", .handler = disk },
        .{ .method = .GET, .path = "/stream", .handler = stream },
        .{ .method = .GET, .path = "/stream-closed", .handler = streamClosed },
        .{ .method = .GET, .path = "/stream-failure", .handler = FailedStream.handle },
        .{ .method = .GET, .path = "/failed-closes", .handler = FailedStream.status },
        .{ .method = .GET, .path = "/events", .handler = sse },
        .{ .method = .GET, .path = "/events-delayed", .handler = delayedSse },
        .{ .method = .GET, .path = "/ws-closes", .handler = websocketCloseCount },
        .{ .method = .GET, .path = "/ws", .handler = websocket },
        .{ .method = .GET, .path = "/ws-worker", .handler = websocketBlocking },
        .{ .method = .POST, .path = "/shutdown", .handler = shutdown },
        mox.router.proxyRoute(.POST, "/proxy", .{
            .address = mox.io.Address.loopback(upstream_port),
            .timeout_ms = 3000,
        }),
    };
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(0),
        .routes = &routes,
        .ready = ready,
        .metrics = if (soak) &metrics else null,
        .control = &app.server.control,
        .application_state = &app.server,
        .error_handler = uploadError,
        .blocking_handlers = app.server.blocking,
        .executor = .{ .threads = 2 },
        .shutdown_timeout_ms = 250,
        .request_timeout_ms = 10_000,
        .idle_timeout_ms = 10_000,
        .max_connections = 32,
        .max_inflight_requests = 8,
    });
    if (app.server.control.getState() != .stopped) return error.ServerDidNotStop;
    // The client leaves this upload unfinished while the server drains. A final
    // body callback or handler would incorrectly commit a truncated upload.
    const interrupted = &app.uploads[29];
    if (interrupted.initialized.load(.acquire) != 1 or
        interrupted.deinitialized.load(.acquire) != 1 or
        interrupted.finals.load(.acquire) != 0 or interrupted.handlers.load(.acquire) != 0)
    {
        return error.InvalidShutdownUploadLifecycle;
    }
    if (soak) {
        const final = mox.observability.getMetrics(&metrics);
        if (final.active_conns != 0 or final.active_requests != 0 or
            final.total_requests != final.completed_requests + final.aborted_requests)
        {
            return error.UnretiredHttpResources;
        }
    }
    mox.io.console.write("STOPPED\n");
}
