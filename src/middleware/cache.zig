//! Cache-Control response policy.

const std = @import("std");
const context = @import("../context.zig");

const Context = context.Context;
const Handler = context.Handler;
const Response = @import("../response.zig").Response;
const Middleware = @import("compose.zig").Middleware;
const appendHeaders = @import("headers.zig").appendHeaders;

/// Append Cache-Control to successful responses using the request allocator.
pub fn cache(comptime max_age_seconds: u32) Middleware {
    const cache_metadata = struct {
        const cc_len = std.fmt.count("public, max-age={d}", .{max_age_seconds});
        const cc_buf: [cc_len]u8 = blk: {
            var buf: [cc_len]u8 = undefined;
            _ = std.fmt.bufPrint(&buf, "public, max-age={d}", .{max_age_seconds}) catch unreachable;
            break :blk buf;
        };
    };
    return struct {
        fn wrap(comptime next: Handler) Handler {
            return struct {
                fn handle(ctx: *Context) !Response {
                    const cleanup = try @import("headers.zig").reserveCleanup(ctx);
                    var resp = try next(ctx);
                    // Until the response is returned, post-handler failures own stream cleanup.
                    errdefer @import("headers.zig").closeFailedStream(cleanup, resp);
                    const code = @backingInt(resp.status);
                    if (code >= 200 and code < 300) {
                        resp.headers = try appendHeaders(ctx.gpa, resp.headers, &.{.{
                            .name = "cache-control",
                            .value = &cache_metadata.cc_buf,
                        }});
                    }
                    return resp;
                }
            }.handle;
        }
    }.wrap;
}

test "cache appends Cache-Control to successful responses" {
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

    const h = cache(3600)(ok);
    const resp = try h(&ctx);
    var found = false;
    for (resp.headers) |hdr| {
        if (std.mem.eql(u8, hdr.name, "cache-control") and
            std.mem.indexOf(u8, hdr.value, "max-age=3600") != null)
        {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

fn ok(ctx: *Context) !Response {
    _ = ctx;
    return .{ .body = "ok\n" };
}
