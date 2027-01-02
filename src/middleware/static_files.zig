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

/// Serve the raw `*path` parameter by concatenating dir and its decoded value.
/// Wildcards include their leading slash; no separator is added or removed.
/// Decode %XX once, preserving literal +. Invalid escapes and paths containing
/// .., NUL, backslashes or colons return 400. Windows also rejects trailing dots
/// or spaces in components to avoid filesystem normalization aliases.
/// MIME selection uses the decoded path. The result uses the request allocator.
/// The directory and its links must be controlled by the application.
pub fn staticDir(comptime dir: []const u8) Handler {
    return struct {
        fn handle(ctx: *Context) !Response {
            const raw = ctx.param("path") orelse
                return Response{ .status = .not_found, .body = "not found\n" };
            const sub = decodePath(ctx.gpa, raw) catch |err| switch (err) {
                error.InvalidEncoding => {
                    return Response{ .status = .bad_request, .body = "bad path\n" };
                },
                else => return err,
            };
            defer ctx.gpa.free(sub);
            if (!safePath(sub)) {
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

// Path decoding preserves + and never reprocesses bytes produced by an escape.
// Validate before allocating so malformed input cannot retain temporary storage.
fn decodePath(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var decoded_len: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        if (raw[index] == '%') {
            if (raw.len - index < 3) return error.InvalidEncoding;
            _ = std.fmt.charToDigit(raw[index + 1], 16) catch return error.InvalidEncoding;
            _ = std.fmt.charToDigit(raw[index + 2], 16) catch return error.InvalidEncoding;
            index += 3;
        } else {
            index += 1;
        }
        decoded_len += 1;
    }

    const decoded = try gpa.alloc(u8, decoded_len);
    index = 0;
    for (decoded) |*byte| {
        if (raw[index] == '%') {
            const high = std.fmt.charToDigit(raw[index + 1], 16) catch unreachable;
            const low = std.fmt.charToDigit(raw[index + 2], 16) catch unreachable;
            byte.* = (high << 4) | low;
            index += 3;
        } else {
            byte.* = raw[index];
            index += 1;
        }
    }
    return decoded;
}

fn safePath(path: []const u8) bool {
    // Keep the existing conservative .. policy after decoding. Reject Windows
    // separators, drive syntax and alternate data streams on every platform.
    if (std.mem.indexOf(u8, path, "..") != null) return false;
    if (std.mem.indexOfAny(u8, path, "\x00\\:") != null) return false;
    if (@import("builtin").os.tag == .windows) {
        var components = std.mem.splitScalar(u8, path, '/');
        while (components.next()) |component| {
            if (component.len == 0 or std.mem.eql(u8, component, ".")) continue;
            const last = component[component.len - 1];
            if (last == '.' or last == ' ') return false;
        }
    }
    return true;
}

test "mimeFor recognizes common extensions" {
    try std.testing.expect(std.mem.startsWith(u8, mimeFor("app.js"), "text/javascript"));
    try std.testing.expect(std.mem.startsWith(u8, mimeFor("index.html"), "text/html"));
    try std.testing.expect(std.mem.startsWith(u8, mimeFor("style.css"), "text/css"));
    try std.testing.expectEqualStrings("application/octet-stream", mimeFor("file.bin"));
    try std.testing.expectEqualStrings("image/svg+xml", mimeFor("logo.svg"));
    try std.testing.expectEqualStrings("application/wasm", mimeFor("module.wasm"));
}

test "staticDir decodes file paths once and selects MIME from the decoded filename" {
    const cases = [_]struct {
        raw: []const u8,
        path: []const u8,
        mime: []const u8,
    }{
        .{
            .raw = "/hello%20world%2Etxt",
            .path = "/public/hello world.txt",
            .mime = "text/plain; charset=utf-8",
        },
        .{
            .raw = "/%e5%8c%97%E4%BA%AC.svg",
            .path = "/public/北京.svg",
            .mime = "image/svg+xml",
        },
        .{
            .raw = "/100%25+done%2B.txt",
            .path = "/public/100%+done+.txt",
            .mime = "text/plain; charset=utf-8",
        },
        .{
            .raw = "/nested%2ffile%2ecss",
            .path = "/public/nested/file.css",
            .mime = "text/css; charset=utf-8",
        },
        .{
            .raw = "/%252e%252e/secret%252Etxt",
            .path = "/public/%2e%2e/secret%2Etxt",
            .mime = "application/octet-stream",
        },
        .{
            .raw = "/literal+name.txt",
            .path = "/public/literal+name.txt",
            .mime = "text/plain; charset=utf-8",
        },
    };

    for (cases) |case| {
        const response = try staticTestResponse("/public", std.testing.allocator, case.raw);
        defer std.testing.allocator.free(response.file_path);

        try std.testing.expectEqual(std.http.Status.ok, response.status);
        try std.testing.expectEqualStrings(case.path, response.file_path);
        try std.testing.expectEqualStrings(case.mime, response.content_type);
    }
}

test "staticDir rejects malformed escapes and decoded path boundaries" {
    const paths = [_][]const u8{
        "/../etc/passwd",
        "/%2e%2E/etc/passwd",
        "/.%2e/secret",
        "/nested%2f..%2fsecret",
        "/%2e%2e%5csecret",
        "/file..txt",
        "/file%00.txt",
        "/file\x00.txt",
        "/nested\\file.txt",
        "/nested%5cfile.txt",
        "/%5C%5Cserver%5Cshare",
        "/C%3A/secret",
        "/file.txt%3Astream",
        "/file:",
        "/%",
        "/%2",
        "/%GG",
        "/%0g",
        "/valid%20then%2",
    };

    for (paths) |path| {
        const response = try staticTestResponse("/public", std.testing.allocator, path);

        try std.testing.expectEqual(std.http.Status.bad_request, response.status);
        try std.testing.expectEqualStrings("bad path\n", response.body);
        try std.testing.expectEqualStrings("", response.file_path);
    }
}

test "staticDir applies Windows component boundaries without restricting POSIX names" {
    const paths = [_][]const u8{
        "/file.",
        "/file%20",
        "/.%20/secret",
        "/nested.%2Ffile.txt",
    };

    for (paths) |path| {
        const response = try staticTestResponse("/public", std.testing.allocator, path);
        defer if (response.file_path.len != 0) std.testing.allocator.free(response.file_path);

        if (@import("builtin").os.tag == .windows) {
            try std.testing.expectEqual(std.http.Status.bad_request, response.status);
            try std.testing.expectEqualStrings("", response.file_path);
        } else {
            try std.testing.expectEqual(std.http.Status.ok, response.status);
            try std.testing.expect(std.mem.startsWith(u8, response.file_path, "/public/"));
        }
    }
}

test "staticDir preserves directory concatenation and handles a missing parameter" {
    const cases = [_]struct {
        dir: []const u8,
        raw: []const u8,
        path: []const u8,
    }{
        .{ .dir = "assets", .raw = "/file.txt", .path = "assets/file.txt" },
        .{ .dir = "assets/", .raw = "/file.txt", .path = "assets//file.txt" },
        .{ .dir = "assets/", .raw = "file.txt", .path = "assets/file.txt" },
        .{ .dir = "assets", .raw = "file.txt", .path = "assetsfile.txt" },
        .{ .dir = "assets", .raw = "/./file.txt", .path = "assets/./file.txt" },
    };

    inline for (cases) |case| {
        const response = try staticTestResponse(case.dir, std.testing.allocator, case.raw);
        defer std.testing.allocator.free(response.file_path);

        try std.testing.expectEqual(std.http.Status.ok, response.status);
        try std.testing.expectEqualStrings(case.path, response.file_path);
    }

    const missing = try staticTestResponse("assets", std.testing.allocator, null);
    try std.testing.expectEqual(std.http.Status.not_found, missing.status);
    try std.testing.expectEqualStrings("", missing.file_path);
}

fn staticTestResponse(
    comptime dir: []const u8,
    gpa: std.mem.Allocator,
    raw: ?[]const u8,
) !Response {
    const http = @import("../http.zig");
    const request: http.Request = .{
        .method = .GET,
        .target = raw orelse "/",
        .path = raw orelse "/",
        .version = "HTTP/1.1",
        .head = "",
        .body = "",
        .keep_alive = false,
    };
    var params: context.Params = .{};
    if (raw) |path| {
        try std.testing.expect(params.push("path", path));
    }
    var ctx: Context = .{
        .gpa = gpa,
        .request = &request,
        .params = &params,
    };
    return staticDir(dir)(&ctx);
}
