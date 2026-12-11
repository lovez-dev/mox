//! Cross-origin request policy.

const std = @import("std");
const context = @import("../context.zig");

const Context = context.Context;
const Handler = context.Handler;
const Response = @import("../response.zig").Response;
const Header = @import("../response.zig").Header;
const Middleware = @import("compose.zig").Middleware;
const compose = @import("compose.zig").compose;
const appendHeaders = @import("headers.zig").appendHeaders;

/// Cross-origin request policy.
pub const CorsOptions = struct {
    /// Deny cross-origin access by default. A single `"*"` is allowed only without credentials.
    allow_origins: []const []const u8 = &.{},

    /// Comma-separated allowed methods.
    allow_methods: []const u8 = "GET, HEAD, POST, PUT, DELETE, PATCH, OPTIONS",

    /// Comma-separated allowed request headers.
    allow_headers: []const u8 = "Content-Type, Authorization, Accept",

    /// Allow cookies and authorization credentials.
    allow_credentials: bool = false,

    /// Preflight cache duration in seconds.
    max_age_seconds: u32 = 86400,
};

/// Answer OPTIONS requests with 204; append CORS headers to other responses.
pub fn cors(comptime opts: CorsOptions) Middleware {
    if (!validOptions(opts)) {
        @compileError(
            "credentialed CORS requires explicit origins; wildcard must be the only origin",
        );
    }
    return struct {
        fn wrap(comptime next: Handler) Handler {
            return struct {
                fn handle(ctx: *Context) !Response {
                    const wildcard = opts.allow_origins.len == 1 and
                        std.mem.eql(
                            u8,
                            opts.allow_origins[0],
                            "*",
                        );
                    const origin_value: []const u8 = blk: {
                        if (wildcard and !opts.allow_credentials) {
                            break :blk "*";
                        }
                        const req_origin = ctx.request.header("origin") orelse "";
                        for (opts.allow_origins) |allowed| {
                            if (std.mem.eql(u8, allowed, req_origin)) {
                                break :blk req_origin;
                            }
                        }
                        break :blk "";
                    };

                    const preflight = ctx.request.method == .OPTIONS;
                    var resp: Response = if (preflight) .{ .status = .no_content } else try next(
                        ctx,
                    );
                    // Until the response is returned, post-handler failures own stream cleanup.
                    errdefer @import("headers.zig").closeFailedStream(resp);
                    if (origin_value.len == 0) {
                        return resp;
                    }
                    var headers: [6]Header = undefined;
                    var count: usize = 0;
                    headers[count] = .{
                        .name = "access-control-allow-origin",
                        .value = origin_value,
                    };
                    count += 1;
                    if (!wildcard or opts.allow_credentials) {
                        headers[count] = .{ .name = "vary", .value = "Origin" };
                        count += 1;
                    }
                    if (opts.allow_credentials) {
                        headers[count] = .{
                            .name = "access-control-allow-credentials",
                            .value = "true",
                        };
                        count += 1;
                    }
                    if (preflight) {
                        headers[count] = .{
                            .name = "access-control-allow-methods",
                            .value = opts.allow_methods,
                        };
                        headers[count + 1] = .{
                            .name = "access-control-allow-headers",
                            .value = opts.allow_headers,
                        };
                        headers[count + 2] = .{
                            .name = "access-control-max-age",
                            .value = std.fmt.comptimePrint("{d}", .{opts.max_age_seconds}),
                        };
                        count += 3;
                    }
                    resp.headers = try appendHeaders(ctx.gpa, resp.headers, headers[0..count]);
                    return resp;
                }
            }.handle;
        }
    }.wrap;
}

fn validOptions(options: CorsOptions) bool {
    if (options.allow_credentials and options.allow_origins.len == 0) {
        return false;
    }
    for (options.allow_origins) |origin| {
        if (origin.len == 0 or (std.mem.eql(u8, origin, "*") and
            (options.allow_credentials or options.allow_origins.len != 1)))
        {
            return false;
        }
    }
    return true;
}

test "cors rejects wildcard credentials and ambiguous origin policies" {
    try std.testing.expect(!validOptions(.{
        .allow_origins = &.{"*"},
        .allow_credentials = true,
    }));
    try std.testing.expect(!validOptions(.{ .allow_credentials = true }));
    try std.testing.expect(!validOptions(.{ .allow_origins = &.{ "*", "https://example.com" } }));
    try std.testing.expect(!validOptions(.{ .allow_origins = &.{""} }));
}

test "cors defaults do not authorize an untrusted origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const req = @import("../http.zig").parse(
        "GET / HTTP/1.1\r\nHost: localhost\r\nOrigin: https://untrusted.example\r\n\r\n",
    ).request;
    var params: context.Params = .{};
    var ctx: Context = .{ .gpa = arena.allocator(), .request = &req, .params = &params };

    const response = try cors(.{})(ok)(&ctx);
    try std.testing.expectEqualStrings("ok\n", response.body);
    try std.testing.expectEqual(@as(usize, 0), response.headers.len);

    const restricted = cors(.{
        .allow_origins = &.{"https://example.com"},
        .allow_credentials = true,
    })(ok);
    try std.testing.expectEqual(@as(usize, 0), (try restricted(&ctx)).headers.len);
}

test "cors OPTIONS returns 204 with CORS headers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const http = @import("../http.zig");
    const req: http.Request = .{
        .method = .OPTIONS,
        .target = "/api",
        .path = "/api",
        .version = "HTTP/1.1",
        .head = "",
        .body = "",
        .keep_alive = false,
    };
    var params: context.Params = .{};
    var ctx: Context = .{
        .gpa = arena.allocator(),
        .request = &req,
        .params = &params,
    };

    const app = compose(.{cors(.{ .allow_origins = &.{"*"} })}, ok);
    const resp = try app(&ctx);
    try std.testing.expectEqual(std.http.Status.no_content, resp.status);
    var found = false;
    for (resp.headers) |h| {
        if (std.mem.eql(u8, h.name, "access-control-allow-origin")) {
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "cors GET forwards the request and adds CORS headers" {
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
    var ctx: Context = .{
        .gpa = arena.allocator(),
        .request = &req,
        .params = &params,
    };

    const app = compose(.{cors(.{ .allow_origins = &.{"*"} })}, ok);
    const resp = try app(&ctx);
    try std.testing.expectEqual(std.http.Status.ok, resp.status);
    var found = false;
    for (resp.headers) |h| {
        if (std.mem.eql(u8, h.name, "access-control-allow-origin")) {
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "cors reflects allowed origins and preserves handler headers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const terminal = struct {
        fn handle(_: *Context) !Response {
            return .{
                .body = "ok",
                .headers = &.{.{ .name = "x-handler", .value = "retained" }},
            };
        }
    }.handle;
    const app = cors(.{ .allow_origins = &.{"https://example.com"} })(terminal);
    const req: @import("../http.zig").Request = .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "GET / HTTP/1.1\r\nOrigin: https://example.com\r\n\r\n",
        .body = "",
        .keep_alive = true,
    };
    var params: context.Params = .{};
    var ctx: Context = .{ .gpa = arena.allocator(), .request = &req, .params = &params };
    const response = try app(&ctx);
    try std.testing.expectEqualStrings("x-handler", response.headers[0].name);
    try std.testing.expectEqualStrings("https://example.com", response.headers[1].value);
    try std.testing.expectEqualStrings("vary", response.headers[2].name);
}

test "credentialed cors reflects only an explicitly allowed origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const req: @import("../http.zig").Request = .{
        .method = .OPTIONS,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "OPTIONS / HTTP/1.1\r\nOrigin: https://example.com\r\n\r\n",
        .body = "",
        .keep_alive = true,
    };
    var params: context.Params = .{};
    var ctx: Context = .{ .gpa = arena.allocator(), .request = &req, .params = &params };
    const app = cors(.{
        .allow_origins = &.{"https://example.com"},
        .allow_credentials = true,
    })(ok);
    const response = try app(&ctx);
    try std.testing.expectEqualStrings("https://example.com", response.headers[0].value);
    try std.testing.expectEqualStrings(
        "access-control-allow-credentials",
        response.headers[2].name,
    );
    try std.testing.expectEqualStrings("true", response.headers[2].value);
}

fn ok(ctx: *Context) !Response {
    _ = ctx;
    return .{ .body = "ok\n" };
}
