//! Namespaced HTTP, transport, and application features.

pub const server = @import("server.zig");
pub const router = @import("router.zig");
pub const middleware = @import("middleware.zig");
pub const template = @import("template.zig");
pub const response = @import("response_api.zig");
pub const websocket = @import("websocket.zig");
pub const sse = @import("sse.zig");
pub const observability = @import("observability.zig");
pub const multipart = @import("multipart.zig");
pub const io = @import("mox_io");
pub const http = @import("http.zig");

test {
    const testing = @import("std").testing;
    testing.refAllDecls(@This());
    testing.refAllDecls(server);
    testing.refAllDecls(router);
    testing.refAllDecls(middleware);
    testing.refAllDecls(template);
    testing.refAllDecls(response);
    testing.refAllDecls(websocket);
    testing.refAllDecls(sse);
    testing.refAllDecls(observability);
    testing.refAllDecls(multipart);
    testing.refAllDecls(http);
    _ = @import("server/session.zig");
    _ = @import("server/memory.zig");
    _ = @import("server/admission.zig");
    _ = @import("server/proxy_protocol.zig");
    _ = @import("server/proxy_framing.zig");
    _ = @import("websocket/protocol.zig");
    _ = @import("protocol_roundtrip_test.zig");
}

test "mox.io exposes the integrated address types" {
    const testing = @import("std").testing;
    try testing.expect(io.Address == io.types.Address);
    try testing.expectEqualDeep(io.Address.loopback(8080), io.types.Address.loopback(8080));
    try testing.expectEqualDeep(io.Address.any(8080), io.Address.ipv4(.{ 0, 0, 0, 0 }, 8080));
    try testing.expectEqualDeep(io.Address.any6(8080), io.types.Address.any6(8080));
    try testing.expectEqualDeep(io.Address.loopback6(8080), io.types.Address.loopback6(8080));
}

test "feature namespaces expose their canonical contracts" {
    const testing = @import("std").testing;
    try testing.expect(websocket.Connection == @import("websocket/types.zig").WsConn);
    try testing.expect(websocket.Message == @import("websocket/types.zig").WsMessage);
    try testing.expect(sse.Writer == @import("response.zig").SseWriter);
    try testing.expect(sse.Handler == @import("response.zig").SseHandler);
    try testing.expect(observability.Metrics == @import("server/metrics.zig").Metrics);
    try testing.expect(observability.RequestEvent == @import("server/config.zig").RequestEvent);
}

test "router namespace composes handler and proxy contracts" {
    const std = @import("std");
    const callbacks = struct {
        fn handle(_: *server.Context) !response.Response {
            return .{};
        }

        fn body(_: *server.Context, _: ?*anyopaque, _: []const u8, _: bool) !void {}

        fn init(_: *server.Context) !?*anyopaque {
            return null;
        }

        fn deinit(_: *server.Context, _: ?*anyopaque) void {}
    };

    const upstream: router.ProxyOptions = comptime .{
        .address = io.Address.loopback(8081),
        .timeout_ms = 1234,
        .max_response_bytes = 4096,
    };
    const grouped = comptime router.group("/api", &.{.{
        .method = .POST,
        .path = "/upload",
        .handler = callbacks.handle,
        .on_body = callbacks.body,
        .body_stream_init = callbacks.init,
        .body_stream_deinit = callbacks.deinit,
        .proxy = upstream,
    }});
    const config: server.Config = .{
        .gpa = std.testing.allocator,
        .address = io.Address.loopback(8080),
        .routes = comptime router.routes(.{
            grouped,
            &.{router.proxyRoute(.GET, "/upstream", upstream)},
        }),
    };

    try std.testing.expectEqual(@as(usize, 2), config.routes.len);
    const route = config.routes[0];
    try std.testing.expectEqualStrings("/api/upload", route.path);
    try std.testing.expectEqual(std.http.Method.POST, route.method);
    try std.testing.expect(route.handler == @as(server.Handler, callbacks.handle));
    try std.testing.expect(route.on_body.? == callbacks.body);
    try std.testing.expect(route.body_stream_init.? == callbacks.init);
    try std.testing.expect(route.body_stream_deinit.? == callbacks.deinit);
    try std.testing.expect(std.meta.eql(upstream, route.proxy.?));
    try std.testing.expectEqualStrings("/upstream", config.routes[1].path);
    try std.testing.expect(std.meta.eql(upstream, config.routes[1].proxy.?));
}
