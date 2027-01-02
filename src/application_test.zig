//! Compile and exercise application contracts through the same import as downstream users.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const mox = @import("mox");

const App = struct {
    token: []const u8,
    guard_thread: ?std.Thread.Id = null,
    handler_thread: ?std.Thread.Id = null,

    fn verify(ctx: *mox.server.Context, token: []const u8) !bool {
        const app = try ctx.state(App);
        app.guard_thread = std.Thread.getCurrentId();
        return std.mem.eql(u8, app.token, token);
    }

    fn update(ctx: *mox.server.Context) !mox.response.Response {
        const app = try ctx.state(App);
        app.handler_thread = std.Thread.getCurrentId();
        const input = try ctx.json(struct { n: u32 });
        defer input.deinit();
        const label = try std.fmt.allocPrint(ctx.gpa, "{s} {s} {d}", .{
            try ctx.requireParam("id"),
            (try ctx.queryDecoded("name")) orelse return error.MissingName,
            input.value.n,
        });
        return mox.response.Response.json(ctx.gpa, .{ .label = label });
    }

    fn websocket(_: *mox.server.Context) !mox.response.Response {
        var response = mox.response.Response.upgrade(echo);
        response.headers = &.{
            .{ .name = "Sec-WebSocket-Protocol", .value = "chat" },
            .{ .name = "X-Request-Id", .value = "example" },
        };
        return response;
    }

    fn echo(conn: mox.websocket.Connection, message: mox.websocket.Message) void {
        if (message.opcode == .text) conn.sendText(message.data) catch conn.close();
    }

    const routes = mox.router.group("/api", &.{
        .{
            .method = .POST,
            .path = "/items/:id",
            .before_body = mox.middleware.bearerGuard(verify),
            .handler = mox.middleware.compose(.{mox.middleware.bodyLimit(7)}, update),
        },
        mox.router.route(.GET, "/ws", websocket),
    });
};

const update_request = "POST /api/items/42?name=A+B HTTP/1.1\r\nHost: localhost\r\n" ++
    "Authorization: Bearer example\r\nContent-Type: application/json\r\n" ++
    "Content-Length: 7\r\n\r\n{\"n\":2}";
const update_body = "{\"label\":\"42 A B 2\"}";

test "an application can dispatch a guarded JSON route through the public modules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var app: App = .{ .token = "example" };
    const config = (mox.server.Config{
        .gpa = testing.allocator,
        .address = mox.io.Address.loopback(0),
        .routes = App.routes,
    }).withState(&app);
    var router = try mox.router.Router.init(config.gpa, config.routes);
    defer router.deinit();
    const request: mox.http.Request = mox.http.parse(update_request).request;
    var params: mox.router.Params = .{};
    const entry = router.matchEntry(request.method, request.path, &params).?;
    var ctx: mox.server.Context = .{
        .gpa = arena.allocator(),
        .request = &request,
        .params = &params,
    };
    try testing.expectError(error.MissingApplicationState, ctx.state(App));
    ctx.application_state = config.application_state;
    try testing.expectError(error.InvalidApplicationState, ctx.state(App));
    ctx.state_type = config.state_type;
    const OtherApp = struct {
        token: []const u8,
        guard_thread: ?std.Thread.Id,
        handler_thread: ?std.Thread.Id,
    };
    try testing.expectError(error.InvalidApplicationState, ctx.state(OtherApp));
    try testing.expectEqual(&app, try ctx.state(App));

    const guard: mox.router.BeforeBody = entry.before_body.?;
    try testing.expect(try guard(&ctx) == null);
    ctx.body = request.body;
    const handler: mox.server.Handler = entry.handler;
    const response = try handler(&ctx);
    try testing.expectEqual(.ok, response.status);
    try testing.expectEqualStrings(update_body, response.body);

    ctx.body = "{\"n\":12}";
    try testing.expectEqual(.payload_too_large, (try handler(&ctx)).status);
    ctx.body = "";
    app.token = "changed";
    try testing.expectEqual(.unauthorized, (try guard(&ctx)).?.status);
}

test "a multipart field can be rendered as escaped HTML" {
    const boundary = mox.multipart.extractBoundary("multipart/form-data; boundary=abc").?;
    var fields: [1]mox.multipart.Part = undefined;
    const count = try mox.multipart.parse(
        "--abc\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\n<item>\r\n--abc--\r\n",
        boundary,
        &fields,
    );
    try testing.expectEqual(@as(usize, 1), count);
    const Page = mox.template.Template("<p>{{ title }}</p>", struct { title: []const u8 });
    var buffer: [64]u8 = undefined;
    const html = try Page.renderInto(&buffer, .{ .title = fields[0].data }, .{});
    try testing.expectEqualStrings("<p>&lt;item&gt;</p>", html);
}

test "an SSE response retains the application callback" {
    const events: mox.sse.Handler = struct {
        fn ready(writer: mox.sse.Writer) bool {
            writer.send("ready", "ok");
            return false;
        }
    }.ready;
    try testing.expect(mox.response.Response.sse(events).sse_handler.? == events);
}

const Server = struct {
    backend: mox.io.Backend,
    control: mox.server.ServerControl = .{},
    metrics: mox.observability.Collector = .{},
    app: App = .{ .token = "example" },
    port: std.atomic.Value(u16) = .init(0),
    failure: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    // Config.ready runs on the serving thread and takes no user context.
    threadlocal var current: *Server = undefined;

    fn ready(address: mox.io.Address) void {
        current.port.store(address.ip.port, .release);
    }

    fn makeConfig(self: *Server, routes: []const mox.router.Route) mox.server.Config {
        return .{
            .gpa = testing.allocator,
            .backend = self.backend,
            .address = mox.io.Address.loopback(0),
            .max_connections = 1,
            .routes = routes,
            .metrics = &self.metrics,
            .executor = .disabled,
            .control = &self.control,
            .ready = Server.ready,
            .shutdown_timeout_ms = 1000,
        };
    }

    fn run(self: *Server, config: mox.server.Config) void {
        current = self;
        defer self.done.store(true, .release);
        mox.server.serve(config) catch |err| {
            self.failure = err;
        };
    }

    fn waitForExit(self: *Server) bool {
        const deadline = mox.io.time.now() + 5 * std.time.ns_per_s;
        while (!self.done.load(.acquire)) {
            if (mox.io.time.now() >= deadline) return false;
            mox.io.time.sleepMs(1);
        }
        return true;
    }

    fn stop(self: *Server, thread: std.Thread) !void {
        self.control.shutdown();
        const graceful = self.waitForExit();
        if (!graceful) {
            // A live thread still owns stack references. Never detach and return.
            self.control.close();
            if (!self.waitForExit()) @panic("server did not stop after close");
        }
        thread.join();
        if (self.failure) |err| return err;
        if (!graceful) return error.ShutdownTimeout;
    }

    fn waitForAddress(self: *Server, deadline: u64) !mox.io.Address {
        while (self.port.load(.acquire) == 0) {
            if (self.control.getState() == .stopped) return error.ServerStopped;
            if (mox.io.time.now() >= deadline) return error.StartupTimeout;
            mox.io.time.sleepMs(1);
        }
        try testing.expectEqual(.running, self.control.getState());
        return mox.io.Address.loopback(self.port.load(.acquire));
    }
};

fn next(loop: *mox.io.Loop, deadline: u64) !mox.io.Completion {
    var output: [1]mox.io.Completion = undefined;
    while (loop.now() < deadline) {
        const batch = try loop.poll(&output, .{ .until = deadline });
        if (batch.len != 0) return batch[0];
    }
    return error.TestTimedOut;
}

fn close(loop: *mox.io.Loop, stream: mox.io.Handle) !void {
    try loop.close(stream, .{});
    const deadline = loop.now() + 5 * std.time.ns_per_s;
    while (true) {
        const result = try next(loop, deadline);
        if (result.kind() == .close) return result.check();
    }
}

const Client = struct {
    loop: *mox.io.Loop,
    stream: mox.io.Handle,
    deadline: u64,
    buffer: [2048]u8 = undefined,

    fn init(loop: *mox.io.Loop, server: *Server) !Client {
        try loop.init(testing.allocator, .{
            .backend = server.backend,
            .operations = 4,
            .resources = 2,
            .events = 4,
        });
        errdefer loop.deinit() catch unreachable;
        if (server.backend == .auto) {
            try testing.expect(loop.backend() != .auto);
        } else {
            try testing.expectEqual(server.backend, loop.backend());
        }
        const deadline = loop.now() + 10 * std.time.ns_per_s;
        const address = try server.waitForAddress(deadline);
        _ = try loop.dial(address, .{ .deadline = deadline });
        const connected = try next(loop, deadline);
        try connected.check();
        const stream = try connected.acquired();
        errdefer close(loop, stream) catch unreachable;
        return .{ .loop = loop, .stream = stream, .deadline = deadline };
    }

    fn deinit(self: *Client) void {
        close(self.loop, self.stream) catch unreachable;
        self.loop.deinit() catch unreachable;
    }

    fn send(self: *Client, request: []const u8) !void {
        _ = try self.loop.sendAll(self.stream, request, .{ .deadline = self.deadline });
        try (try next(self.loop, self.deadline)).requireBytes(request.len);
    }

    // Read a full HTTP message or an exact-size WebSocket frame across TCP fragments.
    fn exchange(self: *Client, request: []const u8, frame_size: ?usize) ![]const u8 {
        try self.send(request);
        const options: mox.io.SubmitOptions = .{ .deadline = self.deadline };
        var used: usize = 0;
        while (used < self.buffer.len) {
            _ = try self.loop.recv(self.stream, self.buffer[used..], options);
            const result = try next(self.loop, self.deadline);
            try result.check();
            if (result.bytes == 0) return error.UnexpectedEof;
            used += result.bytes;
            const response = self.buffer[0..used];
            if (frame_size) |size| {
                if (used >= size) return response;
            } else if (std.mem.indexOf(u8, response, "\r\n\r\n")) |end| {
                const head = try std.http.Client.Response.Head.parse(response[0 .. end + 4]);
                if (used - head.bytes.len >= (head.content_length orelse 0)) return response;
            }
        }
        return error.ResponseTooLarge;
    }
};

fn expectHeader(bytes: []const u8, name: []const u8, value: []const u8) !void {
    var headers = std.http.HeaderIterator.init(bytes);
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) {
            return testing.expectEqualStrings(value, header.value);
        }
    }
    std.debug.print("Missing {s} header in {s}\n", .{ name, bytes });
    return error.MissingHeader;
}

fn expectUpdateResponse(response: []const u8) !void {
    try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 "));
    const body_start = std.mem.indexOf(u8, response, "\r\n\r\n").? + 4;
    try expectHeader(response[0..body_start], "content-type", "application/json; charset=utf-8");
    try testing.expectEqualStrings(update_body, response[body_start..]);
}

fn exercise(server: *Server) !void {
    var loop: mox.io.Loop = undefined;
    var client = try Client.init(&loop, server);
    defer client.deinit();

    try expectUpdateResponse(try client.exchange(update_request, null));

    const upgrade = try client.exchange(
        "GET /api/ws HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\n" ++
            "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "Sec-WebSocket-Protocol: chat\r\n\r\n",
        null,
    );
    try testing.expect(std.mem.startsWith(u8, upgrade, "HTTP/1.1 101 "));
    try expectHeader(upgrade, "Sec-WebSocket-Accept", "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
    try expectHeader(upgrade, "Sec-WebSocket-Protocol", "chat");
    try expectHeader(upgrade, "X-Request-Id", "example");

    // Masked text "hi" followed by a normal close (1000). Server frames are unmasked.
    const echo = try client.exchange("\x81\x82\x01\x02\x03\x04ik", 4);
    try testing.expectEqualStrings("\x81\x02hi", echo);
    const reply = try client.exchange("\x88\x82\x04\x03\x02\x01\x07\xeb", 4);
    try testing.expectEqualStrings("\x88\x02\x03\xe8", reply);
    _ = try loop.recv(client.stream, &client.buffer, .{ .deadline = client.deadline });
    const eof = try next(&loop, client.deadline);
    try eof.check();
    try testing.expectEqual(.eof, eof.status);
}

test "HTTP keepalive, WebSocket echo and graceful shutdown in both handler modes" {
    try testHandlerModes(.auto);
    if (builtin.os.tag == .linux) try testHandlerModes(.epoll);
}

fn testHandlerModes(backend: mox.io.Backend) !void {
    for ([_]bool{ false, true }) |blocking| {
        var server: Server = .{ .backend = backend };
        var config = server.makeConfig(App.routes).withState(&server.app);
        config.blocking_handlers = blocking;
        if (blocking) config.executor = .{ .threads = 1 };
        try testing.expectEqual(.idle, server.control.getState());
        const thread = try std.Thread.spawn(.{}, Server.run, .{ &server, config });
        const result = exercise(&server);
        try server.stop(thread);
        try result;
        try testing.expectEqual(.stopped, server.control.getState());
        try testing.expectError(error.ControlAlreadyUsed, mox.server.serve(config));

        const guard_thread = server.app.guard_thread orelse return error.GuardNotCalled;
        const handler_thread = server.app.handler_thread orelse return error.HandlerNotCalled;
        try testing.expectEqual(blocking, guard_thread != handler_thread);

        const metrics = mox.observability.getMetrics(&server.metrics);
        try testing.expectEqual(2, metrics.completed_requests);
        try testing.expectEqual(0, metrics.aborted_requests);
        try testing.expectEqual(0, metrics.active_requests);
        try testing.expectEqual(0, metrics.active_conns);
        try testing.expectEqual(1, metrics.responses_1xx);
        try testing.expectEqual(1, metrics.responses_2xx);
    }
}

const Upload = struct {
    bytes: [6]u8 = undefined,
    used: usize = 0,
    finished: bool = false,
    first_part: std.atomic.Value(bool) = .init(false),

    fn consume(ctx: *mox.server.Context, _: ?*anyopaque, chunk: []const u8, final: bool) !void {
        const upload = try ctx.state(Upload);
        if (upload.finished or chunk.len > upload.bytes.len - upload.used) {
            return error.UnexpectedUploadData;
        }
        @memcpy(upload.bytes[upload.used..][0..chunk.len], chunk);
        upload.used += chunk.len;
        upload.finished = final;
        if (upload.used == 3 and !final) upload.first_part.store(true, .release);
    }

    fn respond(ctx: *mox.server.Context) !mox.response.Response {
        const upload = try ctx.state(Upload);
        if (!upload.finished or ctx.body.len != 0) return error.InvalidUploadState;
        return .{ .body = upload.bytes[0..upload.used] };
    }
};

fn exerciseUploadAndProxy(server: *Server, upload: *Upload) !void {
    var loop: mox.io.Loop = undefined;
    var client = try Client.init(&loop, server);
    defer client.deinit();

    // Hold back the rest of the body until the consumer observes the first part.
    try client.send("POST /upload HTTP/1.1\r\nHost: localhost\r\n" ++
        "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n");
    while (!upload.first_part.load(.acquire)) {
        if (loop.now() >= client.deadline) return error.UploadNotStreamed;
        mox.io.time.sleepMs(1);
    }
    const response = try client.exchange("3\r\ndef\r\n0\r\n\r\n", null);
    try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 "));
    try testing.expect(std.mem.endsWith(u8, response, "\r\n\r\nabcdef"));

    // The upstream requires the bearer token, route parameter, query and JSON body.
    const proxied = try client.exchange(update_request, null);
    try expectUpdateResponse(proxied);
    try expectHeader(proxied, "Connection", "close");
}

fn runGateway(upstream: *Server) !void {
    const address = try upstream.waitForAddress(mox.io.time.now() + 10 * std.time.ns_per_s);
    const routes = [_]mox.router.Route{
        .{
            .method = .POST,
            .path = "/upload",
            .on_body = Upload.consume,
            .handler = Upload.respond,
        },
        mox.router.proxyRoute(.POST, "/api/items/:id", .{ .address = address }),
    };
    var upload: Upload = .{};
    var gateway: Server = .{ .backend = upstream.backend };
    const config = gateway.makeConfig(&routes).withState(&upload);
    const thread = try std.Thread.spawn(.{}, Server.run, .{ &gateway, config });
    const result = exerciseUploadAndProxy(&gateway, &upload);
    try gateway.stop(thread);
    try result;
}

test "a streamed upload and a proxied POST on separate routes share one TCP connection" {
    try testUploadAndProxy(.auto);
    if (builtin.os.tag == .linux) try testUploadAndProxy(.epoll);
}

fn testUploadAndProxy(backend: mox.io.Backend) !void {
    var upstream: Server = .{ .backend = backend };
    const config = upstream.makeConfig(App.routes).withState(&upstream.app);
    const thread = try std.Thread.spawn(.{}, Server.run, .{ &upstream, config });
    const result = runGateway(&upstream);
    try upstream.stop(thread);
    try result;

    const metrics = mox.observability.getMetrics(&upstream.metrics);
    try testing.expectEqual(1, metrics.completed_requests);
    try testing.expectEqual(0, metrics.aborted_requests);
}
