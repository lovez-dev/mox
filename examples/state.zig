//! zig build run-state
//! curl -X POST http://127.0.0.1:8080/count  ->  1, then 2 on the next POST.

const std = @import("std");
const mox = @import("mox");

const Counter = std.atomic.Value(u64);

fn increment(ctx: *mox.server.Context) !mox.response.Response {
    const counter = try ctx.state(Counter);
    const previous = counter.fetchAdd(1, .monotonic);
    return .{ .body = try std.fmt.allocPrint(ctx.gpa, "{d}\n", .{previous +% 1}) };
}

pub fn main() !void {
    // The server borrows this counter until serve returns. Restarting resets it.
    var counter = Counter.init(0);
    const config: mox.server.Config = .{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .routes = &.{mox.router.route(.POST, "/count", increment)},
    };
    try mox.server.serve(config.withState(&counter));
}
