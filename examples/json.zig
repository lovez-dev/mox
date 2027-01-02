//! zig build run-json
//! curl --json '{"quantity":3,"unit_cents":250}' http://127.0.0.1:8080/total
//! Returns {"total_cents":750}.

const std = @import("std");
const mox = @import("mox");

const Order = struct { quantity: u16, unit_cents: u32 };

fn total(ctx: *mox.server.Context) !mox.response.Response {
    const header = ctx.request.header("Content-Type") orelse "";
    const media_type = std.mem.trim(u8, std.mem.sliceTo(header, ';'), " \t");
    if (!std.ascii.eqlIgnoreCase(media_type, "application/json")) {
        return mox.response.problem(
            ctx.gpa,
            .unsupported_media_type,
            "Expected JSON",
            "Use application/json.",
        );
    }

    const order = ctx.json(Order) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return mox.response.problem(
            ctx.gpa,
            .bad_request,
            "Invalid order",
            "Send quantity and unit_cents as unsigned integers.",
        ),
    };
    defer order.deinit();
    const cents = @as(u64, order.value.quantity) * order.value.unit_cents;
    return mox.response.Response.json(ctx.gpa, .{ .total_cents = cents });
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .max_body_size = 1024,
        .routes = &.{mox.router.route(.POST, "/total", total)},
    });
}
