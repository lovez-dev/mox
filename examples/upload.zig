//! zig build run-upload
//! curl -F file=@README.md http://127.0.0.1:8080/upload  ->  {"bytes":...}

const std = @import("std");
const mox = @import("mox");

fn upload(ctx: *mox.server.Context) !mox.response.Response {
    const header = ctx.request.header("Content-Type") orelse "";
    const media_type = std.mem.trim(u8, std.mem.sliceTo(header, ';'), " \t");
    if (!std.ascii.eqlIgnoreCase(media_type, "multipart/form-data")) {
        return mox.response.problem(
            ctx.gpa,
            .unsupported_media_type,
            "Expected a form",
            "Use multipart/form-data.",
        );
    }
    const boundary = mox.multipart.extractBoundary(header) orelse
        return mox.response.problem(ctx.gpa, .bad_request, "Invalid form", "Missing boundary.");

    // Parts borrow the bounded request body. No client-supplied path is opened.
    var parts: [1]mox.multipart.Part = undefined;
    const count = mox.multipart.parse(ctx.body, boundary, &parts) catch
        return mox.response.problem(ctx.gpa, .bad_request, "Invalid form", "Send one file.");
    if (count != 1 or !std.mem.eql(u8, parts[0].name, "file") or parts[0].filename.len == 0) {
        return mox.response.problem(ctx.gpa, .bad_request, "Missing file", "Use the file field.");
    }
    return mox.response.Response.json(ctx.gpa, .{ .bytes = parts[0].data.len });
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .max_body_size = 1024 * 1024,
        .routes = &.{mox.router.route(.POST, "/upload", upload)},
    });
}
