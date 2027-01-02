//! Start zig build run-hello in one terminal and zig build run-proxy in another.
//! curl http://127.0.0.1:8081/  ->  Hello, Mox!

const std = @import("std");
const mox = @import("mox");

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8081),
        .routes = &.{
            mox.router.proxyRoute(.GET, "/", .{
                .address = mox.io.Address.loopback(8080),
                .timeout_ms = 2000,
                .max_response_bytes = 64 * 1024,
            }),
        },
    });
}
