//! Thread-safe, fixed-window admission with caller-owned counters.

const std = @import("std");
const context = @import("../context.zig");

const Context = context.Context;
const Handler = context.Handler;
const Response = @import("../response.zig").Response;
const Header = @import("../response.zig").Header;
const Middleware = @import("compose.zig").Middleware;

/// In-memory fixed-window rate limit.
pub const RateLimitOptions = struct {
    /// Enable only behind a proxy that overwrites incoming forwarding headers.
    /// Without this option, requests share a single bucket.
    trust_proxy_headers: bool = false,
    /// Window duration in milliseconds.
    window_ms: u64 = 60_000,
    /// Maximum requests per source within one window.
    max_requests: u32 = 100,
    /// Response body when the limit is exceeded.
    message: []const u8 = "rate limit exceeded\n",
};

/// Initialize with .{} and pass through Config.rate_limit_state. Keep this instance
/// at a stable address until all borrowing servers stop. No allocation or deinit
/// is required. An acquire/release lock serializes access across server threads.
/// Policies share 1024 bounded buckets; a full state replaces its oldest window.
/// Do not copy or reset a state while it is borrowed.
pub const RateLimitState = struct {
    const max_buckets = 1024;
    const max_ip_len = 64;

    const Bucket = struct {
        policy: []const u8 = "",
        ip: [max_ip_len]u8 = undefined,
        ip_len: usize = 0,
        count: u32 = 0,
        window_start: u64 = 0,
    };

    buckets: [max_buckets]Bucket = @splat(.{}),
    bucket_len: usize = 0,
    lock: std.atomic.Value(bool) = .init(false),

    fn acquire(self: *RateLimitState) void {
        while (self.lock.cmpxchgWeak(
            false,
            true,
            .acquire,
            .monotonic,
        ) != null) {}
    }

    fn release(self: *RateLimitState) void {
        self.lock.store(false, .release);
    }

    fn findOrCreate(self: *RateLimitState, policy: []const u8, ip: []const u8, now: u64) *Bucket {
        for (self.buckets[0..self.bucket_len]) |*bucket| {
            if (std.mem.eql(u8, bucket.policy, policy) and
                std.mem.eql(u8, bucket.ip[0..bucket.ip_len], ip))
            {
                return bucket;
            }
        }
        const bucket = if (self.bucket_len < max_buckets) block: {
            const next = &self.buckets[self.bucket_len];
            self.bucket_len += 1;
            break :block next;
        } else block: {
            var oldest = &self.buckets[0];
            for (self.buckets[1..self.bucket_len]) |*candidate| {
                if (candidate.window_start < oldest.window_start) {
                    oldest = candidate;
                }
            }
            break :block oldest;
        };
        // Policy names have static storage; identities are copied before the request ends.
        bucket.* = .{
            .policy = policy,
            .ip_len = ip.len,
            .window_start = now,
        };
        @memcpy(bucket.ip[0..bucket.ip_len], ip);
        return bucket;
    }

    fn admit(
        self: *RateLimitState,
        comptime opts: RateLimitOptions,
        comptime clock: fn (*Context) u64,
        ctx: *Context,
        comptime policy: []const u8,
        ip: []const u8,
    ) bool {
        self.acquire();
        defer self.release();
        // Sample the clock after acquiring the lock so concurrent requests stay ordered.
        const now = clock(ctx);
        const bucket = self.findOrCreate(policy, ip, now);
        if (now - bucket.window_start >= opts.window_ms) {
            bucket.count = 0;
            bucket.window_start = now;
        }
        if (bucket.count >= opts.max_requests) {
            return false;
        }
        bucket.count += 1;
        return true;
    }
};

/// Identical compile-time options share counters only within Config.rate_limit_state.
/// A missing state returns 503. Trusted proxy identities longer than 64 bytes return 400.
/// Forwarding headers require a trusted proxy; separate processes require an external
/// counter for a cross-process limit.
pub fn rateLimit(comptime opts: RateLimitOptions) Middleware {
    return rateLimitWithClock(opts, monotonicMs);
}

fn monotonicMs(_: *Context) u64 {
    return @import("iobolt").time.now() / 1_000_000;
}

fn rateLimitWithClock(
    comptime opts: RateLimitOptions,
    comptime clock: fn (
        *Context,
    ) u64,
) Middleware {
    return struct {
        const policy = @typeName(@This());

        fn wrap(comptime next: Handler) Handler {
            return struct {
                fn handle(ctx: *Context) !Response {
                    const state = ctx.rate_limit_state orelse return .{
                        .status = .service_unavailable,
                        .body = "rate limit state not configured\n",
                    };
                    const ip = if (opts.trust_proxy_headers)
                        ctx.request.header("x-real-ip") orelse
                            ctx.request.header("x-forwarded-for") orelse "unknown"
                    else
                        "global";
                    if (ip.len > RateLimitState.max_ip_len) {
                        return .{
                            .status = .bad_request,
                            .body = "rate limit identity exceeds 64 bytes\n",
                        };
                    }
                    if (!state.admit(opts, clock, ctx, policy, ip)) {
                        const retry = struct {
                            const headers = [_]Header{.{
                                .name = "retry-after",
                                .value = std.fmt.comptimePrint(
                                    "{d}",
                                    .{@max(
                                        @as(u64, 1),
                                        opts.window_ms / 1000 +
                                            @intFromBool(opts.window_ms % 1000 != 0),
                                    )},
                                ),
                            }};
                        };
                        return .{
                            .status = .too_many_requests,
                            .body = opts.message,
                            .headers = &retry.headers,
                        };
                    }
                    return next(ctx);
                }
            }.handle;
        }
    }.wrap;
}

test "rateLimit returns 429 after the limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const http = @import("../http.zig");
    const req: http.Request = .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "x-real-ip: 1.2.3.4",
        .body = "",
        .keep_alive = true,
    };
    var params: context.Params = .{};
    var state: RateLimitState = .{};
    var ctx: Context = .{
        .gpa = arena.allocator(),
        .request = &req,
        .params = &params,
        .rate_limit_state = &state,
    };
    const limiter = rateLimit(.{ .window_ms = 60_000, .max_requests = 1 });
    const app = limiter(ok);
    _ = try app(&ctx); // First request succeeds.
    const resp = try app(&ctx); // Second request exceeds the limit.
    try std.testing.expectEqual(std.http.Status.too_many_requests, resp.status);
    try std.testing.expectEqualStrings("retry-after", resp.headers[0].name);
    try std.testing.expectEqualStrings("60", resp.headers[0].value);

    // A different policy shares capacity but not the original policy counter.
    const alternate = rateLimit(.{ .window_ms = 60_000, .max_requests = 2 })(ok);
    try std.testing.expectEqual(std.http.Status.ok, (try alternate(&ctx)).status);
    try std.testing.expectEqual(std.http.Status.ok, (try alternate(&ctx)).status);
    try std.testing.expectEqual(std.http.Status.too_many_requests, (try alternate(&ctx)).status);
    var separate: RateLimitState = .{};
    ctx.rate_limit_state = &separate;
    try std.testing.expectEqual(std.http.Status.ok, (try app(&ctx)).status);
    ctx.rate_limit_state = null;
    try std.testing.expectEqual(std.http.Status.service_unavailable, (try app(&ctx)).status);
}

test "rateLimit releases the bucket lock before calling another limiter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const req: @import("../http.zig").Request = .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "",
        .body = "",
        .keep_alive = true,
    };
    var params: context.Params = .{};
    var state: RateLimitState = .{};
    var ctx: Context = .{
        .gpa = arena.allocator(),
        .request = &req,
        .params = &params,
        .rate_limit_state = &state,
    };
    const limiter = rateLimit(.{ .window_ms = 60_000, .max_requests = 7 });
    const app = limiter(limiter(ok));
    const response = try app(&ctx);
    try std.testing.expectEqual(std.http.Status.ok, response.status);
}

test "rateLimit starts and replaces buckets when the clock advances each read" {
    const Clock = struct {
        time: u64 = 1000,
        context: Context = undefined,

        fn read(ctx: *Context) u64 {
            const self: *@This() = @alignCast(@fieldParentPtr("context", ctx));
            const value = self.time;
            self.time += 1;
            return value;
        }
    };
    var clock: Clock = .{};
    var state: RateLimitState = .{};
    var req: @import("../http.zig").Request = .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "",
        .body = "",
        .keep_alive = true,
    };
    var params: context.Params = .{};
    clock.context = .{
        .gpa = std.testing.allocator,
        .request = &req,
        .params = &params,
        .rate_limit_state = &state,
    };
    const ctx = &clock.context;
    const limiter = rateLimitWithClock(
        .{ .trust_proxy_headers = true, .window_ms = 60_000, .max_requests = 1 },
        Clock.read,
    );
    const app = limiter(ok);
    var head: [64]u8 = undefined;
    // The final identity replaces the oldest of the 1024 bounded buckets.
    for (0..1025) |index| {
        req.head = try std.fmt.bufPrint(&head, "GET / HTTP/1.1\r\nx-real-ip: client-{d}", .{index});
        try std.testing.expectEqual(std.http.Status.ok, (try app(ctx)).status);
        try std.testing.expectEqual(std.http.Status.too_many_requests, (try app(ctx)).status);
    }
}

test "rateLimit resets at the exact window boundary" {
    const Clock = struct {
        time: u64 = 1000,
        context: Context = undefined,

        fn read(ctx: *Context) u64 {
            const self: *@This() = @alignCast(@fieldParentPtr("context", ctx));
            return self.time;
        }
    };
    var clock: Clock = .{};
    var state: RateLimitState = .{};
    const req: @import("../http.zig").Request = .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "",
        .body = "",
        .keep_alive = true,
    };
    var params: context.Params = .{};
    clock.context = .{
        .gpa = std.testing.allocator,
        .request = &req,
        .params = &params,
        .rate_limit_state = &state,
    };
    const ctx = &clock.context;
    const limiter = rateLimitWithClock(.{ .window_ms = 10, .max_requests = 1 }, Clock.read);
    const app = limiter(ok);
    try std.testing.expectEqual(std.http.Status.ok, (try app(ctx)).status);
    clock.time = 1009;
    try std.testing.expectEqual(std.http.Status.too_many_requests, (try app(ctx)).status);
    clock.time = 1010;
    try std.testing.expectEqual(std.http.Status.ok, (try app(ctx)).status);
    try std.testing.expectEqual(std.http.Status.too_many_requests, (try app(ctx)).status);
}

test "rateLimit rejects repeated proxy identities longer than 64 bytes" {
    const Clock = struct {
        fn read(_: *Context) u64 {
            return 1000;
        }
    };
    const identity = @as([65]u8, @splat('a'));
    var req: @import("../http.zig").Request = .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "GET / HTTP/1.1\r\nx-real-ip: " ++ identity,
        .body = "",
        .keep_alive = true,
    };
    var params: context.Params = .{};
    var state: RateLimitState = .{};
    var ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &req,
        .params = &params,
        .rate_limit_state = &state,
    };
    const limiter = rateLimitWithClock(
        .{ .trust_proxy_headers = true, .max_requests = 1 },
        Clock.read,
    );
    const app = limiter(ok);

    try std.testing.expectEqual(std.http.Status.bad_request, (try app(&ctx)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try app(&ctx)).status);

    req.head = "GET / HTTP/1.1\r\nx-forwarded-for: " ++ identity;
    try std.testing.expectEqual(std.http.Status.bad_request, (try app(&ctx)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try app(&ctx)).status);

    // Rejected identities must not consume a bucket for their 64-byte prefix.
    req.head = "GET / HTTP/1.1\r\nx-real-ip: " ++ @as([64]u8, @splat('a'));
    try std.testing.expectEqual(std.http.Status.ok, (try app(&ctx)).status);
    try std.testing.expectEqual(std.http.Status.too_many_requests, (try app(&ctx)).status);
}

test "rateLimit preserves distinct proxy identities at the 64 byte boundary" {
    const Clock = struct {
        fn read(_: *Context) u64 {
            return 1000;
        }
    };
    const prefix = @as([63]u8, @splat('a'));
    var req: @import("../http.zig").Request = .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "GET / HTTP/1.1\r\nx-real-ip: " ++ prefix ++ "a",
        .body = "",
        .keep_alive = true,
    };
    var params: context.Params = .{};
    var state: RateLimitState = .{};
    var ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &req,
        .params = &params,
        .rate_limit_state = &state,
    };
    const limiter = rateLimitWithClock(
        .{ .trust_proxy_headers = true, .max_requests = 1 },
        Clock.read,
    );
    const app = limiter(ok);

    try std.testing.expectEqual(std.http.Status.ok, (try app(&ctx)).status);
    try std.testing.expectEqual(std.http.Status.too_many_requests, (try app(&ctx)).status);

    req.head = "GET / HTTP/1.1\r\nx-forwarded-for: " ++ prefix ++ "b";
    try std.testing.expectEqual(std.http.Status.ok, (try app(&ctx)).status);
    try std.testing.expectEqual(std.http.Status.too_many_requests, (try app(&ctx)).status);

    req.head = "GET / HTTP/1.1\r\nx-forwarded-for: " ++ prefix ++ "a";
    try std.testing.expectEqual(std.http.Status.too_many_requests, (try app(&ctx)).status);
}

test "rateLimit ignores oversized proxy identities when proxy headers are untrusted" {
    const Clock = struct {
        fn read(_: *Context) u64 {
            return 1000;
        }
    };
    const identity = @as([65]u8, @splat('a'));
    const req: @import("../http.zig").Request = .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "GET / HTTP/1.1\r\nx-real-ip: " ++ identity ++
            "\r\nx-forwarded-for: " ++ identity,
        .body = "",
        .keep_alive = true,
    };
    var params: context.Params = .{};
    var state: RateLimitState = .{};
    var ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &req,
        .params = &params,
        .rate_limit_state = &state,
    };
    const limiter = rateLimitWithClock(.{ .max_requests = 1 }, Clock.read);
    const app = limiter(ok);

    try std.testing.expectEqual(std.http.Status.ok, (try app(&ctx)).status);
    try std.testing.expectEqual(std.http.Status.too_many_requests, (try app(&ctx)).status);
}

fn ok(ctx: *Context) !Response {
    _ = ctx;
    return .{ .body = "ok\n" };
}
