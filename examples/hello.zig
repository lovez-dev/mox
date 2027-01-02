//! zig build run-hello
//! curl http://127.0.0.1:8080/  ->  Hello, Mox!

const std = @import("std");
const mox = @import("mox");

fn hello(_: *mox.server.Context) !mox.response.Response {
    return .{ .body = "Hello, Mox!\n" };
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .routes = &.{mox.router.route(.GET, "/", hello)},
    });
}
