//! Windows TCP integration tests for externally created Winsock sockets.

const std = @import("std");
const io = @import("mox_io");
const support = @import("support.zig");

fn adoptBoundClient(loop: *io.Loop) !io.Handle {
    const windows = std.os.windows;
    const winsock = windows.ws2_32;
    const socket = try windows.WSASocketW(
        winsock.AF.INET,
        winsock.SOCK.STREAM,
        winsock.IPPROTO.TCP,
        null,
        0,
        winsock.WSA_FLAG_OVERLAPPED | winsock.WSA_FLAG_NO_HANDLE_INHERIT,
    );
    errdefer _ = winsock.closesocket(socket);

    const address = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    try std.posix.bind(socket, &address.any, address.getOsSockLen());
    return loop.adopt(@intFromPtr(socket), .tcp, .{ .connected = false });
}

test "IOCP connects an adopted prebound stream without replacing its local endpoint" {
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 4, .resources = 3, .events = 1 });
    defer support.deinit(&loop);

    const listener = try loop.listen(io.Address.loopback(0), .{});
    const listener_address = try loop.localAddress(listener);
    const client = try adoptBoundClient(&loop);
    const local_address = try loop.localAddress(client);
    const local_port = local_address.port() orelse return error.MissingLocalPort;
    try std.testing.expect(local_port != 0);
    try std.testing.expectEqualDeep(io.Address.loopback(local_port), local_address);

    const connect_id = try loop.connect(client, listener_address, .{
        .deadline = loop.now() + support.timeout_ns,
    });
    const connected = try support.one(&loop);
    try std.testing.expectEqualDeep(@as(?io.OpId, connect_id), connected.id);
    try connected.check();
    try std.testing.expectEqual(.ok, connected.status);
    try std.testing.expectEqualDeep(local_address, try loop.localAddress(client));

    const accept_id = try loop.accept(listener, .{ .deadline = loop.now() + support.timeout_ns });
    const accepted = try support.one(&loop);
    try std.testing.expectEqualDeep(@as(?io.OpId, accept_id), accepted.id);
    try accepted.check();
    try std.testing.expectEqual(.ok, accepted.status);
    const server = accepted.accepted orelse return error.MissingAcceptedHandle;
    try std.testing.expectEqualDeep(local_address, try loop.peerAddress(server));
}
