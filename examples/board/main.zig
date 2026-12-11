//! Local task board. State is bounded, process-local, and reset on restart.

const std = @import("std");
const mox = @import("mox");
const board = @import("app.zig");

fn action(comptime endpoint: board.Endpoint) mox.server.Handler {
    return struct {
        fn handle(ctx: *mox.server.Context) !mox.response.Response {
            const state = ctx.application_state orelse return error.MissingApplicationState;
            // main supplies this exact pointee type and retains it until serve returns.
            const app: *board.App = @ptrCast(@alignCast(state));
            const result = try app.handle(
                ctx.gpa,
                endpoint,
                ctx.param("id"),
                ctx.body,
                ctx.request.header("content-type"),
            );
            return .{
                .status = result.status,
                .body = result.body,
                .content_type = result.content_type,
            };
        }
    }.handle;
}

fn failure(_: *mox.server.Context, _: anyerror) mox.response.Response {
    return .{
        .status = .internal_server_error,
        .content_type = "application/json",
        .body = "{\"error\":\"Internal server error\"}",
    };
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const args = try std.process.argsAlloc(arena.allocator());
    if (args.len > 2) {
        return error.InvalidArguments;
    }
    const port = if (args.len == 2) try std.fmt.parseInt(u16, args[1], 10) else 8080;
    if (port == 0) {
        return error.InvalidPort;
    }
    var app = board.App.init();
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(port),
        .application_state = &app,
        .max_body_size = 2048,
        .max_inflight_requests = 256,
        .max_memory_bytes = 128 * 1024 * 1024,
        .error_handler = failure,
        .routes = &.{
            .{ .method = .GET, .path = "/", .handler = action(.home) },
            .{ .method = .GET, .path = "/board.js", .handler = action(.script) },
            .{ .method = .GET, .path = "/board.css", .handler = action(.stylesheet) },
            .{ .method = .GET, .path = "/health", .handler = action(.health) },
            .{ .method = .GET, .path = "/api/tasks", .handler = action(.list) },
            .{ .method = .GET, .path = "/api/tasks/:id", .handler = action(.detail) },
            .{ .method = .POST, .path = "/api/tasks", .handler = action(.create) },
            .{ .method = .PATCH, .path = "/api/tasks/:id", .handler = action(.update) },
            .{ .method = .DELETE, .path = "/api/tasks/:id", .handler = action(.delete) },
        },
    });
}
