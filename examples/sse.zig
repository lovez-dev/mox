//! zig build run-sse
//! curl -N http://127.0.0.1:8080/events  ->  two progress events and a done event.

const std = @import("std");
const mox = @import("mox");

fn progress(writer: mox.sse.Writer) bool {
    writer.send("progress", "Reading input");
    writer.send("progress", "Building report");
    writer.send("done", "Report ready");
    // Finish after the queued events flush. Reconnecting starts a fresh batch.
    return false;
}

fn events(_: *mox.server.Context) !mox.response.Response {
    return mox.response.Response.sse(progress);
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .routes = &.{mox.router.route(.GET, "/events", events)},
    });
}
