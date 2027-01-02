//! Opt-in security response headers with explicit route overrides.

const std = @import("std");
const context = @import("../context.zig");
const Context = context.Context;
const Handler = context.Handler;
const response = @import("../response.zig");
const Response = response.Response;
const Header = response.Header;
const Middleware = @import("compose.zig").Middleware;
const appendHeaders = @import("headers.zig").appendHeaders;

pub const HstsOptions = struct {
    max_age_seconds: u32 = 31536000,
    include_subdomains: bool = false,
    preload: bool = false,
};

pub const SecurityHeadersOptions = struct {
    /// Disabling this omits X-Content-Type-Options entirely.
    nosniff: bool = true,
    /// A standard Referrer-Policy value, or null to omit it.
    referrer_policy: ?[]const u8 = "strict-origin-when-cross-origin",
    /// DENY or SAMEORIGIN, or null to omit X-Frame-Options.
    frame_options: ?[]const u8 = "DENY",
    /// Static CSP value; request-specific nonce policies belong in the handler.
    content_security_policy: ?[]const u8 = null,
    /// Enable only for HTTPS deployments, including trusted TLS termination.
    /// This is not inferred from untrusted forwarding headers or the request scheme.
    hsts: ?HstsOptions = null,
};

/// Add configured headers only when the handler has not supplied the same name
/// (case-insensitive). New header arrays use ctx.gpa and survive response transmission;
/// names and policy values are compile-time storage. HSTS is disabled by default.
/// Static configuration is validated at compile time to prevent header injection.
pub fn securityHeaders(comptime options: SecurityHeadersOptions) Middleware {
    comptime validateOptions(options);
    return struct {
        fn wrap(comptime next: Handler) Handler {
            return struct {
                fn handle(ctx: *Context) !Response {
                    const cleanup = try @import("headers.zig").reserveCleanup(ctx);
                    var result = try next(ctx);
                    // Until the response is returned, post-handler failures own stream cleanup.
                    errdefer @import("headers.zig").closeFailedStream(cleanup, result);
                    var extra: [5]Header = undefined;
                    var count: usize = 0;
                    if (options.nosniff) {
                        addMissing(result.headers, &extra, &count, .{
                            .name = "x-content-type-options",
                            .value = "nosniff",
                        });
                    }
                    if (options.referrer_policy) |policy| {
                        addMissing(result.headers, &extra, &count, .{
                            .name = "referrer-policy",
                            .value = policy,
                        });
                    }
                    if (options.frame_options) |policy| {
                        addMissing(result.headers, &extra, &count, .{
                            .name = "x-frame-options",
                            .value = policy,
                        });
                    }
                    if (options.content_security_policy) |policy| {
                        addMissing(result.headers, &extra, &count, .{
                            .name = "content-security-policy",
                            .value = policy,
                        });
                    }
                    if (options.hsts) |hsts| {
                        addMissing(result.headers, &extra, &count, .{
                            .name = "strict-transport-security",
                            .value = std.fmt.comptimePrint("max-age={d}{s}{s}", .{
                                hsts.max_age_seconds,
                                if (hsts.include_subdomains) "; includeSubDomains" else "",
                                if (hsts.preload) "; preload" else "",
                            }),
                        });
                    }
                    if (count > 0) {
                        result.headers = try appendHeaders(
                            ctx.gpa,
                            result.headers,
                            extra[0..count],
                        );
                    }
                    return result;
                }
            }.handle;
        }
    }.wrap;
}

fn addMissing(existing: []const Header, extra: *[5]Header, count: *usize, header: Header) void {
    for (existing) |item| {
        if (std.ascii.eqlIgnoreCase(item.name, header.name)) return;
    }
    extra[count.*] = header;
    count.* += 1;
}

fn validateOptions(comptime options: SecurityHeadersOptions) void {
    if (options.referrer_policy) |policy| {
        if (!validReferrerPolicy(policy)) {
            @compileError("securityHeaders requires a standard Referrer-Policy value or null");
        }
    }
    if (options.frame_options) |policy| {
        if (!std.mem.eql(u8, policy, "DENY") and !std.mem.eql(u8, policy, "SAMEORIGIN")) {
            @compileError("securityHeaders X-Frame-Options must be DENY, SAMEORIGIN, or null");
        }
    }
    if (options.content_security_policy) |policy| {
        if (!validCsp(policy)) {
            @compileError(
                "securityHeaders CSP must contain nonempty ASCII directives without control characters",
            );
        }
    }
    if (options.hsts) |hsts| {
        if (hsts.preload and (!hsts.include_subdomains or hsts.max_age_seconds < 31536000)) {
            @compileError(
                "securityHeaders HSTS preload requires include_subdomains and max_age_seconds >= 31536000",
            );
        }
    }
}

fn validReferrerPolicy(policy: []const u8) bool {
    const policies = [_][]const u8{
        "no-referrer",
        "no-referrer-when-downgrade",
        "origin",
        "origin-when-cross-origin",
        "same-origin",
        "strict-origin",
        "strict-origin-when-cross-origin",
        "unsafe-url",
    };
    for (policies) |allowed| {
        if (std.mem.eql(u8, policy, allowed)) return true;
    }
    return false;
}

// Validate the static wire format, not browser-specific directive semantics: CSP is
// extensible, and nonce/hash/source expressions must remain application policy choices.
fn validCsp(policy: []const u8) bool {
    if (std.mem.trim(u8, policy, " ").len == 0) return false;
    for (policy) |byte| {
        if (byte < 0x20 or byte > 0x7e) return false;
    }
    var directives = std.mem.splitScalar(u8, policy, ';');
    var found = false;
    while (directives.next()) |raw| {
        const directive = std.mem.trim(u8, raw, " ");
        if (directive.len == 0) continue;
        found = true;
        const name_end = std.mem.indexOfScalar(u8, directive, ' ') orelse directive.len;
        for (directive[0..name_end]) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
        }
    }
    return found;
}

fn testRequest() @import("../http.zig").Request {
    return .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "GET / HTTP/1.1\r\n\r\n",
        .body = "",
        .keep_alive = true,
    };
}

fn testHandler(_: *Context) !Response {
    return .{ .body = "ok" };
}

fn headerValue(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

test "security headers default to nosniff referrer and frame policies without HSTS or CSP" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const request = testRequest();
    var params: context.Params = .{};
    var ctx: Context = .{ .gpa = arena.allocator(), .request = &request, .params = &params };

    const result = try securityHeaders(.{})(testHandler)(&ctx);
    try std.testing.expectEqualStrings("ok", result.body);
    try std.testing.expectEqual(@as(usize, 3), result.headers.len);
    try std.testing.expectEqualStrings(
        "nosniff",
        headerValue(result.headers, "x-content-type-options").?,
    );
    try std.testing.expectEqualStrings("DENY", headerValue(result.headers, "x-frame-options").?);
    try std.testing.expectEqualStrings(
        "strict-origin-when-cross-origin",
        headerValue(result.headers, "referrer-policy").?,
    );
    try std.testing.expect(headerValue(result.headers, "strict-transport-security") == null);
    try std.testing.expect(headerValue(result.headers, "content-security-policy") == null);
}

test "security headers preserve case insensitive route overrides and unrelated headers" {
    const terminal = struct {
        fn handle(_: *Context) !Response {
            return .{ .headers = &.{
                .{ .name = "X-Frame-Options", .value = "SAMEORIGIN" },
                .{ .name = "Content-Security-Policy", .value = "default-src 'none'" },
                .{ .name = "x-route", .value = "retained" },
            } };
        }
    }.handle;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const request = testRequest();
    var params: context.Params = .{};
    var ctx: Context = .{ .gpa = arena.allocator(), .request = &request, .params = &params };
    const app = securityHeaders(.{
        .content_security_policy = "default-src 'self'",
        .hsts = .{ .include_subdomains = true, .preload = true },
    })(terminal);

    const first = try app(&ctx);
    _ = try app(&ctx);
    try std.testing.expectEqual(@as(usize, 6), first.headers.len);
    try std.testing.expectEqualStrings(
        "SAMEORIGIN",
        headerValue(first.headers, "x-frame-options").?,
    );
    try std.testing.expectEqualStrings(
        "default-src 'none'",
        headerValue(first.headers, "content-security-policy").?,
    );
    try std.testing.expectEqualStrings("retained", headerValue(first.headers, "x-route").?);
    try std.testing.expectEqualStrings(
        "max-age=31536000; includeSubDomains; preload",
        headerValue(first.headers, "strict-transport-security").?,
    );
}

test "security headers allow individual omission and return errors from the next handler" {
    const terminal = struct {
        fn handle(_: *Context) !Response {
            return error.HandlerUnavailable;
        }
    }.handle;
    const request = testRequest();
    var params: context.Params = .{};
    var ctx: Context = .{ .gpa = std.testing.allocator, .request = &request, .params = &params };
    const options: SecurityHeadersOptions = .{
        .nosniff = false,
        .referrer_policy = null,
        .frame_options = null,
    };

    const result = try securityHeaders(options)(testHandler)(&ctx);
    try std.testing.expectEqual(@as(usize, 0), result.headers.len);
    try std.testing.expectError(error.HandlerUnavailable, securityHeaders(options)(terminal)(&ctx));
}

test "security headers preserve every route policy without allocation when all are present" {
    const terminal = struct {
        fn handle(_: *Context) !Response {
            return .{ .headers = &.{
                .{ .name = "X-Content-Type-Options", .value = "nosniff" },
                .{ .name = "Referrer-Policy", .value = "no-referrer" },
                .{ .name = "X-Frame-Options", .value = "SAMEORIGIN" },
                .{ .name = "Content-Security-Policy", .value = "default-src 'none'" },
                .{ .name = "Strict-Transport-Security", .value = "max-age=0" },
            } };
        }
    }.handle;
    const request = testRequest();
    var params: context.Params = .{};
    var storage: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var ctx: Context = .{ .gpa = fixed.allocator(), .request = &request, .params = &params };
    const options: SecurityHeadersOptions = .{
        .frame_options = "SAMEORIGIN",
        .referrer_policy = "same-origin",
        .content_security_policy = "default-src 'self'",
        .hsts = .{ .max_age_seconds = 60 },
    };

    const result = try securityHeaders(options)(terminal)(&ctx);
    const original = try terminal(&ctx);
    try std.testing.expectEqual(original.headers.ptr, result.headers.ptr);
    try std.testing.expectEqual(@as(usize, 5), result.headers.len);
    try std.testing.expectEqualStrings(
        "no-referrer",
        headerValue(result.headers, "referrer-policy").?,
    );
    try std.testing.expectEqualStrings(
        "max-age=0",
        headerValue(result.headers, "strict-transport-security").?,
    );
    try std.testing.expectError(error.OutOfMemory, securityHeaders(.{})(testHandler)(&ctx));
}

test "security policies reject injected controls and invalid static values" {
    try std.testing.expect(!validReferrerPolicy("no-referrer\r\nx-injected: yes"));
    try std.testing.expect(!validReferrerPolicy("unsupported"));
    try std.testing.expect(!validCsp("default-src 'none'\r\nx-injected: yes"));
    try std.testing.expect(!validCsp("default-src\x00 'none'"));
    try std.testing.expect(!validCsp("; ;"));
    try std.testing.expect(!validCsp("default-src 'none'; bad:name value"));
    try std.testing.expect(validCsp("default-src 'self'; frame-ancestors 'none';"));
}
