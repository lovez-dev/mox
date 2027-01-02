//! zig build run-websocket
//! Connect to ws://127.0.0.1:8080/ws and send "hello" to receive "hello".

const std = @import("std");
const mox = @import("mox");

fn echo(conn: mox.websocket.Connection, message: mox.websocket.Message) void {
    switch (message.opcode) {
        .text => conn.sendText(message.data) catch conn.close(),
        .binary => conn.sendBinary(message.data) catch conn.close(),
        else => {},
    }
}

fn upgrade(_: *mox.server.Context) !mox.response.Response {
    return mox.response.Response.upgrade(echo);
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .routes = &.{mox.router.route(.GET, "/ws", upgrade)},
    });
}
