//! A server-rendered bookmark form demonstrating validation and post/redirect/get.

const std = @import("std");
const mox = @import("mox");
const views = @import("views");
const models = @import("view_models");
const bookmarks = @import("app.zig");
const App = bookmarks.App;

fn getApp(ctx: *mox.server.Context) !*App {
    const state = ctx.application_state orelse return error.MissingApplicationState;
    return @ptrCast(@alignCast(state));
}

fn home(ctx: *mox.server.Context) !mox.response.Response {
    const app = try getApp(ctx);
    var items: [bookmarks.capacity]models.Item = undefined;
    // Leave room for HTML entities in both fields of all 64 entries.
    const body = try views.get("home.html").renderAlloc(
        ctx.gpa,
        .{ .title = "Bookmarks", .items = app.snapshot(&items) },
        .{ .max_output_bytes = 256 * 1024 },
    );
    return .{ .body = body, .content_type = "text/html; charset=utf-8" };
}

fn save(ctx: *mox.server.Context) !void {
    const title = try ctx.formDecoded("title") orelse return error.MissingTitle;
    const url = try ctx.formDecoded("url") orelse return error.MissingUrl;
    const app = try getApp(ctx);
    try app.add(title, url);
}

fn create(ctx: *mox.server.Context) !mox.response.Response {
    // Do not accept browser form posts from unrelated sites on this local server.
    if (ctx.request.header("origin")) |origin| {
        if (!std.mem.eql(u8, origin, "http://127.0.0.1:8080") and
            !std.mem.eql(u8, origin, "http://localhost:8080"))
        {
            return .{ .status = .forbidden, .body = "Cross-origin submission rejected" };
        }
    }
    save(ctx) catch |err| return switch (err) {
        error.InvalidContentType => badRequest("Expected a URL-encoded form"),
        error.InvalidEncoding => badRequest("Invalid form encoding"),
        error.MissingTitle => badRequest("Title is required"),
        error.MissingUrl => badRequest("URL is required"),
        error.InvalidTitle => badRequest("Enter a nonempty title of at most 256 UTF-8 bytes"),
        error.InvalidUrl => badRequest("Enter an HTTP or HTTPS URL of at most 256 bytes"),
        error.CapacityReached => .{ .status = .conflict, .body = "Bookmark limit reached" },
        else => return err,
    };
    return mox.response.Response.redirect("/", .see_other);
}

fn badRequest(message: []const u8) mox.response.Response {
    return .{ .status = .bad_request, .body = message };
}

pub fn main() !void {
    var app: App = .{};
    try app.add("mox", "https://github.com/lovez-dev/mox");
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .application_state = &app,
        // Percent encoding can triple the byte length of each field.
        .max_body_size = 2048,
        .routes = &.{
            .{ .method = .GET, .path = "/", .handler = home },
            .{ .method = .POST, .path = "/bookmarks", .handler = create },
        },
    });
}

fn submitForTest(app: *App, body: []const u8) !mox.response.Response {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const req = mox.http.parse(
        "POST /bookmarks HTTP/1.1\r\nHost: localhost:8080\r\n" ++
            "Content-Type: application/x-www-form-urlencoded\r\n\r\n",
    ).request;
    var ctx: mox.server.Context = .{
        .gpa = arena.allocator(),
        .request = &req,
        .params = &.{},
        .body = body,
        .application_state = app,
    };
    return create(&ctx);
}

fn renderForTest(app: *App) ![]const u8 {
    const req = mox.http.parse("GET / HTTP/1.1\r\nHost: localhost:8080\r\n\r\n").request;
    var ctx: mox.server.Context = .{
        .gpa = std.testing.allocator,
        .request = &req,
        .params = &.{},
        .application_state = app,
    };
    return (try home(&ctx)).body;
}

test "bookmark form redirects and renders escaped fields after the POST arena is freed" {
    var app: App = .{};
    const response = try submitForTest(
        &app,
        "title=%E4%B8%AD+%3Cb%3E%26&url=https%3A%2F%2Fexample.com%2F%3Fx%3D1%26y%3D2",
    );
    try std.testing.expectEqual(.see_other, response.status);
    try std.testing.expectEqualStrings("location", response.headers[0].name);
    try std.testing.expectEqualStrings("/", response.headers[0].value);

    const page = try renderForTest(&app);
    defer std.testing.allocator.free(page);
    const link = "<a href=\"https://example.com/?x=1&amp;y=2\">\u{4e2d} &lt;b&gt;&amp;</a>";
    try std.testing.expect(std.mem.indexOf(u8, page, link) != null);
}

test "invalid forms leave space for a full list of heavily escaped bookmarks" {
    var app: App = .{};
    for ([_][]const u8{ "title=%ZZ&url=http://x", "title=Test", "url=http://x" }) |body| {
        try std.testing.expectEqual(.bad_request, (try submitForTest(&app, body)).status);
    }
    const title: [256]u8 = @splat('&');
    const url = "https://x/" ++ @as([246]u8, @splat('&'));
    for (0..bookmarks.capacity) |_| try app.add(&title, url);
    const extra = try submitForTest(&app, "title=Extra&url=http://x");
    try std.testing.expectEqual(.conflict, extra.status);

    const page = try renderForTest(&app);
    defer std.testing.allocator.free(page);
    try std.testing.expectEqual(bookmarks.capacity, std.mem.count(u8, page, "<li><a "));
}
