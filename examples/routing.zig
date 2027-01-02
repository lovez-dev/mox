//! zig build run-routing
//! curl 'http://127.0.0.1:8080/books/42?format=large+print'  ->  Book 42 (large print)

const std = @import("std");
const mox = @import("mox");

fn book(ctx: *mox.server.Context) !mox.response.Response {
    const id = try ctx.requireParam("id");
    const format = ctx.queryDecoded("format") catch |err| switch (err) {
        error.InvalidEncoding => return .{ .status = .bad_request, .body = "Invalid format\n" },
        else => return err,
    };
    const body = try std.fmt.allocPrint(ctx.gpa, "Book {s} ({s})\n", .{
        id,
        format orelse "paperback",
    });
    return .{ .body = body };
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .routes = &.{mox.router.route(.GET, "/books/:id", book)},
    });
}
