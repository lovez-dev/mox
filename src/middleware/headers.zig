//! Request-allocated response header composition.

const std = @import("std");
const Header = @import("../response.zig").Header;

/// Header arrays use the request allocator and survive asynchronous transmission.
pub fn appendHeaders(
    gpa: std.mem.Allocator,
    existing: []const Header,
    extra: []const Header,
) ![]const Header {
    const headers = try gpa.alloc(Header, existing.len + extra.len);
    @memcpy(headers[0..existing.len], existing);
    @memcpy(headers[existing.len..], extra);
    return headers;
}

/// A handler can recover from a failed middleware chain and try another one.
/// Reserve before calling it: a header allocation failure cannot fund its own cleanup.
pub const StreamCleanup = struct {
    const Stream = @import("../response.zig").Stream;
    const Slot = struct {
        stream: ?Stream = null,
        next: ?*Slot = null,
    };

    // Always use the runtime arena, even if middleware substitutes a temporary allocator.
    arena: *std.heap.ArenaAllocator = undefined,
    first: Slot = .{},
    head: ?*Slot = null,

    pub fn drain(self: *StreamCleanup) void {
        while (self.head) |slot| {
            self.head = slot.next;
            if (slot.stream) |stream| stream.close.?(stream.state, .failed);
        }
    }
};

pub fn reserveCleanup(ctx: *@import("../context.zig").Context) !?*StreamCleanup.Slot {
    const queue = ctx.stream_cleanup orelse return null;
    const slot = if (queue.head == null)
        &queue.first
    else
        try queue.arena.allocator().create(StreamCleanup.Slot);
    slot.* = .{ .next = queue.head };
    queue.head = slot;
    return slot;
}

/// Only the wrapper that received the response owns it during error unwinding.
pub fn closeFailedStream(
    slot: ?*StreamCleanup.Slot,
    result: @import("../response.zig").Response,
) void {
    const stream = result.stream orelse return;
    const close = stream.close orelse return;
    if (slot) |reserved| {
        reserved.stream = stream;
    } else {
        close(stream.state, .failed);
    }
}

const StreamFixture = struct {
    const Context = @import("../context.zig").Context;
    const Response = @import("../response.zig").Response;
    const Stream = @import("../response.zig").Stream;

    context: Context = undefined,
    headers: []const Header = &.{},
    status: std.http.Status = .ok,
    close_count: usize = 0,
    reason: ?Stream.End = null,

    fn handle(ctx: *Context) !Response {
        const self: *StreamFixture = @alignCast(@fieldParentPtr("context", ctx));
        return .{
            .headers = self.headers,
            .status = self.status,
            .stream = .{ .state = self, .next = next, .close = close },
        };
    }

    fn next(_: *anyopaque, writer: *@import("../response.zig").StreamWriter) !void {
        writer.finish();
    }

    fn close(state: *anyopaque, reason: Stream.End) void {
        const self: *StreamFixture = @ptrCast(@alignCast(state));
        self.close_count += 1;
        self.reason = reason;
    }
};

test "header middleware closes streams once on every post-handler allocation failure" {
    const security = @import("security.zig");
    const cors = @import("cors.zig").cors;
    const cache = @import("cache.zig").cache;
    const logging = @import("logging.zig");
    const compose = @import("compose.zig").compose;
    const Handler = @import("../context.zig").Handler;
    const cases = [_]struct { handler: Handler, allocation_count: usize }{
        .{
            .handler = security.securityHeaders(.{})(StreamFixture.handle),
            .allocation_count = 1,
        },
        .{
            .handler = cors(.{ .allow_origins = &.{"*"} })(StreamFixture.handle),
            .allocation_count = 1,
        },
        .{
            .handler = cache(60)(StreamFixture.handle),
            .allocation_count = 1,
        },
        .{
            .handler = logging.requestId(StreamFixture.handle),
            .allocation_count = 2,
        },
        .{
            .handler = compose(.{
                security.securityHeaders(.{}),
                cors(.{ .allow_origins = &.{"*"} }),
                cache(60),
                logging.requestId,
            }, StreamFixture.handle),
            .allocation_count = 5,
        },
    };
    const request = @import("../http.zig").parse(
        "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n",
    ).request;
    var params: @import("../context.zig").Params = .{};
    var sequence: logging.RequestIds = .{};

    for (cases) |case| {
        for (0..case.allocation_count + 1) |fail_index| {
            // Keep successful inner allocations request-owned when an outer wrapper fails.
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var failing = std.testing.FailingAllocator.init(arena.allocator(), .{
                .fail_index = fail_index,
            });
            var fixture: StreamFixture = .{};
            fixture.context = .{
                .gpa = failing.allocator(),
                .request = &request,
                .params = &params,
                .request_ids = &sequence,
            };

            if (fail_index < case.allocation_count) {
                try std.testing.expectError(error.OutOfMemory, case.handler(&fixture.context));
                try std.testing.expectEqual(@as(usize, 1), fixture.close_count);
                try std.testing.expectEqual(.failed, fixture.reason.?);
            } else {
                const result = try case.handler(&fixture.context);
                try std.testing.expectEqual(@as(usize, 0), fixture.close_count);
                try std.testing.expect(fixture.reason == null);
                const stream = result.stream.?;
                stream.close.?(stream.state, .complete);
                try std.testing.expectEqual(@as(usize, 1), fixture.close_count);
                try std.testing.expectEqual(.complete, fixture.reason.?);
            }
        }
    }
}

test "header middleware transfers unmodified streams without allocation or early close" {
    const security = @import("security.zig").securityHeaders;
    const cors = @import("cors.zig").cors;
    const cache = @import("cache.zig").cache;
    const Handler = @import("../context.zig").Handler;
    const policies = [_]Header{
        .{ .name = "X-Content-Type-Options", .value = "nosniff" },
        .{ .name = "Referrer-Policy", .value = "no-referrer" },
        .{ .name = "X-Frame-Options", .value = "SAMEORIGIN" },
        .{ .name = "Content-Security-Policy", .value = "default-src 'none'" },
        .{ .name = "Strict-Transport-Security", .value = "max-age=0" },
    };
    const cases = [_]struct { handler: Handler, status: std.http.Status = .ok }{
        .{ .handler = security(.{
            .content_security_policy = "default-src 'self'",
            .hsts = .{},
        })(StreamFixture.handle) },
        .{ .handler = cors(.{})(StreamFixture.handle) },
        .{ .handler = cache(60)(StreamFixture.handle), .status = .not_found },
    };
    const request = @import("../http.zig").parse(
        "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n",
    ).request;
    var params: @import("../context.zig").Params = .{};

    for (cases) |case| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = 0,
        });
        var fixture: StreamFixture = .{ .headers = &policies, .status = case.status };
        fixture.context = .{ .gpa = failing.allocator(), .request = &request, .params = &params };

        const result = try case.handler(&fixture.context);
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(policies[0..].ptr, result.headers.ptr);
        try std.testing.expectEqual(@as(usize, 0), fixture.close_count);
        try std.testing.expect(fixture.reason == null);
        const stream = result.stream.?;
        stream.close.?(stream.state, .complete);
        try std.testing.expectEqual(@as(usize, 1), fixture.close_count);
        try std.testing.expectEqual(.complete, fixture.reason.?);
    }
}
