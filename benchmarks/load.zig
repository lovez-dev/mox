//! zig build bench-load -- [connections] [duration-ms]
//! Defaults: 16 connections for 2000 ms. Port 0 selects a free loopback port.
//! One request per connection; the measurement window includes connection setup.
//! Requests and latency include valid responses observed complete in [start, stop).
//! Later completions are reported as drained; in-flight I/O expires within 10 s of stop.

const std = @import("std");
const mox = @import("mox");
const io = mox.io;

const max_connections = 128;
const request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n";
const expected_body = "Hello, Mox!\n";
const io_timeout_ns = 10 * std.time.ns_per_s;

fn hello(_: *mox.server.Context) !mox.response.Response {
    return .{ .body = expected_body };
}

const routes = [_]mox.router.Route{
    mox.router.route(.GET, "/", hello),
};

const Server = struct {
    control: mox.server.ServerControl = .{},
    ready: std.atomic.Value(u16) = .init(0),
    done: std.atomic.Value(bool) = .init(false),

    // Config.ready runs on the serving thread and takes no user context.
    threadlocal var current: *Server = undefined;

    fn onReady(address: io.Address) void {
        current.ready.store(address.ip.port, .release);
    }

    fn run(self: *Server, config: mox.server.Config) void {
        current = self;
        defer self.done.store(true, .release);
        mox.server.serve(config) catch {};
    }
};

fn waitForPort(server: *Server) ?u16 {
    const deadline = std.math.add(u64, io.time.now(), io_timeout_ns) catch return null;
    while (io.time.now() < deadline) {
        const port = server.ready.load(.acquire);
        if (port != 0) return port;
        if (server.done.load(.acquire)) return null;
        io.time.sleepMs(1);
    }
    return null;
}

const ConnState = enum { idle, sending, receiving, closing, closed };

const Conn = struct {
    handle: io.Handle = undefined,
    state: ConnState = .idle,
    sent_at: u64 = 0,
    deadline: u64 = 0,
    buffer: [4096]u8 = undefined,
    used: usize = 0,
};

fn submit(tag: usize, deadline: u64) io.SubmitOptions {
    return .{ .tag = tag, .deadline = deadline };
}

fn closeConn(loop: *io.Loop, conn: *Conn, tag: usize) void {
    conn.state = .closing;
    loop.close(conn.handle, .{ .tag = tag }) catch |err| std.process.fatal(
        "invalid close: {t}",
        .{err},
    );
}

const ResponseState = enum { incomplete, complete };

/// Validate exactly one fixed-body response; no pipelining or alternate framing is supported.
fn responseState(response: []const u8) error{InvalidResponse}!ResponseState {
    const head_end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return .incomplete;
    var lines = std.mem.splitSequence(u8, response[0..head_end], "\r\n");
    const status = lines.next() orelse return error.InvalidResponse;
    if (!std.mem.eql(u8, status, "HTTP/1.1 200 OK")) return error.InvalidResponse;

    var content_length: ?usize = null;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidResponse;
        const name = line[0..colon];
        if (name.len == 0) return error.InvalidResponse;
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and
                std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) == null)
            {
                return error.InvalidResponse;
            }
        }
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        for (value) |byte| {
            if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return error.InvalidResponse;
        }
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) return error.InvalidResponse;
        if (!std.ascii.eqlIgnoreCase(name, "content-length")) continue;
        if (content_length != null or value.len == 0) return error.InvalidResponse;
        for (value) |byte| {
            if (!std.ascii.isDigit(byte)) return error.InvalidResponse;
        }
        content_length = std.fmt.parseInt(usize, value, 10) catch return error.InvalidResponse;
    }
    if ((content_length orelse return error.InvalidResponse) != expected_body.len) {
        return error.InvalidResponse;
    }

    const body = response[head_end + 4 ..];
    if (body.len > expected_body.len) return error.InvalidResponse;
    if (!std.mem.eql(u8, body, expected_body[0..body.len])) return error.InvalidResponse;
    return if (body.len == expected_body.len) .complete else .incomplete;
}

fn durationNs(duration_ms: u64) !u64 {
    if (duration_ms == 0) return error.InvalidDuration;
    return std.math.mul(u64, duration_ms, std.time.ns_per_ms) catch error.InvalidDuration;
}

const Window = struct {
    start_ns: u64,
    stop_ns: u64,
    drain_ns: u64,

    fn init(start_ns: u64, duration_ns: u64) !Window {
        const stop_ns = std.math.add(u64, start_ns, duration_ns) catch
            return error.DeadlineOverflow;
        const drain_ns = std.math.add(u64, stop_ns, io_timeout_ns) catch
            return error.DeadlineOverflow;
        return .{ .start_ns = start_ns, .stop_ns = stop_ns, .drain_ns = drain_ns };
    }

    fn requestDeadline(self: Window, sent_at: u64) !u64 {
        const deadline = std.math.add(u64, sent_at, io_timeout_ns) catch
            return error.DeadlineOverflow;
        return @min(deadline, self.drain_ns);
    }
};

const Measurements = struct {
    completed: u64 = 0,
    drained: u64 = 0,
    latency_sum_ns: u128 = 0,

    fn record(self: *Measurements, window: Window, sent_at: u64, completed_at: u64) void {
        if (completed_at >= window.start_ns and completed_at < window.stop_ns) {
            self.completed += 1;
            self.latency_sum_ns += completed_at -| sent_at;
        } else {
            self.drained += 1;
        }
    }
};

fn sendRequest(loop: *io.Loop, conn: *Conn, tag: usize, window: Window) !void {
    const sent_at = io.time.now();
    if (sent_at >= window.stop_ns) {
        closeConn(loop, conn, tag);
        return;
    }
    // One absolute deadline bounds the send and every fragmented receive of this request.
    conn.deadline = try window.requestDeadline(sent_at);
    conn.sent_at = sent_at;
    conn.used = 0;
    conn.state = .sending;
    _ = try loop.sendAll(conn.handle, request, submit(tag, conn.deadline));
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const connections = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 16;
    const duration_ms = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 2000;
    if (args.len > 3 or connections == 0 or connections > max_connections or duration_ms == 0) {
        std.process.fatal("usage: bench-load [connections 1..128] [duration-ms > 0]", .{});
    }

    const duration_ns = try durationNs(duration_ms);
    var server: Server = .{};
    const config = mox.server.Config{
        .gpa = std.heap.page_allocator,
        .address = io.Address.loopback(0),
        .routes = &routes,
        .max_connections = connections + 4,
        .executor = .disabled,
        .control = &server.control,
        .ready = Server.onReady,
        .shutdown_timeout_ms = 500,
    };
    const thread = try std.Thread.spawn(.{}, Server.run, .{ &server, config });
    defer {
        server.control.shutdown();
        thread.join();
    }
    const port = waitForPort(&server) orelse return error.ServerNotReady;

    var loop: io.Loop = undefined;
    try loop.init(std.heap.page_allocator, .{
        .resources = @intCast(connections + 8),
        .operations = @intCast(connections + 4),
        .events = @intCast(connections + 4),
    });
    defer loop.deinit() catch |err| std.process.fatal("deinit failed: {t}", .{err});

    const address = io.Address.loopback(port);
    // Validate all absolute deadlines before submitting any I/O.
    const window = try Window.init(io.time.now(), duration_ns);
    const dial_deadline = try window.requestDeadline(window.start_ns);
    var conns: [max_connections]Conn = undefined;
    var failure: ?anyerror = null;
    for (conns[0..connections], 0..) |*conn, index| {
        conn.* = .{};
        _ = loop.dial(address, submit(index, dial_deadline)) catch |err| {
            failure = err;
            break;
        };
    }

    var events: [max_connections + 4]io.Completion = undefined;
    var measurements: Measurements = .{};
    var errors: u64 = 0;

    while (loop.stats().resources != 0) {
        const batch = loop.poll(&events, .forever) catch |err|
            std.process.fatal("poll failed with outstanding I/O: {t}", .{err});
        for (batch) |event| {
            const conn = &conns[event.tag];
            switch (event.result) {
                .dial => {
                    const stream = event.ownedHandle();
                    event.check() catch |err| {
                        errors += 1;
                        failure = failure orelse err;
                        if (stream) |handle| {
                            conn.handle = handle;
                            closeConn(&loop, conn, event.tag);
                        } else {
                            conn.state = .closed;
                        }
                        continue;
                    };
                    conn.handle = stream.?;
                    if (failure != null or io.time.now() >= window.stop_ns) {
                        closeConn(&loop, conn, event.tag);
                        continue;
                    }
                    sendRequest(&loop, conn, event.tag, window) catch |err| {
                        errors += 1;
                        failure = failure orelse err;
                        closeConn(&loop, conn, event.tag);
                    };
                },
                .send, .recv => {
                    if (conn.state == .closing or conn.state == .closed) continue;
                    event.check() catch |err| {
                        errors += 1;
                        failure = failure orelse err;
                        closeConn(&loop, conn, event.tag);
                        continue;
                    };
                    if (event.result == .send) {
                        conn.state = .receiving;
                        conn.used = 0;
                        _ = loop.recv(
                            conn.handle,
                            &conn.buffer,
                            submit(event.tag, conn.deadline),
                        ) catch |err| {
                            errors += 1;
                            failure = failure orelse err;
                            closeConn(&loop, conn, event.tag);
                        };
                        continue;
                    }
                    if (event.bytes == 0) {
                        errors += 1;
                        failure = failure orelse error.UnexpectedEof;
                        closeConn(&loop, conn, event.tag);
                        continue;
                    }
                    conn.used += event.bytes;
                    const response_state = responseState(conn.buffer[0..conn.used]) catch |err| {
                        errors += 1;
                        failure = failure orelse err;
                        closeConn(&loop, conn, event.tag);
                        continue;
                    };
                    if (response_state == .incomplete) {
                        if (conn.used == conn.buffer.len) {
                            errors += 1;
                            failure = failure orelse error.ResponseTooLarge;
                            closeConn(&loop, conn, event.tag);
                            continue;
                        }
                        _ = loop.recv(
                            conn.handle,
                            conn.buffer[conn.used..],
                            submit(event.tag, conn.deadline),
                        ) catch |err| {
                            errors += 1;
                            failure = failure orelse err;
                            closeConn(&loop, conn, event.tag);
                        };
                        continue;
                    }
                    // Client completion is observed when the full response has passed validation.
                    const completed_at = io.time.now();
                    measurements.record(window, conn.sent_at, completed_at);
                    if (failure != null or completed_at >= window.stop_ns) {
                        closeConn(&loop, conn, event.tag);
                        continue;
                    }
                    sendRequest(&loop, conn, event.tag, window) catch |err| {
                        errors += 1;
                        failure = failure orelse err;
                        closeConn(&loop, conn, event.tag);
                    };
                },
                .close => conn.state = .closed,
                else => unreachable,
            }
        }
    }

    if (failure) |err| {
        std.debug.print(
            "mox load failed: {t} ({d} completed, {d} errors)\n",
            .{ err, measurements.completed, errors },
        );
        return err;
    }
    const elapsed_ns = window.stop_ns - window.start_ns;
    const seconds = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    const rate = @as(f64, @floatFromInt(measurements.completed)) / seconds;
    const mean_ms = if (measurements.completed == 0)
        0
    else
        @as(f64, @floatFromInt(measurements.latency_sum_ns)) /
            @as(f64, @floatFromInt(measurements.completed)) /
            std.time.ns_per_ms;
    std.debug.print(
        "mox HTTP loopback load\n" ++
            "  Connections  {d}\n" ++
            "  Window       {d:.3} s (includes connection setup)\n" ++
            "  Requests     {d} (completed within window)\n" ++
            "  Drained      {d} (completed after window)\n" ++
            "  Throughput   {d:.1} req/s\n" ++
            "  Mean latency {d:.3} ms\n",
        .{ connections, seconds, measurements.completed, measurements.drained, rate, mean_ms },
    );
}

test "load validates fragmented successful responses" {
    const response = "HTTP/1.1 200 OK\r\nContent-Length: 12\r\n\r\nHello, Mox!\n";
    for (0..response.len) |used| {
        try std.testing.expectEqual(.incomplete, try responseState(response[0..used]));
    }
    try std.testing.expectEqual(.complete, try responseState(response));
    try std.testing.expectEqual(.complete, try responseState(
        "HTTP/1.1 200 OK\r\ncOnTeNt-LeNgTh: \t12 \t\r\nX-Test: yes\r\n\r\nHello, Mox!\n",
    ));
}

test "load rejects incorrect status and ambiguous or invalid framing" {
    const invalid = [_][]const u8{
        "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 12\r\n\r\nHello, Mox!\n",
        "HTTP/1.1 204 No Content\r\n\r\n",
        "HTTP/1.1 200 OK\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: invalid\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 18446744073709551616\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: +12\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 12\r\nContent-Length: 12\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 12\r\nTransfer-Encoding: chunked\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 12\r\nInvalid header\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length : 12\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 12\r\nX-Test: bad\x00value\r\n\r\n",
    };
    for (invalid) |response| {
        try std.testing.expectError(error.InvalidResponse, responseState(response));
    }
}

test "load rejects incorrect body bytes and trailing responses" {
    const head = "HTTP/1.1 200 OK\r\nContent-Length: 12\r\n\r\n";
    const invalid = [_][]const u8{
        head ++ "x",
        head ++ "Hello, Mox?\n",
        head ++ "Hello, Mox!\nextra",
        head ++ "Hello, Mox!\n" ++ head ++ "Hello, Mox!\n",
    };
    for (invalid) |response| {
        try std.testing.expectError(error.InvalidResponse, responseState(response));
    }
}

test "load checks duration conversion and absolute deadline limits" {
    const maximum = std.math.maxInt(u64);
    const maximum_ms = maximum / std.time.ns_per_ms;
    try std.testing.expectEqual(maximum_ms * std.time.ns_per_ms, try durationNs(maximum_ms));
    try std.testing.expectError(error.InvalidDuration, durationNs(0));
    try std.testing.expectError(error.InvalidDuration, durationNs(maximum_ms + 1));
    try std.testing.expectError(error.DeadlineOverflow, Window.init(maximum, 1));
    try std.testing.expectError(error.DeadlineOverflow, Window.init(maximum - io_timeout_ns, 1));

    const window = try Window.init(maximum - io_timeout_ns - 1, 1);
    try std.testing.expectEqual(maximum, window.drain_ns);
    try std.testing.expectError(error.DeadlineOverflow, window.requestDeadline(maximum));
}

test "load request deadlines renew beyond ten seconds and bound fragmented I/O" {
    const window = try Window.init(100, 20 * std.time.ns_per_s);
    const dial_deadline = try window.requestDeadline(window.start_ns);
    const sent_at = window.start_ns + 11 * std.time.ns_per_s;
    const request_deadline = try window.requestDeadline(sent_at);

    try std.testing.expect(request_deadline > dial_deadline);
    try std.testing.expectEqual(sent_at + io_timeout_ns, request_deadline);
    try std.testing.expectEqual(
        window.drain_ns - 1,
        try window.requestDeadline(window.stop_ns - 1),
    );
}

test "load counts only client completions within the fixed measurement window" {
    const window = try Window.init(100, 50);
    var measurements: Measurements = .{};
    measurements.record(window, 100, 100);
    measurements.record(window, 100, 149);
    measurements.record(window, 100, 150);
    measurements.record(window, 100, 151);

    try std.testing.expectEqual(2, measurements.completed);
    try std.testing.expectEqual(2, measurements.drained);
    try std.testing.expectEqual(49, measurements.latency_sum_ns);
}
