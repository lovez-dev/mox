//! Request logging and request identifiers.

const std = @import("std");
const log_writer = @import("../log_writer.zig");
const diagnostics = @import("../diagnostics.zig");
const context = @import("../context.zig");

const Context = context.Context;
const Handler = context.Handler;
const Response = @import("../response.zig").Response;
const appendHeaders = @import("headers.zig").appendHeaders;

/// Write the same structured request events as jsonLog.
pub const logging = jsonLog;

/// Write JSON Lines to stdout after a successful handler return. Handler errors
/// propagate without being logged here, so the error boundary can report them once.
/// Query parameters, raw paths, headers and bodies are excluded. Route templates and
/// response request IDs are bounded; wrap requestId to include its response ID.
/// Without a matched route template, the path is the fixed label "(unmatched)".
/// Use either this wrapper or Config.on_request_complete for one access record per request.
pub fn jsonLog(comptime next: Handler) Handler {
    return jsonLogTo(next, null);
}

fn jsonLogTo(
    comptime next: Handler,
    comptime sink: ?*const fn ([]const u8) anyerror!void,
) Handler {
    return struct {
        fn handle(ctx: *Context) !Response {
            const started_ns = @import("iobolt").time.now();
            const response = try next(ctx);
            const elapsed_ms = (@import("iobolt").time.now() - started_ns) / 1_000_000;

            var buffer: [4097]u8 = undefined;
            var output = std.Io.Writer.fixed(buffer[0..4096]);
            writeRequestLog(
                &output,
                ctx.request,
                ctx.route_path orelse "(unmatched)",
                response,
                elapsed_ms,
            ) catch |err| {
                diagnostics.emit(.{ .event = .http_log_failed, .error_name = @errorName(err) });
                return response;
            };
            if (sink) |write| {
                write(output.buffered()) catch |err| {
                    diagnostics.emit(.{ .event = .http_log_failed, .error_name = @errorName(err) });
                };
            } else {
                log_writer.writeLine(&buffer, output.end) catch |err| {
                    diagnostics.emit(.{ .event = .http_log_failed, .error_name = @errorName(err) });
                };
            }
            return response;
        }
    }.handle;
}

fn writeRequestLog(
    writer: *std.Io.Writer,
    request: *const @import("../http.zig").Request,
    path_template: []const u8,
    response: Response,
    elapsed_ms: u64,
) !void {
    const path = path_template;
    var request_id: ?[]const u8 = null;
    var request_id_truncated = false;
    for (response.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "x-request-id")) {
            request_id = header.value[0..@min(header.value.len, 64)];
            request_id_truncated = header.value.len > 64;
            break;
        }
    }

    var time: [24]u8 = undefined;
    try log_writer.json(.{
        .time = diagnostics.formatTime(&time, @import("iobolt").time.wallTimeMs()),
        .msg = "HTTP request completed",
        .level = "info",
        .event = "http_request",
        .request_id = request_id,
        .request_id_truncated = request_id_truncated,
        .method = @tagName(request.method),
        .path = path[0..@min(path.len, 256)],
        .path_truncated = path.len > 256,
        .status = @backingInt(response.status),
        .duration_ms = elapsed_ms,
    }, .{}, writer);
}

/// Caller-owned sequence. Keep its address stable until all borrowing servers
/// stop. Atomic increments support sharing across loops; do not reset or copy
/// while borrowed. No allocation or cleanup is required.
pub const RequestIds = struct {
    counter: std.atomic.Value(u64) = .init(0),

    /// Return the next ID, wrapping after the u64 range is exhausted.
    pub fn next(self: *RequestIds) u64 {
        return self.counter.fetchAdd(1, .monotonic);
    }
};

/// Append X-Request-Id using Config.request_ids and the request allocator.
/// Missing sequence state returns 503 before invoking the wrapped handler.
pub fn requestId(comptime next: Handler) Handler {
    return struct {
        fn handle(ctx: *Context) !Response {
            const sequence = ctx.request_ids orelse return .{
                .status = .service_unavailable,
                .body = "request ID state not configured\n",
            };
            const cleanup = try @import("headers.zig").reserveCleanup(ctx);
            var resp = try next(ctx);
            // Until the response is returned, post-handler failures own stream cleanup.
            errdefer @import("headers.zig").closeFailedStream(cleanup, resp);
            const id = sequence.next();
            const id_str = try std.fmt.allocPrint(ctx.gpa, "{d}", .{id});
            errdefer ctx.gpa.free(id_str);
            resp.headers = try appendHeaders(
                ctx.gpa,
                resp.headers,
                &.{.{ .name = "x-request-id", .value = id_str }},
            );
            return resp;
        }
    }.handle;
}

test "requestId appends x-request-id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const http = @import("../http.zig");
    const req: http.Request = .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "",
        .body = "",
        .keep_alive = true,
    };
    var params: context.Params = .{};
    var sequence: RequestIds = .{};
    var ctx: Context = .{
        .gpa = arena.allocator(),
        .request = &req,
        .params = &params,
        .request_ids = &sequence,
    };

    const h = requestId(ok);
    ctx.request_ids = null;
    try std.testing.expectEqual(std.http.Status.service_unavailable, (try h(&ctx)).status);
    ctx.request_ids = &sequence;
    const resp = try h(&ctx);
    try std.testing.expectEqualStrings("0", resp.headers[0].value);
    try std.testing.expectEqualStrings("1", (try h(&ctx)).headers[0].value);
    var separate: RequestIds = .{};
    ctx.request_ids = &separate;
    try std.testing.expectEqualStrings("0", (try h(&ctx)).headers[0].value);
    var found = false;
    for (resp.headers) |hdr| {
        if (std.mem.eql(u8, hdr.name, "x-request-id")) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

test "request logs are structured, bounded and exclude private request data" {
    const http = @import("../http.zig");
    const request = http.parse(
        "GET /tasks/private-user?token=private-query HTTP/1.1\r\n" ++
            "Host: x\r\nCookie: private-cookie\r\n\r\n",
    ).request;
    const response: Response = .{
        .headers = &.{.{ .name = "X-Request-Id", .value = "42" }},
        .body = "private-response",
    };

    var buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try writeRequestLog(&output, &request, "/tasks/:id", response, 7);
    const record = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        output.buffered(),
        .{},
    );
    defer record.deinit();

    const fields = record.value.object;
    try std.testing.expectEqualStrings("info", fields.get("level").?.string);
    try std.testing.expectEqualStrings("http_request", fields.get("event").?.string);
    try std.testing.expectEqualStrings("42", fields.get("request_id").?.string);
    try std.testing.expectEqualStrings("/tasks/:id", fields.get("path").?.string);
    try std.testing.expectEqual(@as(i64, 7), fields.get("duration_ms").?.integer);
    try std.testing.expect(fields.get("time").?.string.len == 24);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "private") == null);

    var long_request = request;
    const long_path = "/" ++ @as([300]u8, @splat('x'));
    long_request.path = long_path;
    output.end = 0;
    try writeRequestLog(
        &output,
        &long_request,
        long_path,
        .{},
        0,
    );
    const bounded = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        output.buffered(),
        .{},
    );
    defer bounded.deinit();

    try std.testing.expectEqual(@as(usize, 256), bounded.value.object.get("path").?.string.len);
    try std.testing.expect(bounded.value.object.get("path_truncated").?.bool);
    try std.testing.expect(bounded.value.object.get("request_id").? == .null);

    var tiny_buffer: [1]u8 = undefined;
    var tiny_output = std.Io.Writer.fixed(&tiny_buffer);
    try std.testing.expectError(
        error.NoSpaceLeft,
        writeRequestLog(&tiny_output, &request, "/tasks/:id", response, 0),
    );
}

test "logging entry points execute and preserve handler errors" {
    const http = @import("../http.zig");
    const request = http.parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n").request;
    var params: context.Params = .{};
    var ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &request,
        .params = &params,
    };

    const test_sink = struct {
        fn write(record: []const u8) !void {
            // Zig's --listen test runner reserves stdout for its binary protocol.
            const value = try std.json.parseFromSlice(
                std.json.Value,
                std.testing.allocator,
                record,
                .{},
            );
            defer value.deinit();
            try std.testing.expectEqualStrings(
                "(unmatched)",
                value.value.object.get("path").?.string,
            );
        }
    };
    _ = logging(ok);
    const response = try jsonLogTo(ok, test_sink.write)(&ctx);
    try std.testing.expectEqualStrings("ok\n", response.body);

    const failure = struct {
        fn handle(_: *Context) !Response {
            return error.HandlerFailure;
        }
    };
    try std.testing.expectError(error.HandlerFailure, jsonLog(failure.handle)(&ctx));
}

test "request logs escape field content and bound response request IDs" {
    const http = @import("../http.zig");
    const request = http.parse("GET /private HTTP/1.1\r\nHost: x\r\n\r\n").request;
    const path_template = "/tasks\n\"extra\"";
    const response: Response = .{
        .headers = &.{.{ .name = "x-request-id", .value = &@as([128]u8, @splat('r')) }},
    };

    var buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try writeRequestLog(&output, &request, path_template, response, 0);
    const record = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        output.buffered(),
        .{},
    );
    defer record.deinit();

    try std.testing.expectEqualStrings(path_template, record.value.object.get("path").?.string);
    try std.testing.expectEqual(@as(usize, 64), record.value.object.get("request_id").?.string.len);
    try std.testing.expect(record.value.object.get("request_id_truncated").?.bool);

    const boundary: Response = .{
        .headers = &.{.{ .name = "x-request-id", .value = &@as([64]u8, @splat('r')) }},
    };
    var boundary_buffer: [4096]u8 = undefined;
    var boundary_output = std.Io.Writer.fixed(&boundary_buffer);
    try writeRequestLog(&boundary_output, &request, path_template, boundary, 0);
    const boundary_record = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        boundary_output.buffered(),
        .{},
    );
    defer boundary_record.deinit();

    const boundary_id = boundary_record.value.object.get("request_id").?.string;
    try std.testing.expectEqualStrings(&@as([64]u8, @splat('r')), boundary_id);
    try std.testing.expect(!boundary_record.value.object.get("request_id_truncated").?.bool);
    try std.testing.expect(std.mem.indexOfScalar(u8, output.buffered(), '\n') == null);

    var tiny_buffer: [1]u8 = undefined;
    var tiny_output = std.Io.Writer.fixed(&tiny_buffer);
    try std.testing.expectError(
        error.NoSpaceLeft,
        writeRequestLog(&tiny_output, &request, path_template, response, 0),
    );
}

fn ok(ctx: *Context) !Response {
    _ = ctx;
    return .{ .body = "ok\n" };
}
