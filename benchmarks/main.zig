//! zig build bench -Dbench=true -Doptimize=fast
//! Measures the mox request and response hot paths with zlap.

const std = @import("std");
const zlap = @import("zlap");
const mox = @import("mox");

const request_wire = "POST /api/v1/users/42/items?page=2&sort=desc HTTP/1.1\r\n" ++
    "Host: example.test\r\n" ++
    "User-Agent: mox-bench/1.0\r\n" ++
    "Accept: application/json\r\n" ++
    "Content-Type: application/json\r\n" ++
    "Content-Length: 23\r\n\r\n" ++
    "{\"name\":\"abc\",\"count\":12}";

fn noop(_: *mox.server.Context) !mox.response.Response {
    return .{};
}

const routes = [_]mox.router.Route{
    mox.router.route(.GET, "/health", noop),
    mox.router.route(.GET, "/api/v1/users", noop),
    mox.router.route(.POST, "/api/v1/users", noop),
    mox.router.route(.GET, "/api/v1/users/:id", noop),
    mox.router.route(.GET, "/api/v1/users/:id/items", noop),
    mox.router.route(.POST, "/api/v1/users/:id/items", noop),
    mox.router.route(.GET, "/static/*path", noop),
};

const response_headers = [_]mox.http.Header{
    .{ .name = "x-request-id", .value = "01J00000000000000000000000" },
    .{ .name = "cache-control", .value = "no-store" },
};

const response_body = "Hello, Mox!\n";

const Item = struct { name: []const u8 };

const Page = mox.template.Template(
    "<h1>{{ title }}</h1><ul>{% for item in items %}<li>{{ item.name }}</li>{% endfor %}</ul>",
    struct { title: []const u8, items: []const Item },
);

const items = [_]Item{
    .{ .name = "alpha & beta" },
    .{ .name = "gamma < delta" },
    .{ .name = "epsilon \" zeta" },
};

var router: mox.router.Router = undefined;
var request_input = request_wire.*;
var route_target = "/api/v1/users/42/items".*;

fn parseRequest(_: std.mem.Allocator, operations: usize) !void {
    for (0..operations) |_| {
        std.mem.doNotOptimizeAway(&request_input);
        const result = mox.http.parse(&request_input);
        switch (result) {
            .request => |parsed| std.mem.doNotOptimizeAway(parsed),
            else => return error.ParseFailed,
        }
    }
}

fn matchRoute(_: std.mem.Allocator, operations: usize) !void {
    for (0..operations) |_| {
        var params: mox.router.Params = .{};
        std.mem.doNotOptimizeAway(&route_target);
        const handler = router.match(.GET, &route_target, &params) orelse
            return error.RouteMissed;
        std.mem.doNotOptimizeAway(handler);
        std.mem.doNotOptimizeAway(params);
    }
}

fn serializeResponse(_: std.mem.Allocator, operations: usize) !void {
    var buffer: [512]u8 = undefined;
    for (0..operations) |_| {
        const head = try mox.http.serialize(.{
            .status = .ok,
            .body = response_body,
            .content_type = "text/plain; charset=utf-8",
            .headers = &response_headers,
        }, true, false, &buffer);
        // Keep the complete serialized result observable to the optimizer.
        std.mem.doNotOptimizeAway(head);
    }
}

fn renderTemplate(_: std.mem.Allocator, operations: usize) !void {
    var buffer: [512]u8 = undefined;
    for (0..operations) |_| {
        const rendered = try Page.renderInto(
            &buffer,
            .{ .title = "Bench & <list>", .items = &items },
            .{},
        );
        std.mem.doNotOptimizeAway(rendered);
    }
}

pub fn main(init: std.process.Init) !void {
    router = try mox.router.Router.init(init.gpa, &routes);
    defer router.deinit();

    const config: zlap.Config = .{
        .io = init.io,
        .sample_count = 20,
        .rounds = 3,
    };
    (try zlap.runConfigured(config, parseRequest)).print("http parse request head");
    (try zlap.runConfigured(config, matchRoute)).print("router match parameterised route");
    (try zlap.runConfigured(config, serializeResponse)).print("response serialize 200 keep-alive");
    (try zlap.runConfigured(config, renderTemplate)).print("template render escaped list");
}
