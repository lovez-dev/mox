//! Small HTTP server with parameter routing and WebSocket echo.

const std = @import("std");
const mox = @import("mox");

fn index(_: *mox.server.Context) !mox.response.Response {
    return .{ .body = "hello from mox\n" };
}

fn hello(ctx: *mox.server.Context) !mox.response.Response {
    const name = ctx.param("name") orelse "world";
    return .{ .body = try std.fmt.allocPrint(ctx.gpa, "hello {s}\n", .{name}) };
}

fn echo(conn: mox.websocket.Connection, message: mox.websocket.Message) void {
    switch (message.opcode) {
        .text => conn.sendText(message.data) catch conn.close(),
        .binary => conn.sendBinary(message.data) catch conn.close(),
        else => {},
    }
}

fn websocket(_: *mox.server.Context) !mox.response.Response {
    return mox.response.Response.upgrade(echo);
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .routes = &.{
            .{ .method = .GET, .path = "/", .handler = index },
            .{ .method = .GET, .path = "/hello/:name", .handler = hello },
            .{ .method = .GET, .path = "/ws", .handler = websocket },
        },
    });
}
