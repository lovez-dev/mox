//! Full-framework benchmark handlers; no transport/parser shortcuts are used.
const std = @import("std");
const builtin = @import("builtin");
const mox = @import("mox");

fn plain(_: *mox.server.Context) !mox.response.Response {
    return .{ .body = "Hello, World!", .content_type = "text/plain" };
}

fn json(_: *mox.server.Context) !mox.response.Response {
    return .{ .body = "{\"message\":\"Hello, World!\"}", .content_type = "application/json" };
}

fn parameter(ctx: *mox.server.Context) !mox.response.Response {
    return .{
        .body = ctx.param("id") orelse return error.MissingParameter,
        .content_type = "text/plain",
    };
}

fn echo(ctx: *mox.server.Context) !mox.response.Response {
    return .{ .body = ctx.body, .content_type = "application/octet-stream" };
}

fn ready(_: mox.io.Address) void {
    mox.io.console.write("READY backend=" ++ @tagName(mox.io.core.backend.native_kind) ++ "\n");
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.smp_allocator,
        .address = mox.io.Address.loopback(8080),
        .backend = if (builtin.os.tag == .linux) .uring else .auto,
        .executor = .disabled,
        .max_connections = 1024,
        .max_body_size = 2 * 1024 * 1024,
        // Match axum's benchmark setup, which has no request or idle timeout layer.
        .request_timeout_ms = 0,
        .idle_timeout_ms = 0,
        .ready = ready,
        .routes = &.{
            .{ .method = .GET, .path = "/plain", .handler = plain },
            .{ .method = .GET, .path = "/json", .handler = json },
            .{ .method = .GET, .path = "/users/:id", .handler = parameter },
            .{ .method = .POST, .path = "/echo", .handler = echo },
        },
    });
}
