//! Static-file route handling and MIME selection.

const std = @import("std");
const context = @import("../context.zig");

const Context = context.Context;
const Handler = context.Handler;
const Response = @import("../response.zig").Response;

/// Infer Content-Type from a filename extension.
pub fn mimeFor(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".html") or std.mem.endsWith(u8, path, ".htm")) {
        return "text/html; charset=utf-8";
    }
    if (std.mem.endsWith(u8, path, ".css")) {
        return "text/css; charset=utf-8";
    }
    if (std.mem.endsWith(u8, path, ".js")) {
        return "text/javascript; charset=utf-8";
    }
    if (std.mem.endsWith(u8, path, ".json")) {
        return "application/json";
    }
    if (std.mem.endsWith(u8, path, ".svg")) {
        return "image/svg+xml";
    }
    if (std.mem.endsWith(u8, path, ".png")) {
        return "image/png";
    }
    if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg")) {
        return "image/jpeg";
    }
    if (std.mem.endsWith(u8, path, ".gif")) {
        return "image/gif";
    }
    if (std.mem.endsWith(u8, path, ".ico")) {
        return "image/x-icon";
    }
    if (std.mem.endsWith(u8, path, ".woff2")) {
        return "font/woff2";
    }
    if (std.mem.endsWith(u8, path, ".woff")) {
        return "font/woff";
    }
    if (std.mem.endsWith(u8, path, ".txt")) {
        return "text/plain; charset=utf-8";
    }
    if (std.mem.endsWith(u8, path, ".xml")) {
        return "application/xml";
    }
    if (std.mem.endsWith(u8, path, ".pdf")) {
        return "application/pdf";
    }
    if (std.mem.endsWith(u8, path, ".wasm")) {
        return "application/wasm";
    }
    return "application/octet-stream";
}

/// Serve the `*path` route parameter relative to a compile-time directory.
/// The resulting path is allocated from the request allocator.
pub fn staticDir(comptime dir: []const u8) Handler {
    return struct {
        fn handle(ctx: *Context) !Response {
            const sub = ctx.param("path") orelse
                return Response{ .status = .not_found, .body = "not found\n" };
            if (std.mem.indexOf(u8, sub, "..") != null) {
                return Response{ .status = .bad_request, .body = "bad path\n" };
            }
            const path = try std.fmt.allocPrint(ctx.gpa, dir ++ "{s}", .{sub});
            return Response{
                .file_path = path,
                .content_type = mimeFor(sub),
            };
        }
    }.handle;
}

test "mimeFor recognizes common extensions" {
    try std.testing.expect(std.mem.startsWith(u8, mimeFor("app.js"), "text/javascript"));
    try std.testing.expect(std.mem.startsWith(u8, mimeFor("index.html"), "text/html"));
    try std.testing.expect(std.mem.startsWith(u8, mimeFor("style.css"), "text/css"));
    try std.testing.expectEqualStrings("application/octet-stream", mimeFor("file.bin"));
    try std.testing.expectEqualStrings("image/svg+xml", mimeFor("logo.svg"));
    try std.testing.expectEqualStrings("application/wasm", mimeFor("module.wasm"));
}

test "staticDir rejects path traversal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const http = @import("../http.zig");
    const req: http.Request = .{
        .method = .GET,
        .target = "/static/../etc/passwd",
        .path = "/static/../etc/passwd",
        .version = "HTTP/1.1",
        .head = "",
        .body = "",
        .keep_alive = false,
    };
    var params: context.Params = .{};
    _ = params.push("path", "/../etc/passwd");
    var ctx: Context = .{
        .gpa = arena.allocator(),
        .request = &req,
        .params = &params,
    };

    const h = staticDir("/public");
    const resp = try h(&ctx);
    try std.testing.expectEqual(std.http.Status.bad_request, resp.status);
}
