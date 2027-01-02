//! Opt-in bearer authentication without retained credentials or global token state.

const std = @import("std");
const context = @import("../context.zig");
const Context = context.Context;
const Handler = context.Handler;
const Response = @import("../response.zig").Response;
const Middleware = @import("compose.zig").Middleware;

/// Verify a token borrowed from request headers, valid only during this request.
/// Use ctx.application_state for application-owned verifier state. Implement token
/// comparison and authorization in the callback; this middleware never logs credentials.
pub const BearerVerifier = *const fn (*Context, []const u8) anyerror!bool;

/// Require exactly one Authorization header using RFC 6750 bearer credentials.
/// The scheme is case-insensitive; malformed or rejected credentials return 401
/// with a Bearer challenge, without invoking next. Verification errors propagate to
/// the configured error handler and never invoke next. Only a true result grants access.
/// Use behind TLS or a trusted TLS terminator; this middleware does not encrypt requests.
/// For uploads, MUST set Route.before_body = bearerGuard(verify): handler wrappers
/// run after body callbacks and cannot protect their side effects.
pub fn bearerAuth(comptime verify: BearerVerifier) Middleware {
    return struct {
        fn wrap(comptime next: Handler) Handler {
            return struct {
                fn handle(ctx: *Context) !Response {
                    if (try bearerGuard(verify)(ctx)) |response| return response;
                    return next(ctx);
                }
            }.handle;
        }
    }.wrap;
}

/// Header-only bearer policy for Route.before_body. Missing, malformed, duplicate
/// or rejected credentials return a Bearer 401; verifier errors propagate normally.
/// The verifier runs on the event-loop thread and must return promptly without
/// blocking I/O. Use behind TLS or a trusted TLS terminator.
pub fn bearerGuard(comptime verify: BearerVerifier) context.BeforeBody {
    return struct {
        fn check(ctx: *Context) !?Response {
            const token = requestToken(ctx.request.head) orelse return unauthorized();
            if (!try verify(ctx, token)) return unauthorized();
            return null;
        }
    }.check;
}

fn unauthorized() Response {
    return .{
        .status = .unauthorized,
        .body = "unauthorized\n",
        .headers = &.{.{ .name = "www-authenticate", .value = "Bearer" }},
    };
}

fn requestToken(head: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    var authorization: ?[]const u8 = null;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], "authorization")) continue;
        // Multiple credentials are ambiguous even if one would verify successfully.
        if (authorization != null) return null;
        authorization = std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    const value = authorization orelse return null;
    const separator = std.mem.indexOfScalar(u8, value, ' ') orelse return null;
    if (!std.ascii.eqlIgnoreCase(value[0..separator], "Bearer")) return null;
    const token = std.mem.trimStart(u8, value[separator + 1 ..], " ");
    if (token.len == 0 or token[0] == '=') return null;

    var padding = false;
    for (token) |byte| {
        if (byte == '=') {
            padding = true;
            continue;
        }
        if (padding) return null;
        if (!std.ascii.isAlphanumeric(byte) and
            std.mem.indexOfScalar(u8, "-._~+/", byte) == null)
        {
            return null;
        }
    }
    return token;
}

const AuthFixture = struct {
    verifier_calls: usize = 0,
    handler_calls: usize = 0,
    accepted: bool = false,
    fail_verification: bool = false,
    token: []const u8 = "",

    fn verify(ctx: *Context, token: []const u8) !bool {
        const self: *AuthFixture = @ptrCast(@alignCast(ctx.application_state.?));
        self.verifier_calls += 1;
        self.token = token;
        if (self.fail_verification) return error.VerifierUnavailable;
        return self.accepted;
    }

    fn handle(ctx: *Context) !Response {
        const self: *AuthFixture = @ptrCast(@alignCast(ctx.application_state.?));
        self.handler_calls += 1;
        return .{ .body = "protected" };
    }
};

fn testRequest(head: []const u8) @import("../http.zig").Request {
    return .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = head,
        .body = "",
        .keep_alive = true,
    };
}

test "bearer auth denies missing malformed and duplicate credentials before verification" {
    const heads = [_][]const u8{
        "GET / HTTP/1.1\r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: \r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: Basic token\r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: Bearer\r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: Bearer   \r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: Bearer\ttoken\r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: Bearer =\r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: Bearer a=b\r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: Bearer a b\r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: Bearer a, Bearer b\r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: Bearer a\x01\r\n\r\n",
        "GET / HTTP/1.1\r\nAuthorization: Bearer first\r\nauthorization: Bearer second\r\n\r\n",
    };
    var fixture: AuthFixture = .{ .accepted = true };
    var params: context.Params = .{};
    for (heads) |head| {
        const request = testRequest(head);
        var ctx: Context = .{
            .gpa = std.testing.allocator,
            .request = &request,
            .params = &params,
            .application_state = &fixture,
        };
        const response = try bearerAuth(AuthFixture.verify)(AuthFixture.handle)(&ctx);
        try std.testing.expectEqual(std.http.Status.unauthorized, response.status);
        try std.testing.expectEqualStrings("www-authenticate", response.headers[0].name);
        try std.testing.expectEqualStrings("Bearer", response.headers[0].value);
    }
    try std.testing.expectEqual(@as(usize, 0), fixture.verifier_calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.handler_calls);
}

test "bearer auth accepts case insensitive scheme and borrows RFC 6750 token" {
    const request = testRequest(
        "GET / HTTP/1.1\r\naUtHoRiZaTiOn: bEaReR   aZ09-._~+/==\r\n\r\n",
    );
    var fixture: AuthFixture = .{ .accepted = true };
    var params: context.Params = .{};
    var ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &request,
        .params = &params,
        .application_state = &fixture,
    };

    const response = try bearerAuth(AuthFixture.verify)(AuthFixture.handle)(&ctx);
    try std.testing.expectEqualStrings("protected", response.body);
    try std.testing.expectEqualStrings("aZ09-._~+/==", fixture.token);
    try std.testing.expectEqual(@as(usize, 1), fixture.verifier_calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.handler_calls);
}

test "bearer guard returns null only for accepted credentials and propagates failures" {
    const request = testRequest("POST / HTTP/1.1\r\nAuthorization: Bearer token\r\n\r\n");
    var fixture: AuthFixture = .{};
    var params: context.Params = .{};
    var ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &request,
        .params = &params,
        .application_state = &fixture,
    };
    const guard = bearerGuard(AuthFixture.verify);
    try std.testing.expectEqual(std.http.Status.unauthorized, (try guard(&ctx)).?.status);
    fixture.accepted = true;
    try std.testing.expectEqual(null, try guard(&ctx));
    fixture.fail_verification = true;
    try std.testing.expectError(error.VerifierUnavailable, guard(&ctx));
    try std.testing.expectEqual(@as(usize, 3), fixture.verifier_calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.handler_calls);
}

test "bearer auth denies false and propagates verifier failures without invoking handler" {
    const request = testRequest("GET / HTTP/1.1\r\nAuthorization: Bearer token\r\n\r\n");
    var fixture: AuthFixture = .{};
    var params: context.Params = .{};
    var ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &request,
        .params = &params,
        .application_state = &fixture,
    };
    const app = bearerAuth(AuthFixture.verify)(AuthFixture.handle);

    try std.testing.expectEqual(std.http.Status.unauthorized, (try app(&ctx)).status);
    fixture.fail_verification = true;
    try std.testing.expectError(error.VerifierUnavailable, app(&ctx));
    try std.testing.expectEqual(@as(usize, 2), fixture.verifier_calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.handler_calls);
}
