//! Real-network regression fixture. Run through smoke.py to own its upstream and lifetime.

const std = @import("std");
const mox = @import("mox");

const State = struct {
    control: mox.server.ServerControl = .{},
    static_path: []const u8,
    loop_thread_id: u64,
};

fn state(ctx: *mox.server.Context) *State {
    return @ptrCast(@alignCast(ctx.application_state.?));
}

fn index(ctx: *mox.server.Context) !mox.response.Response {
    // This assertion turns blocking_handlers into an observed behavior, rather than
    // merely exercising the same handlers with a different configuration value.
    if (mox.io.sync.Thread.currentId() == state(ctx).loop_thread_id) {
        return error.HandlerRanOnLoopThread;
    }
    return .{ .body = "hello from io-core\n" };
}

fn echo(ctx: *mox.server.Context) !mox.response.Response {
    return .{ .body = ctx.body, .content_type = "application/octet-stream" };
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

fn sse(_: *mox.server.Context) !mox.response.Response {
    return mox.response.Response.sse(events);
}

fn wsEcho(conn: mox.websocket.Connection, message: mox.websocket.Message) void {
    switch (message.opcode) {
        .text => conn.sendText(message.data) catch conn.close(),
        .binary => conn.sendBinary(message.data) catch conn.close(),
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
    if (args.len != 3) return error.ExpectedUpstreamPortAndStaticFilePath;
    const upstream_port = try std.fmt.parseInt(u16, args[1], 10);
    var app: Application = .{ .server = .{
        .static_path = args[2],
        .loop_thread_id = mox.io.sync.Thread.currentId(),
    } };
    const routes = [_]mox.router.Route{
        .{ .method = .GET, .path = "/", .handler = index },
        .{ .method = .POST, .path = "/echo", .handler = echo },
        .{ .method = .GET, .path = "/large", .handler = large },
        .{ .method = .GET, .path = "/file", .handler = disk },
        .{ .method = .GET, .path = "/stream", .handler = stream },
        .{ .method = .GET, .path = "/stream-closed", .handler = streamClosed },
        .{ .method = .GET, .path = "/events", .handler = sse },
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
        .control = &app.server.control,
        .application_state = &app.server,
        .blocking_handlers = true,
        .executor = .{ .threads = 2 },
        .shutdown_timeout_ms = 250,
        .request_timeout_ms = 10_000,
        .idle_timeout_ms = 10_000,
        .max_connections = 32,
    });
    if (app.server.control.getState() != .stopped) return error.ServerDidNotStop;
    mox.io.console.write("STOPPED\n");
}
