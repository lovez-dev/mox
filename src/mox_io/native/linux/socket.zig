//! Linux socket operations and readiness attempts.

const s = @import("abi.zig");
const t = @import("../../core/values.zig");
const c = @import("../../core/protocol.zig");
const Error = @import("../../error.zig").Error;

const af_unix: u32 = 1;

pub const Attempt = struct { pending: bool = false, event: c.Event };

const address_abi = @import("../socket_address.zig");

fn domain(family: t.Address.Family) u32 {
    return switch (family) {
        .ipv4 => address_abi.family4,
        .ipv6 => address_abi.family6,
        .unix => af_unix,
    };
}

/// AF_UNIX sockets take no protocol; TCP/UDP keep theirs.
fn protocol(kind: t.ResourceKind, family: t.Address.Family) u32 {
    if (family == .unix) {
        return 0;
    }
    return if (kind == .udp) s.ipproto_udp else s.ipproto_tcp;
}

pub const encode = address_abi.encode;
pub const decodePeerSlice = address_abi.decodePeerSlice;

const Outcome = @import("../../error.zig").Outcome;
const Failure = @import("../../error.zig").Failure;

fn nativeFailure(code: i32) Failure {
    return .{
        .kind = @import("error.zig").classify(code),
        .native = .{ .domain = .linux_errno, .code = code },
    };
}

pub fn socket(
    kind: t.ResourceKind,
    family: t.Address.Family,
    address: ?t.Address,
    backlog: u32,
) Error!usize {
    return socketResult(kind, family, address, backlog).unwrap();
}

pub fn socketWithFlags(
    kind: t.ResourceKind,
    family: t.Address.Family,
    address: ?t.Address,
    backlog: u32,
    nonblocking: bool,
) Error!usize {
    return socketWithFlagsResult(kind, family, address, backlog, nonblocking).unwrap();
}

pub fn socketResult(
    kind: t.ResourceKind,
    family: t.Address.Family,
    address: ?t.Address,
    backlog: u32,
) Outcome(usize) {
    return socketWithFlagsResult(
        kind,
        family,
        address,
        backlog,
        true,
    );
}

fn closeFailed(native: usize, failure: Failure) Outcome(usize) {
    _ = s.close(@intCast(native));
    return .{ .failure = failure };
}

pub fn socketWithFlagsResult(
    kind: t.ResourceKind,
    family: t.Address.Family,
    address: ?t.Address,
    backlog: u32,
    nonblocking: bool,
) Outcome(usize) {
    if (family == .unix and kind == .udp) {
        return .{ .failure = .{ .kind = error.NotSupported } };
    }
    const result = s.socket(
        domain(family),
        (if (kind == .udp)
            s.sock_dgram
        else
            s.sock_stream) | (if (nonblocking)
            s.sock_nonblock
        else
            0) | s.sock_cloexec,
        protocol(kind, family),
    );
    const code = s.errno(result);
    if (code != 0) {
        return .{ .failure = nativeFailure(code) };
    }
    const native: usize = @intCast(result);
    if (address) |value| {
        var storage: [128]u8 align(8) = undefined;
        const length = encode(value, &storage) catch |err| return closeFailed(
            native,
            .{ .kind = err },
        );
        const bind_error = s.errno(s.bind(@intCast(native), &storage, length));
        if (bind_error != 0) {
            return closeFailed(native, nativeFailure(bind_error));
        }
    }
    if (kind == .listener) {
        const listen_error = s.errno(s.listen(@intCast(native), backlog));
        if (listen_error != 0) {
            return closeFailed(native, nativeFailure(listen_error));
        }
    }
    return .{ .value = native };
}

fn addressResult(native: usize, peer: bool) Outcome(t.Address) {
    var storage: [128]u8 align(8) = undefined;
    var length: u32 = storage.len;
    const code = s.errno(if (peer)
        s.getpeername(@intCast(native), &storage, &length)
    else
        s.getsockname(@intCast(native), &storage, &length));
    if (code != 0) {
        return .{ .failure = nativeFailure(code) };
    }
    if (length > storage.len) {
        return .{ .failure = .{ .kind = error.InvalidAddress } };
    }
    const value = address_abi.decodeSlice(storage[0..length]) orelse return .{
        .failure = .{ .kind = error.InvalidAddress },
    };
    return .{ .value = value };
}

pub fn localAddress(native: usize) Error!t.Address {
    return localAddressResult(native).unwrap();
}

pub fn localAddressResult(native: usize) Outcome(t.Address) {
    return addressResult(native, false);
}

pub fn peerAddressResult(native: usize) Outcome(t.Address) {
    return addressResult(native, true);
}

pub fn noDelay(native: usize, enabled: bool) Error!void {
    return noDelayResult(native, enabled).unwrap();
}

pub fn noDelayResult(native: usize, enabled: bool) Outcome(void) {
    const value: i32 = @intFromBool(enabled);
    const code = s.errno(
        s.setsockopt(@intCast(native), s.ipproto_tcp, s.tcp_nodelay, &value, @sizeOf(i32)),
    );
    if (code != 0) {
        return .{ .failure = nativeFailure(code) };
    }
    return .{ .value = {} };
}

pub fn attempt(request: *c.Request, connect_started: bool) Attempt {
    while (true) {
        const value = attemptOnce(request, connect_started);
        if (value.event.native_error != 4) {
            return value;
        }
    }
}

fn attemptOnce(request: *c.Request, connect_started: bool) Attempt {
    var event: c.Event = .{ .id = request.id };

    const descriptor: i32 = @intCast(request.native);
    var storage: [128]u8 align(8) = undefined;
    var length: u32 = 128;
    var result: isize = 0;
    switch (request.kind) {
        .accept => {
            result = s.accept4(descriptor, &storage, &length, s.sock_nonblock | s.sock_cloexec);
            if (s.errno(result) == 0) {
                event.accepted_native = @intCast(result);
                event.peer = address_abi.decodePeerSlice(storage[0..length]) orelse .unknown;
                return .{ .event = event };
            }
        },
        .connect => {
            if (!connect_started) {
                length = encode(request.address, &storage) catch |err| return .{ .event = .{
                    .id = request.id,
                    .status = .failed,
                    .library_error = err,
                } };
                result = s.connect(descriptor, &storage, length);
            } else {
                var native_error: i32 = 0;
                var size: u32 = 4;
                result = s.getsockopt(descriptor, s.sol_socket, s.so_error, &native_error, &size);
                if (s.errno(result) == 0 and native_error != 0) {
                    result = -@as(isize, native_error);
                }
            }
        },
        .recv => result = s.recvFrom(
            descriptor,
            request.read_buffer,
            0,
            null,
            null,
        ),
        .send => result = s.sendTo(
            descriptor,
            request.write_buffer,
            s.msg_nosignal,
            null,
            0,
        ),
        .recv_from => result = s.recvFrom(
            descriptor,
            request.read_buffer,
            s.msg_trunc,
            &storage,
            &length,
        ),
        .send_to => {
            length = encode(request.address, &storage) catch |err| return .{ .event = .{
                .id = request.id,
                .status = .failed,
                .library_error = err,
            } };
            result = s.sendTo(descriptor, request.write_buffer, s.msg_nosignal, &storage, length);
        },
        else => return .{ .event = .{ .id = request.id, .status = .failed, .native_error = 95 } },
    }

    const native_error = s.errno(result);
    // AF_UNIX backlog exhaustion does not start a connect; SO_ERROR could report
    // zero on the still-unconnected socket. Return the original EAGAIN instead.
    const pending = switch (native_error) {
        11 => request.kind != .connect or connect_started or request.address.family() != .unix,
        114, 115 => true,
        else => false,
    };
    if (pending) {
        return .{ .event = event, .pending = true };
    }
    if (native_error == 106 and request.kind == .connect) {
        return .{ .event = event };
    }
    if (native_error != 0) {
        event.status = .failed;
        event.native_error = native_error;
    } else {
        if (request.kind != .connect) {
            event.bytes = @intCast(result);
        }
        if ((request.kind == .recv) and result == 0) {
            event.status = .eof;
        }
        if (request.kind == .recv_from) {
            event.peer = address_abi.decodePeerSlice(storage[0..length]) orelse .unknown;
            if (event.bytes > request.read_buffer.len) {
                event.bytes = request.read_buffer.len;
                event.truncated = true;
            }
        }
    }
    return .{ .event = event };
}
