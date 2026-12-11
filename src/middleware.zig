//! Compile-time middleware composition and built-in request policies.

const std = @import("std");
const context = @import("context.zig");
const composition = @import("middleware/compose.zig");

pub const Context = context.Context;
pub const Response = @import("response.zig").Response;

pub const Handler = context.Handler;
pub const Header = @import("response.zig").Header;

pub const Middleware = composition.Middleware;
pub const compose = composition.compose;
pub const CorsOptions = @import("middleware/cors.zig").CorsOptions;
pub const cors = @import("middleware/cors.zig").cors;
pub const mimeFor = @import("middleware/static_files.zig").mimeFor;
pub const staticDir = @import("middleware/static_files.zig").staticDir;
pub const RateLimitOptions = @import("middleware/rate_limit.zig").RateLimitOptions;
pub const RateLimitState = @import("middleware/rate_limit.zig").RateLimitState;
pub const rateLimit = @import("middleware/rate_limit.zig").rateLimit;
pub const cache = @import("middleware/cache.zig").cache;
pub const logging = @import("middleware/logging.zig").logging;
pub const jsonLog = @import("middleware/logging.zig").jsonLog;
pub const requestId = @import("middleware/logging.zig").requestId;
pub const RequestIds = @import("middleware/logging.zig").RequestIds;
pub const BearerVerifier = @import("middleware/auth.zig").BearerVerifier;
pub const bearerAuth = @import("middleware/auth.zig").bearerAuth;
pub const bearerGuard = @import("middleware/auth.zig").bearerGuard;
pub const SecurityHeadersOptions = @import("middleware/security.zig").SecurityHeadersOptions;
pub const HstsOptions = @import("middleware/security.zig").HstsOptions;
pub const securityHeaders = @import("middleware/security.zig").securityHeaders;

test "authentication and security middleware regression modules" {
    _ = @import("middleware/auth.zig");
    _ = @import("middleware/security.zig");
}

/// Return 401 unless the named header matches exactly.
pub fn requireHeader(comptime name: []const u8, comptime value: []const u8) Middleware {
    return struct {
        fn wrap(comptime next: Handler) Handler {
            return struct {
                fn handle(ctx: *Context) !Response {
                    if (ctx.request.header(name)) |got| {
                        if (std.mem.eql(u8, got, value)) {
                            return next(ctx);
                        }
                    }
                    return .{ .status = .unauthorized, .body = "unauthorized\n" };
                }
            }.handle;
        }
    }.wrap;
}

/// Fixture-only handlers recover this owner from its embedded Context pointer.
/// These handlers are never used with an unrelated request context.
const CompositionTrace = struct {
    context: Context = undefined,
    bytes: [8]u8 = undefined,
    len: usize = 0,

    fn append(ctx: *Context, byte: u8) void {
        const self: *CompositionTrace = @alignCast(@fieldParentPtr("context", ctx));
        self.bytes[self.len] = byte;
        self.len += 1;
    }
};

fn mark(comptime c: u8) Middleware {
    return struct {
        fn wrap(comptime next: Handler) Handler {
            return struct {
                fn handle(ctx: *Context) !Response {
                    CompositionTrace.append(ctx, c);
                    return next(ctx);
                }
            }.handle;
        }
    }.wrap;
}

fn halt(comptime next: Handler) Handler {
    _ = next;
    return struct {
        fn handle(ctx: *Context) !Response {
            CompositionTrace.append(ctx, 'X');
            return .{ .status = .unauthorized, .body = "" };
        }
    }.handle;
}

fn ok(ctx: *Context) !Response {
    _ = ctx;
    return .{ .body = "ok\n" };
}

test "compose runs outermost first" {
    var trace: CompositionTrace = .{};
    const app = compose(.{ mark('a'), mark('b'), mark('c') }, ok);
    _ = try app(&trace.context);
    try std.testing.expectEqualStrings("abc", trace.bytes[0..trace.len]);
}

test "a short-circuiting middleware stops the chain" {
    var trace: CompositionTrace = .{};
    const app = compose(.{ mark('a'), halt, mark('c') }, ok);
    const response = try app(&trace.context);
    try std.testing.expectEqual(std.http.Status.unauthorized, response.status);
    try std.testing.expectEqualStrings("aX", trace.bytes[0..trace.len]);
}

/// Reject buffered bodies above a route-specific limit with 413.
/// Config.max_body_size remains the limit enforced before buffering.
pub fn bodyLimit(comptime max_bytes: usize) Middleware {
    return struct {
        fn wrap(comptime next: Handler) Handler {
            return struct {
                fn handle(ctx: *Context) !Response {
                    if (ctx.body.len > max_bytes) {
                        return .{
                            .status = .payload_too_large,
                            .body = "request body too large\n",
                        };
                    }
                    return next(ctx);
                }
            }.handle;
        }
    }.wrap;
}

test "bodyLimit returns 413 above its limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const http = @import("http.zig");
    var big_body: [1025]u8 = undefined;
    @memset(&big_body, '0');
    const req: http.Request = .{
        .method = .POST,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "",
        .body = &big_body,
        .keep_alive = true,
    };
    var params: context.Params = .{};
    var ctx: Context = .{
        .gpa = arena.allocator(),
        .request = &req,
        .params = &params,
        .body = req.body,
    };

    const app = bodyLimit(1024)(ok);
    const resp = try app(&ctx);
    try std.testing.expectEqual(std.http.Status.payload_too_large, resp.status);
}

test "middleware response headers survive the next invocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const req: @import("http.zig").Request = .{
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
    const app = requestId(cache(12345)(ok));
    const first = try app(&ctx);
    const first_id = try arena.allocator().dupe(u8, first.headers[1].value);
    const second = try app(&ctx);
    try std.testing.expectEqualStrings(first_id, first.headers[1].value);
    try std.testing.expect(!std.mem.eql(u8, first.headers[1].value, second.headers[1].value));
    try std.testing.expectEqualStrings("cache-control", first.headers[0].name);
}
