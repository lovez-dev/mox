//! Native BSD/Darwin socket ABI; sockaddr starts with length and family bytes.

const posix_abi = @import("../abi.zig");
const builtin = @import("builtin");
const t = @import("../../../core/values.zig");
const c = @import("../../../core/protocol.zig");
const Error = @import("../../../error.zig").Error;
const spawn_gate = @import("../../../core/spawn_gate.zig");

const darwin = builtin.os.tag == .macos;
const family6 = @import("../../socket_address.zig").family6;

const no_signal: i32 = if (darwin) 0 else 0x20000;
pub const Iovec = posix_abi.Iovec;
pub const Message = posix_abi.Message;
pub const __error = posix_abi.__error;
pub const close = posix_abi.close;
pub const fcntl = posix_abi.fcntl;
pub const socket = posix_abi.socket;
pub const bind = posix_abi.bind;
pub const listen = posix_abi.listen;
pub const getsockname = posix_abi.getsockname;
pub const getsockopt = posix_abi.getsockopt;
pub const setsockopt = posix_abi.setsockopt;
pub const accept = posix_abi.accept;
pub const connect = posix_abi.connect;
pub const recv = posix_abi.recv;
pub const send = posix_abi.send;
pub const recvmsg = posix_abi.recvmsg;
pub const sendto = posix_abi.sendto;

pub fn errno() i32 {
    return __error().*;
}

pub fn configure(descriptor: i32) Error!void {
    const flags = fcntl(descriptor, 3);
    if (flags < 0 or fcntl(
        descriptor,
        4,
        @as(c_int, flags | 4),
    ) < 0 or fcntl(descriptor, 2, @as(c_int, 1)) < 0) {
        return error.NativeFailure;
    }
    if (darwin) {
        const enabled: c_int = 1;
        if (setsockopt(descriptor, 0xffff, 0x1022, &enabled, 4) != 0) {
            return error.NativeFailure;
        }
    }
}

pub const encode = @import("../../socket_address.zig").encode;

const Outcome = @import("../../../error.zig").Outcome;
const Failure = @import("../../../error.zig").Failure;

fn nativeFailure(code: i32) Failure {
    return .{
        .kind = @import("error.zig").classify(code),
        .native = .{ .domain = if (darwin) .darwin_errno else .freebsd_errno, .code = code },
    };
}

fn closeFailed(descriptor: i32, failure: Failure) Outcome(usize) {
    _ = close(descriptor);
    return .{ .failure = failure };
}

pub fn createSocket(
    kind: t.ResourceKind,
    family: t.Address.Family,
    address: ?t.Address,
    backlog: u32,
) Error!usize {
    return createSocketResult(kind, family, address, backlog).unwrap();
}

pub fn createSocketResult(
    kind: t.ResourceKind,
    family: t.Address.Family,
    address: ?t.Address,
    backlog: u32,
) Outcome(usize) {
    if (family == .unix and kind == .udp) {
        return .{ .failure = .{ .kind = error.NotSupported } };
    }
    const domain: c_int = switch (family) {
        .ipv4 => 2,
        .ipv6 => family6,
        .unix => 1,
    };

    const protocol_number: c_int = if (family == .unix) 0 else if (kind == .udp) 17 else 6;
    const descriptor = configured: {
        spawn_gate.lock();
        defer spawn_gate.unlock();
        const fd = socket(domain, if (kind == .udp) 2 else 1, protocol_number);
        if (fd < 0) {
            return .{ .failure = nativeFailure(errno()) };
        }
        configure(fd) catch |err| return closeFailed(
            fd,
            if (err == error.NativeFailure) nativeFailure(errno()) else .{ .kind = err },
        );
        break :configured fd;
    };
    if (address) |value| {
        var storage: [128]u8 align(8) = undefined;
        const length = encode(value, &storage) catch |err| return closeFailed(
            descriptor,
            .{ .kind = err },
        );
        if (bind(descriptor, &storage, length) != 0) {
            return closeFailed(descriptor, nativeFailure(errno()));
        }
    }
    if (kind == .listener and listen(
        descriptor,
        @intCast(@min(backlog, 0x7fffffff)),
    ) != 0) {
        return closeFailed(descriptor, nativeFailure(errno()));
    }
    return .{ .value = @intCast(descriptor) };
}

fn addressResult(descriptor: usize, peer: bool) Outcome(t.Address) {
    var storage: [128]u8 align(8) = undefined;
    var length: u32 = storage.len;
    const code = if (peer) @import("../abi.zig").getpeername(
        @intCast(descriptor),
        &storage,
        &length,
    ) else getsockname(@intCast(descriptor), &storage, &length);
    if (code != 0) {
        return .{ .failure = nativeFailure(errno()) };
    }
    if (length > storage.len) {
        return .{ .failure = .{ .kind = error.InvalidAddress } };
    }
    const value = @import("address.zig").decodeSlice(storage[0..length]) orelse return .{
        .failure = .{ .kind = error.InvalidAddress },
    };
    return .{ .value = value };
}

pub fn localAddress(descriptor: usize) Error!t.Address {
    return localAddressResult(descriptor).unwrap();
}

pub fn localAddressResult(descriptor: usize) Outcome(t.Address) {
    return addressResult(descriptor, false);
}

pub fn peerAddressResult(descriptor: usize) Outcome(t.Address) {
    return addressResult(descriptor, true);
}

pub fn noDelay(native: usize, enabled: bool) Error!void {
    return noDelayResult(native, enabled).unwrap();
}

pub fn noDelayResult(native: usize, enabled: bool) Outcome(void) {
    const value: i32 = @intFromBool(enabled);
    if (setsockopt(@intCast(native), 6, 1, &value, 4) != 0) {
        return .{ .failure = nativeFailure(errno()) };
    }
    return .{ .value = {} };
}

pub fn attempt(request: *c.Request, connect_started: bool) struct {
    pending: bool = false,
    event: c.Event,
} {
    const descriptor: i32 = @intCast(request.native);
    var event: c.Event = .{ .id = request.id };
    var storage: [128]u8 align(8) = undefined;
    var length: u32 = 128;
    if ((request.kind == .connect and !connect_started) or request.kind == .send_to) {
        length = encode(request.address, &storage) catch |err| return .{ .event = .{
            .id = request.id,
            .status = .failed,
            .library_error = err,
        } };
    }
    var vector: Iovec = .{ .base = request.read_buffer.ptr, .length = request.read_buffer.len };
    var message: Message = .{
        .name = &storage,
        .name_length = 128,
        .vectors = &vector,
        .vector_count = 1,
    };
    // Keep a new accepted descriptor private until configure sets FD_CLOEXEC.
    const accepting = request.kind == .accept;
    if (accepting) spawn_gate.lock();
    defer if (accepting) spawn_gate.unlock();
    // EINTR retries immediately: no readiness edge is guaranteed for an interruption.
    const result: isize = while (true) {
        const value: isize = switch (request.kind) {
            .accept => accept(descriptor, &storage, &length),
            .connect => if (!connect_started) connect(descriptor, &storage, length) else value: {
                var code: i32 = 0;
                var size: u32 = 4;
                if (getsockopt(descriptor, 0xffff, 0x1007, &code, &size) != 0) {
                    break :value -1;
                }
                if (code != 0) {
                    __error().* = code;
                    break :value -1;
                }
                break :value 0;
            },
            .recv => recv(descriptor, request.read_buffer.ptr, request.read_buffer.len, 0),
            .send => send(
                descriptor,
                request.write_buffer.ptr,
                request.write_buffer.len,
                no_signal,
            ),
            .recv_from => recvmsg(descriptor, &message, 0),
            .send_to => sendto(
                descriptor,
                request.write_buffer.ptr,
                request.write_buffer.len,
                no_signal,
                &storage,
                length,
            ),
            else => {
                return .{ .event = .{ .id = request.id, .status = .failed, .native_error = 45 } };
            },
        };
        if (value >= 0 or errno() != 4) {
            break value;
        }
    };
    if (result < 0) {
        const code = errno();
        if (code == 56 and request.kind == .connect) {
            return .{ .event = event };
        }
        if (code == 35 or code == 36 or code == 37) {
            return .{ .pending = true, .event = event };
        }
        event.status = .failed;
        event.native_error = code;
    } else {
        switch (request.kind) {
            .accept => {
                configure(@intCast(result)) catch {
                    event.status = .failed;
                    event.native_error = errno();
                    _ = close(@intCast(result));
                    return .{ .event = event };
                };
                event.accepted_native = @intCast(result);
                event.peer = @import("../../socket_address.zig").decodePeerSlice(
                    storage[0..length],
                ) orelse .unknown;
            },
            .connect => {},
            .recv_from => {
                event.bytes = @intCast(result);
                event.peer = @import("../../socket_address.zig").decodePeerSlice(
                    storage[0..message.name_length],
                ) orelse .unknown;
                event.truncated = message.flags & 0x10 != 0;
            },
            else => {
                event.bytes = @intCast(result);
                if (request.kind == .recv and result == 0) {
                    event.status = .eof;
                }
            },
        }
    }
    return .{ .event = event };
}
