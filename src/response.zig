//! Response values, stream producers, and response construction helpers.

const std = @import("std");
const http = @import("http.zig");
const websocket = @import("websocket/types.zig");

const WsConn = websocket.WsConn;
const WsMessage = websocket.WsMessage;
const WsHandler = websocket.WsHandler;
const WsWorkHandler = websocket.WsWorkHandler;

/// Expose http.Header as mox.response.Header without exposing internal module boundaries.
pub const Header = http.Header;

/// Bounded streaming output window. Each callback can write at most capacity() bytes; it never
/// grows automatically.
pub const StreamWriter = struct {
    buffer: []u8,
    len: usize = 0,
    finished: bool = false,

    pub fn capacity(self: *const StreamWriter) usize {
        return self.buffer.len - self.len;
    }

    pub fn writeAll(
        self: *StreamWriter,
        bytes: []const u8,
    ) error{ NoSpaceLeft, StreamFinished }!void {
        if (self.finished) {
            return error.StreamFinished;
        }
        if (bytes.len > self.capacity()) {
            return error.NoSpaceLeft;
        }
        @memcpy(self.buffer[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    pub fn finish(self: *StreamWriter) void {
        self.finished = true;
    }
};

/// Demand-driven response producer: next runs only after the previous chunk is sent.
/// Callbacks run on the event loop and must return promptly without retaining writer.
/// Each call must produce data or finish. Failure closes the connection without a success
/// terminator.
///
/// `state` may use ctx.gpa and remains valid until close returns; close runs exactly once on the
/// loop thread.
pub const Stream = struct {
    pub const End = enum {
        /// The final chunk, or the headers for HEAD, was sent successfully.
        complete,
        /// The producer failed or the server could not prepare or queue the stream output.
        failed,
        /// Transport or request retirement interrupted delivery (for example, a disconnect,
        /// a deadline, or forced shutdown).
        cancelled,
    };

    state: *anyopaque,
    next: *const fn (*anyopaque, *StreamWriter) anyerror!void,
    close: ?*const fn (*anyopaque, End) void = null,
};

/// Handler result. body is borrowed and must remain valid until the response has been sent.
pub const Response = struct {
    status: std.http.Status = .ok,
    body: []const u8 = "",
    content_type: []const u8 = "text/plain; charset=utf-8",

    /// Additional borrowed response headers, valid throughout response transmission.
    headers: []const Header = &.{},

    /// HTTP/1.1 chunked output, taking precedence over file_path and body. HEAD does not call next.
    stream: ?Stream = null,

    /// Read the file in the worker pool and send its contents instead of body.
    /// Async open borrows the path through completion, including cancellation cleanup.
    /// Keep it valid until request cleanup; allocate dynamic paths with ctx.gpa,
    /// never on the handler's stack.
    file_path: []const u8 = "",

    /// WebSocket handler interpreted by the server runtime.
    ws_handler: ?WsHandler = null,

    /// Complete text/binary messages run on a worker and return one text frame.
    blocking_ws: ?WsWorkHandler = null,

    /// Application state kept valid until the upgraded connection retires.
    ws_state: ?*anyopaque = null,

    /// SSE handler interpreted by the server runtime.
    sse_handler: ?SseHandler = null,

    /// Return already serialized JSON bytes with content_type set to application/json.
    pub fn withJson(json_body: []const u8) Response {
        return .{
            .body = json_body,
            .content_type = "application/json; charset=utf-8",
        };
    }

    /// Serialize a typed value using caller-owned storage. With ctx.gpa the request
    /// arena retains the result through asynchronous transmission. Do not free early.
    pub fn json(gpa: std.mem.Allocator, value: anytype) !Response {
        return withJson(try std.json.Stringify.valueAlloc(gpa, value, .{}));
    }

    /// Build a redirect to a runtime URL. Header storage and its value use gpa;
    /// pass ctx.gpa so both outlive the handler and remain valid until transmission.
    pub fn redirectTo(
        gpa: std.mem.Allocator,
        url: []const u8,
        status: std.http.Status,
    ) !Response {
        const code = @backingInt(status);
        if (code < 300 or code > 399 or status == .not_modified or url.len == 0) {
            return error.InvalidRedirect;
        }
        for (url) |byte| {
            if (byte <= 0x20 or byte == 0x7f) return error.InvalidRedirect;
        }
        const headers = try gpa.alloc(Header, 1);
        errdefer gpa.free(headers);
        headers[0] = .{ .name = "location", .value = try gpa.dupe(u8, url) };
        return .{ .status = status, .headers = headers };
    }

    /// Redirect to a compile-time URL. The static header array outlives transmission.
    /// For a runtime URL, allocate both header storage and its value with ctx.gpa.
    /// Never return headers backed by a handler's stack array: they would dangle after return.
    pub fn redirect(comptime url: []const u8, status: std.http.Status) Response {
        // Keep the header array in static storage using an anonymous struct.
        const static_headers = struct {
            const h = [_]Header{.{ .name = "location", .value = url }};
        };
        return .{ .status = status, .headers = &static_headers.h };
    }

    /// Request a WebSocket upgrade. After the handshake, invoke ws_handler until the connection
    /// closes.
    pub fn upgrade(handler: WsHandler) Response {
        return .{ .ws_handler = handler };
    }

    /// Run complete data messages serially on workers; control frames stay on the loop.
    /// Returned text may reference message.data, state, or the supplied arena.
    pub fn upgradeBlocking(state: ?*anyopaque, handler: WsWorkHandler) Response {
        return .{ .ws_handler = ignoreWs, .blocking_ws = handler, .ws_state = state };
    }

    fn ignoreWs(_: WsConn, _: WsMessage) void {}

    /// Start an SSE stream. If the handler returns true, send completions or
    /// writer.setTick(ms) schedule subsequent invocations after the response headers.
    pub fn sse(handler: SseHandler) Response {
        return .{ .sse_handler = handler };
    }
};

/// Runtime-owned output handle, valid only during the current SseHandler call.
/// Do not retain or free it, or use it from another thread. The runtime owns the
/// connection and completes output and closure asynchronously after the callback.
pub const SseWriter = struct {
    ptr: *anyopaque,
    vtable: *const SseVtable,

    /// Copy an event into the pending output; input slices may be reused on return.
    /// An empty event name uses the default message event. This does not acknowledge
    /// transmission or delivery. Encoding/allocation failure or exceeding the 64 KiB
    /// pre-framing output budget closes the connection; this void API cannot report it.
    /// Calls after close are ignored. Call only from the current loop callback.
    pub fn send(self: SseWriter, event: []const u8, data: []const u8) void {
        self.vtable.send(self.ptr, event, data);
    }

    /// Set the automatic pump interval in milliseconds. When the handler returns true
    /// without sending data, this timer schedules another invocation. Defaults to 1000ms.
    /// Zero disables ticks. A silent callback then ends the stream even if it returns true.
    pub fn setTick(self: SseWriter, interval_ms: u32) void {
        self.vtable.set_tick(self.ptr, interval_ms);
    }

    /// Request a normal stream end after queued output has been sent. This does not
    /// wait for transmission, release the connection, or extend this handle's lifetime.
    pub fn close(self: SseWriter) void {
        self.vtable.close(self.ptr);
    }
};

pub const SseVtable = struct {
    send: *const fn (ptr: *anyopaque, event: []const u8, data: []const u8) void,
    set_tick: *const fn (ptr: *anyopaque, interval_ms: u32) void,
    close: *const fn (ptr: *anyopaque) void,
};

/// Return true to request another invocation, false to finish.
/// Runs on the event-loop thread and must return promptly. The writer must not
/// escape this call or cross threads. Returning false requests normal termination
/// after queued output; connection failure or cancellation may prevent delivery.
/// If writer.send() was called, its completion pumps the handler again. Otherwise
/// the next tick defaults to 1 s. With ticks disabled, returning silently ends the stream.
pub const SseHandler = *const fn (writer: SseWriter) bool;

/// RFC 9457 structured error response. body uses the supplied allocator.
/// When using ctx.gpa, the framework reclaims it with the request arena; do not free it early.
pub fn problem(
    gpa: std.mem.Allocator,
    status: std.http.Status,
    title: []const u8,
    detail: []const u8,
) !Response {
    // Quoted struct field names produce the required JSON keys, including the Zig keyword type.
    const pd = struct {
        type: []const u8,
        status: u16,
        title: []const u8,
        detail: []const u8,
    }{
        .type = "about:blank",
        .status = @backingInt(status),
        .title = title,
        .detail = detail,
    };

    const body = try std.json.Stringify.valueAlloc(gpa, pd, .{});
    return .{
        .status = status,
        .body = body,
        .content_type = "application/problem+json; charset=utf-8",
    };
}

// Cookie support.

/// Options for constructing a Set-Cookie header.
pub const CookieOptions = struct {
    /// Cookie path, defaulting to /. Empty omits the attribute.
    /// Only printable ASCII other than semicolon is accepted.
    path: []const u8 = "/",

    /// Set the HTTPS-only Secure flag.
    secure: bool = false,

    /// Set HttpOnly to prevent JavaScript access.
    http_only: bool = true,

    /// SameSite policy: Strict, Lax, or None. Empty omits the attribute.
    same_site: []const u8 = "Lax",

    /// Lifetime in seconds; null creates a session cookie.
    max_age: ?i64 = null,
};

/// Build a set-cookie response header using gpa. With ctx.gpa, the request arena
/// owns its value; freeing it before transmission would leave a dangling header.
/// Names must be nonempty tokens; values must contain only cookie-octets,
/// optionally enclosed in double quotes. Invalid input returns InvalidCookieName,
/// InvalidCookieValue, InvalidCookiePath, or InvalidSameSite before allocation.
///
/// Allocate the header array with ctx.gpa as well, since respond reads it after return:
///
///     const header = try mox.response.setCookieHeader(ctx.gpa, "session", token, .{});
///     const headers = try ctx.gpa.alloc(mox.response.Header, 1);
///     headers[0] = header;
///     return .{ .headers = headers, .body = "logged in\n" };
pub fn setCookieHeader(
    gpa: std.mem.Allocator,
    name: []const u8,
    value: []const u8,
    opts: CookieOptions,
) !Header {
    if (name.len == 0) {
        return error.InvalidCookieName;
    }
    for (name) |byte| {
        switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9' => {},
            '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
            else => return error.InvalidCookieName,
        }
    }

    // Quotes delimit cookie-octets; they do not allow extra characters inside.
    const cookie_value = if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"')
        value[1 .. value.len - 1]
    else
        value;
    for (cookie_value) |byte| {
        switch (byte) {
            0x21, 0x23...0x2b, 0x2d...0x3a, 0x3c...0x5b, 0x5d...0x7e => {},
            else => return error.InvalidCookieValue,
        }
    }
    for (opts.path) |byte| {
        if (byte < 0x20 or byte >= 0x7f or byte == ';') {
            return error.InvalidCookiePath;
        }
    }
    if (opts.same_site.len > 0 and
        !std.mem.eql(u8, opts.same_site, "Strict") and
        !std.mem.eql(u8, opts.same_site, "Lax") and
        !std.mem.eql(u8, opts.same_site, "None"))
    {
        return error.InvalidSameSite;
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, name);
    try buf.append(gpa, '=');
    try buf.appendSlice(gpa, value);
    if (opts.path.len > 0) {
        try buf.appendSlice(gpa, "; Path=");
        try buf.appendSlice(gpa, opts.path);
    }
    if (opts.secure) {
        try buf.appendSlice(gpa, "; Secure");
    }
    if (opts.http_only) {
        try buf.appendSlice(gpa, "; HttpOnly");
    }
    if (opts.same_site.len > 0) {
        try buf.appendSlice(gpa, "; SameSite=");
        try buf.appendSlice(gpa, opts.same_site);
    }
    if (opts.max_age) |age| {
        const age_str = try std.fmt.allocPrint(gpa, "; Max-Age={d}", .{age});
        defer gpa.free(age_str);
        try buf.appendSlice(gpa, age_str);
    }
    return .{ .name = "set-cookie", .value = try buf.toOwnedSlice(gpa) };
}

test "typed JSON response retains escaped values in caller storage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const response = try Response.json(arena.allocator(), .{ .name = "a\"b\n", .count = 3 });
    try std.testing.expectEqualStrings("application/json; charset=utf-8", response.content_type);
    try std.testing.expectEqualStrings("{\"name\":\"a\\\"b\\n\",\"count\":3}", response.body);
}

test "runtime redirects own header storage and reject header injection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var target = [_]u8{ '/', 'n', 'e', 'x', 't' };
    const response = try Response.redirectTo(arena.allocator(), &target, .see_other);
    @memset(&target, 'x');
    try std.testing.expectEqual(.see_other, response.status);
    try std.testing.expectEqualStrings("location", response.headers[0].name);
    try std.testing.expectEqualStrings("/next", response.headers[0].value);
    for ([_][]const u8{ "", "/next\r\nX-Test: injected", "/with space", "/bad\x00" }) |url| {
        try std.testing.expectError(
            error.InvalidRedirect,
            Response.redirectTo(arena.allocator(), url, .found),
        );
    }
    try std.testing.expectError(
        error.InvalidRedirect,
        Response.redirectTo(arena.allocator(), "/", .ok),
    );
    try std.testing.expectError(
        error.InvalidRedirect,
        Response.redirectTo(arena.allocator(), "/", .not_modified),
    );
}

test "Response.withJson sets application/json content_type" {
    const r = Response.withJson("{\"ok\":true}");
    try std.testing.expectEqualStrings("{\"ok\":true}", r.body);
    try std.testing.expect(std.mem.startsWith(u8, r.content_type, "application/json"));
}

test "Response.redirect generates a Location header" {
    const r = Response.redirect("/new-path", .moved_permanently);
    try std.testing.expectEqual(std.http.Status.moved_permanently, r.status);
    try std.testing.expectEqual(@as(usize, 1), r.headers.len);
    try std.testing.expectEqualStrings("location", r.headers[0].name);
    try std.testing.expectEqualStrings("/new-path", r.headers[0].value);
}

test "setCookieHeader serializes a cookie with default options" {
    const header = try setCookieHeader(std.testing.allocator, "session", "abc+123/==", .{});
    defer std.testing.allocator.free(header.value);

    try std.testing.expectEqualStrings("set-cookie", header.name);
    try std.testing.expectEqualStrings(
        "session=abc+123/==; Path=/; HttpOnly; SameSite=Lax",
        header.value,
    );
}

test "setCookieHeader preserves valid token names and explicit options" {
    const header = try setCookieHeader(
        std.testing.allocator,
        "!#$%&'*+-.^_`|~09AZaz",
        "token=:[]?@{}",
        .{
            .path = "/account settings,version=1",
            .secure = true,
            .http_only = false,
            .same_site = "Strict",
            .max_age = 3600,
        },
    );
    defer std.testing.allocator.free(header.value);

    try std.testing.expectEqualStrings(
        "!#$%&'*+-.^_`|~09AZaz=token=:[]?@{}; Path=/account settings,version=1" ++
            "; Secure; SameSite=Strict; Max-Age=3600",
        header.value,
    );
}

test "setCookieHeader accepts quoted cookie values" {
    const header = try setCookieHeader(std.testing.allocator, "session", "\"abc+123/==\"", .{});
    defer std.testing.allocator.free(header.value);

    try std.testing.expectEqualStrings(
        "session=\"abc+123/==\"; Path=/; HttpOnly; SameSite=Lax",
        header.value,
    );
}

test "setCookieHeader accepts SameSite None" {
    const header = try setCookieHeader(
        std.testing.allocator,
        "session",
        "token",
        .{ .secure = true, .same_site = "None" },
    );
    defer std.testing.allocator.free(header.value);

    try std.testing.expectEqualStrings(
        "session=token; Path=/; Secure; HttpOnly; SameSite=None",
        header.value,
    );
}

test "setCookieHeader accepts empty values and omits empty optional attributes" {
    const header = try setCookieHeader(
        std.testing.allocator,
        "session",
        "",
        .{ .path = "", .http_only = false, .same_site = "" },
    );
    defer std.testing.allocator.free(header.value);

    try std.testing.expectEqualStrings("session=", header.value);
}

test "setCookieHeader rejects empty and non-token cookie names" {
    try std.testing.expectError(
        error.InvalidCookieName,
        setCookieHeader(std.testing.allocator, "", "token", .{}),
    );
    try std.testing.expectError(
        error.InvalidCookieName,
        setCookieHeader(std.testing.allocator, "session; Secure", "token", .{}),
    );
    try std.testing.expectError(
        error.InvalidCookieName,
        setCookieHeader(std.testing.allocator, "session=value", "token", .{}),
    );
    try std.testing.expectError(
        error.InvalidCookieName,
        setCookieHeader(std.testing.allocator, "session name", "token", .{}),
    );
}

test "setCookieHeader rejects semicolons in cookie values" {
    try std.testing.expectError(
        error.InvalidCookieValue,
        setCookieHeader(std.testing.allocator, "session", "token; Domain=example.com", .{}),
    );
    try std.testing.expectError(
        error.InvalidCookieValue,
        setCookieHeader(std.testing.allocator, "session", "\"token; Secure\"", .{}),
    );
}

test "setCookieHeader rejects invalid cookie value octets" {
    try std.testing.expectError(
        error.InvalidCookieValue,
        setCookieHeader(std.testing.allocator, "session", "token value", .{}),
    );
    try std.testing.expectError(
        error.InvalidCookieValue,
        setCookieHeader(std.testing.allocator, "session", "token,value", .{}),
    );
    try std.testing.expectError(
        error.InvalidCookieValue,
        setCookieHeader(std.testing.allocator, "session", "token\\value", .{}),
    );
    try std.testing.expectError(
        error.InvalidCookieValue,
        setCookieHeader(std.testing.allocator, "session", "token\r\n", .{}),
    );
    try std.testing.expectError(
        error.InvalidCookieValue,
        setCookieHeader(std.testing.allocator, "session", "\"unterminated", .{}),
    );
    try std.testing.expectError(
        error.InvalidCookieValue,
        setCookieHeader(std.testing.allocator, "session", "\x7f", .{}),
    );
    try std.testing.expectError(
        error.InvalidCookieValue,
        setCookieHeader(std.testing.allocator, "session", "\x80", .{}),
    );
}

test "setCookieHeader rejects semicolons in cookie paths" {
    try std.testing.expectError(
        error.InvalidCookiePath,
        setCookieHeader(
            std.testing.allocator,
            "session",
            "token",
            .{ .path = "/; Domain=evil" },
        ),
    );
}

test "setCookieHeader rejects invalid cookie path bytes" {
    try std.testing.expectError(
        error.InvalidCookiePath,
        setCookieHeader(
            std.testing.allocator,
            "session",
            "token",
            .{ .path = "/\r\nSecure" },
        ),
    );
    try std.testing.expectError(
        error.InvalidCookiePath,
        setCookieHeader(
            std.testing.allocator,
            "session",
            "token",
            .{ .path = "/\x7f" },
        ),
    );
    try std.testing.expectError(
        error.InvalidCookiePath,
        setCookieHeader(
            std.testing.allocator,
            "session",
            "token",
            .{ .path = "/\x80" },
        ),
    );
}

test "setCookieHeader rejects unsupported SameSite policies and injected attributes" {
    try std.testing.expectError(
        error.InvalidSameSite,
        setCookieHeader(
            std.testing.allocator,
            "session",
            "token",
            .{ .same_site = "Lax; Secure" },
        ),
    );
    try std.testing.expectError(
        error.InvalidSameSite,
        setCookieHeader(
            std.testing.allocator,
            "session",
            "token",
            .{ .same_site = "lax" },
        ),
    );
    try std.testing.expectError(
        error.InvalidSameSite,
        setCookieHeader(
            std.testing.allocator,
            "session",
            "token",
            .{ .same_site = "invalid" },
        ),
    );
}
