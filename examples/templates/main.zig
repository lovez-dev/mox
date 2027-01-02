//! zig build run-templates
//! curl 'http://127.0.0.1:8080/?name=A%26B'  ->  <h1>Hello, A&amp;B!</h1>

const std = @import("std");
const mox = @import("mox");
const views = @import("views");

fn home(ctx: *mox.server.Context) !mox.response.Response {
    const name = ctx.queryDecoded("name") catch |err| switch (err) {
        error.InvalidEncoding => return .{ .status = .bad_request, .body = "Invalid name\n" },
        else => return err,
    };
    const body = try views.get("home.html").renderAlloc(
        ctx.gpa,
        .{ .name = name orelse "guest" },
        .{},
    );
    return .{ .body = body, .content_type = "text/html; charset=utf-8" };
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .routes = &.{mox.router.route(.GET, "/", home)},
    });
}
