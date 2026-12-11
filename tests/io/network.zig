//! Local stream integration tests using only the public completion API.

const builtin = @import("builtin");
const std = @import("std");
const io = @import("mox_io");
const support = @import("support.zig");

const operation_timeout_ns = 5_000_000_000;

const Pair = struct {
    client: io.Handle,
    server: io.Handle,
};

fn expectCompletion(actual: io.Completion, expected: io.Completion) !void {
    try std.testing.expectEqualDeep(expected.id, actual.id);
    try std.testing.expectEqualDeep(expected.handle, actual.handle);
    try std.testing.expectEqual(expected.kind, actual.kind);
    try std.testing.expectEqual(expected.status, actual.status);
    try std.testing.expectEqual(expected.tag, actual.tag);
    try std.testing.expectEqual(expected.bytes, actual.bytes);
    try std.testing.expect(!actual.truncated);
    try std.testing.expect(actual.opened == null);
    if (expected.kind != .accept) {
        try std.testing.expect(actual.accepted == null);
    }
    if (expected.status == .ok or expected.status == .eof) {
        try actual.check();
        try std.testing.expect(actual.failure == null);
    }
}

fn completionFor(completions: []const io.Completion, id: io.OpId) !io.Completion {
    var found: ?io.Completion = null;
    for (completions) |completion| {
        if (completion.id) |actual_id| {
            if (std.meta.eql(actual_id, id)) {
                if (found != null) {
                    return error.DuplicateCompletion;
                }
                found = completion;
            }
        }
    }
    return found orelse error.MissingCompletion;
}

fn expectNoCompletions(loop: *io.Loop) !void {
    var output: [1]io.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try loop.poll(&output, .none));
}

// The caller owns the stable Loop and its cleanup, including on setup failure.
fn connectPair(loop: *io.Loop) !Pair {
    const listener = try loop.listen(io.Address.loopback(0), .{});
    const address = try loop.localAddress(listener);
    try std.testing.expect(address.port().? != 0);
    try std.testing.expectEqualDeep(io.Address.loopback(address.port().?), address);
    const client = try loop.openStream(.ipv4);
    const deadline = loop.now() + operation_timeout_ns;
    const accept_id = try loop.accept(listener, .{ .tag = 101, .deadline = deadline });
    const connect_id = try loop.connect(
        client,
        address,
        .{ .tag = 102, .deadline = deadline },
    );

    var completions: [2]io.Completion = undefined;
    try support.gather(loop, &completions);
    const accepted = try completionFor(&completions, accept_id);
    const connected = try completionFor(&completions, connect_id);
    try expectCompletion(accepted, .{
        .id = accept_id,
        .handle = listener,
        .kind = .accept,
        .status = .ok,
        .tag = 101,
    });
    try expectCompletion(connected, .{
        .id = connect_id,
        .handle = client,
        .kind = .connect,
        .status = .ok,
        .tag = 102,
    });
    const server = accepted.accepted orelse return error.MissingAcceptedHandle;
    try std.testing.expect(!std.meta.eql(client, server));
    try std.testing.expect(!std.meta.eql(listener, server));
    try std.testing.expectEqualDeep(address, try loop.peerAddress(client));
    try std.testing.expectEqualDeep(address, try loop.localAddress(server));
    const client_address = try loop.localAddress(client);
    try std.testing.expectEqualDeep(client_address, try loop.peerAddress(server));
    try std.testing.expectEqualDeep(client_address.peer(), accepted.peer);
    try expectNoCompletions(loop);
    return .{ .client = client, .server = server };
}

test "TCP accept and connect return matching loopback endpoints with one event slot" {
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 8, .resources = 4, .events = 1 });
    defer support.deinit(&loop);

    _ = try connectPair(&loop);
    try expectNoCompletions(&loop);
}

test "TCP sendAll and recvExact transfer distinct payloads in both directions" {
    const request = "client request\x00with binary payload\xff\n" ** 512;
    const response = "server response\x00with different bytes\x80\n" ** 384;
    var request_buffer: [request.len]u8 = undefined;
    var response_buffer: [response.len]u8 = undefined;
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 8, .resources = 4, .events = 1 });
    defer support.deinit(&loop);
    const pair = try connectPair(&loop);
    const deadline = loop.now() + operation_timeout_ns;

    const request_recv_id = try loop.recvExact(pair.server, &request_buffer, .{
        .tag = 201,
        .deadline = deadline,
    });
    const response_recv_id = try loop.recvExact(pair.client, &response_buffer, .{
        .tag = 202,
        .deadline = deadline,
    });
    const request_send_id = try loop.sendAll(pair.client, request, .{
        .tag = 203,
        .deadline = deadline,
    });
    const response_send_id = try loop.sendAll(pair.server, response, .{
        .tag = 204,
        .deadline = deadline,
    });

    var completions: [4]io.Completion = undefined;
    try support.gather(&loop, &completions);
    try expectCompletion(try completionFor(&completions, request_recv_id), .{
        .id = request_recv_id,
        .handle = pair.server,
        .kind = .recv,
        .status = .ok,
        .tag = 201,
        .bytes = request.len,
    });
    try expectCompletion(try completionFor(&completions, response_recv_id), .{
        .id = response_recv_id,
        .handle = pair.client,
        .kind = .recv,
        .status = .ok,
        .tag = 202,
        .bytes = response.len,
    });
    try expectCompletion(try completionFor(&completions, request_send_id), .{
        .id = request_send_id,
        .handle = pair.client,
        .kind = .send,
        .status = .ok,
        .tag = 203,
        .bytes = request.len,
    });
    try expectCompletion(try completionFor(&completions, response_send_id), .{
        .id = response_send_id,
        .handle = pair.server,
        .kind = .send,
        .status = .ok,
        .tag = 204,
        .bytes = response.len,
    });
    try std.testing.expectEqualSlices(u8, request, &request_buffer);
    try std.testing.expectEqualSlices(u8, response, &response_buffer);
    try expectNoCompletions(&loop);
}

test "TCP recvExact preserves short payload progress at write half-close EOF" {
    const payload = "short stream\x00\xff";
    var buffer: [64]u8 = @splat(0xa5);
    const untouched = [_]u8{0xa5} ** (buffer.len - payload.len);
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 8, .resources = 4, .events = 1 });
    defer support.deinit(&loop);
    const pair = try connectPair(&loop);

    const send_id = try loop.sendAll(pair.client, payload, .{
        .tag = 301,
        .deadline = loop.now() + operation_timeout_ns,
    });
    try expectCompletion(try support.one(&loop), .{
        .id = send_id,
        .handle = pair.client,
        .kind = .send,
        .status = .ok,
        .tag = 301,
        .bytes = payload.len,
    });
    try loop.shutdownSocket(pair.client, .write);
    const recv_id = try loop.recvExact(pair.server, &buffer, .{
        .tag = 302,
        .deadline = loop.now() + operation_timeout_ns,
    });

    const received = try support.one(&loop);
    try expectCompletion(received, .{
        .id = recv_id,
        .handle = pair.server,
        .kind = .recv,
        .status = .eof,
        .tag = 302,
        .bytes = payload.len,
    });
    try std.testing.expectError(error.UnexpectedEof, received.requireBytes(buffer.len));
    try std.testing.expectEqualSlices(u8, payload, buffer[0..payload.len]);
    try std.testing.expectEqualSlices(u8, &untouched, buffer[payload.len..]);
    try expectNoCompletions(&loop);

    const eof_id = try loop.recv(pair.server, buffer[payload.len..], .{
        .tag = 303,
        .deadline = loop.now() + operation_timeout_ns,
    });
    try expectCompletion(try support.one(&loop), .{
        .id = eof_id,
        .handle = pair.server,
        .kind = .recv,
        .status = .eof,
        .tag = 303,
    });
    try expectNoCompletions(&loop);
}

test "TCP pending recv cancellation delivers one canceled completion without data" {
    var buffer: [32]u8 = @splat(0xa5);
    const untouched = [_]u8{0xa5} ** buffer.len;
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 8, .resources = 4, .events = 1 });
    defer support.deinit(&loop);
    const pair = try connectPair(&loop);

    const recv_id = try loop.recv(pair.server, &buffer, .{
        .tag = 401,
        .deadline = loop.now() + operation_timeout_ns,
    });
    // Polling submits the receive while its connected peer remains silent and open.
    try expectNoCompletions(&loop);
    try std.testing.expectEqual(io.types.CancelResult.requested, try loop.cancel(recv_id));

    const canceled = try support.one(&loop);
    try expectCompletion(canceled, .{
        .id = recv_id,
        .handle = pair.server,
        .kind = .recv,
        .status = .canceled,
        .tag = 401,
    });
    try std.testing.expectError(error.Canceled, canceled.check());
    try std.testing.expect(canceled.failure != null);
    try std.testing.expectEqual(error.Canceled, canceled.failure.?.kind);
    try std.testing.expectEqualSlices(u8, &untouched, &buffer);
    try expectNoCompletions(&loop);
}

test "TCP idle recv deadline delivers one timed out completion without data" {
    var buffer: [32]u8 = @splat(0xa5);
    const untouched = [_]u8{0xa5} ** buffer.len;
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 8, .resources = 4, .events = 1 });
    defer support.deinit(&loop);
    const pair = try connectPair(&loop);

    const recv_id = try loop.recv(pair.server, &buffer, .{
        .tag = 501,
        .deadline = loop.now() + 25_000_000,
    });

    const timed_out = try support.one(&loop);
    try expectCompletion(timed_out, .{
        .id = recv_id,
        .handle = pair.server,
        .kind = .recv,
        .status = .timed_out,
        .tag = 501,
    });
    try std.testing.expectError(error.TimedOut, timed_out.check());
    try std.testing.expect(timed_out.failure != null);
    try std.testing.expectEqual(error.TimedOut, timed_out.failure.?.kind);
    try std.testing.expectEqualSlices(u8, &untouched, &buffer);
    try expectNoCompletions(&loop);
}

test "TCP zero length sendAll and recvExact complete successfully without peer data" {
    var empty_buffer: [0]u8 = .{};
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 8, .resources = 4, .events = 1 });
    defer support.deinit(&loop);
    const pair = try connectPair(&loop);
    const deadline = loop.now() + operation_timeout_ns;

    const recv_id = try loop.recvExact(pair.server, &empty_buffer, .{
        .tag = 601,
        .deadline = deadline,
    });
    const send_id = try loop.sendAll(pair.client, "", .{
        .tag = 602,
        .deadline = deadline,
    });

    var completions: [2]io.Completion = undefined;
    try support.gather(&loop, &completions);
    try expectCompletion(try completionFor(&completions, recv_id), .{
        .id = recv_id,
        .handle = pair.server,
        .kind = .recv,
        .status = .ok,
        .tag = 601,
    });
    try expectCompletion(try completionFor(&completions, send_id), .{
        .id = send_id,
        .handle = pair.client,
        .kind = .send,
        .status = .ok,
        .tag = 602,
    });
    try expectNoCompletions(&loop);
}

// Linux admits two connections to a backlog of one. Leave both unaccepted.
fn fillStreamBacklog(loop: *io.Loop, bind_address: io.Address) !io.Address {
    const listener = try loop.listen(bind_address, .{ .backlog = 1 });
    const address = try loop.localAddress(listener);
    for (0..2) |_| {
        const client = try loop.openStream(address.family());
        const id = try loop.connect(client, address, .{
            .deadline = loop.now() + operation_timeout_ns,
        });
        try expectCompletion(try support.one(loop), .{
            .id = id,
            .handle = client,
            .kind = .connect,
            .status = .ok,
        });
    }
    return address;
}

test "epoll canceled TCP connect keeps socket controls isolated until close" {
    if (builtin.os.tag != .linux or support.backend != .epoll) {
        return error.SkipZigTest;
    }

    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 8, .resources = 5, .events = 4 });
    defer support.deinit(&loop);
    const address = try fillStreamBacklog(&loop, io.Address.loopback(0));
    const native = try std.posix.socket(
        std.posix.AF.INET,
        std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC,
        std.posix.IPPROTO.TCP,
    );
    const client = loop.adopt(@intCast(native), .tcp, .{}) catch |err| {
        std.posix.close(native);
        return err;
    };
    const id = try loop.connect(client, address, .{
        .tag = 701,
        .deadline = loop.now() + operation_timeout_ns,
    });
    // Dispatch the connect without freeing a slot in the listener's accept queue.
    try expectNoCompletions(&loop);
    try std.testing.expect((try loop.localAddress(client)).port().? != 0);
    try std.testing.expectEqual(io.types.CancelResult.requested, try loop.cancel(id));
    const flags = std.os.linux.fcntl(native, std.posix.F.GETFD, 0);
    try std.testing.expectEqual(std.os.linux.E.BADF, std.os.linux.E.init(flags));

    // Open another listener before polling the cancellation or closing the old handle.
    const other = try loop.listen(io.Address.loopback(0), .{});
    const other_address = try loop.localAddress(other);
    try loop.socketOption(other, .keep_alive, 0);
    try std.testing.expectError(error.InvalidState, loop.socketOption(client, .keep_alive, 1));
    try std.testing.expectError(error.InvalidState, loop.getSocketOption(client, .keep_alive));
    try std.testing.expectError(error.InvalidState, loop.localAddress(client));
    try std.testing.expectError(error.InvalidState, loop.peerAddress(client));
    try std.testing.expectError(error.InvalidState, loop.noDelay(client, true));
    try std.testing.expectError(error.InvalidResource, loop.shutdownSocket(client, .both));
    try std.testing.expectError(error.InvalidResource, loop.listenOn(
        client,
        io.Address.loopback(0),
        .{},
    ));
    try std.testing.expectEqual(@as(i32, 0), try loop.getSocketOption(other, .keep_alive));

    try loop.close(client, .{ .tag = 702 });
    var completions: [2]io.Completion = undefined;
    try support.gather(&loop, &completions);
    try expectCompletion(completions[0], .{
        .id = id,
        .handle = client,
        .kind = .connect,
        .status = .canceled,
        .tag = 701,
    });
    try std.testing.expectError(error.Canceled, completions[0].check());
    try expectCompletion(completions[1], .{
        .id = null,
        .handle = client,
        .kind = .close,
        .status = .ok,
        .tag = 702,
    });
    try std.testing.expectError(error.StaleHandle, loop.localAddress(client));
    try std.testing.expectEqualDeep(other_address, try loop.localAddress(other));
    try expectNoCompletions(&loop);
}

test "epoll Unix stream connect to a full backlog reports EAGAIN instead of success" {
    if (builtin.os.tag != .linux or support.backend != .epoll) {
        return error.SkipZigTest;
    }

    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    // A relative path stays within sockaddr_un even in a deeply nested worktree.
    var path_buffer: [io.Address.path_capacity]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/stream.sock", .{
        &directory.sub_path,
    });
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 8, .resources = 4, .events = 4 });
    defer support.deinit(&loop);
    const address = try fillStreamBacklog(&loop, try io.Address.unix(path));
    const client = try loop.openStream(.unix);

    const id = try loop.connect(client, address, .{
        .tag = 801,
        .deadline = loop.now() + operation_timeout_ns,
    });
    const result = try support.one(&loop);
    try expectCompletion(result, .{
        .id = id,
        .handle = client,
        .kind = .connect,
        .status = .failed,
        .tag = 801,
    });
    try std.testing.expectError(error.NativeFailure, result.check());
    try std.testing.expectEqualDeep(@as(?io.Failure, .{
        .kind = error.NativeFailure,
        .native = .{ .domain = .linux_errno, .code = @intFromEnum(std.posix.E.AGAIN) },
    }), result.failure);
    try expectNoCompletions(&loop);
}
