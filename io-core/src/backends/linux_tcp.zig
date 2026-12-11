//! Allocation-free Linux TCP primitives for an externally owned event loop.
//!
//! createSocket(), listen(), and accept() transfer descriptor ownership to the caller.
//! All descriptors they create are nonblocking and close-on-exec. Other calls borrow
//! descriptors only for the duration of the call. Serialize descriptor use and close;
//! unregister from epoll before close/reuse, and never duplicate an ownership token.
//! Addresses are returned by value, with no borrowed sockaddr storage or text.
//!
//! Each syscall is attempted once: WouldBlock and Interrupted return to the scheduler.
//! The caller owns fairness, retry, cancellation, and deadline policy. recv/send may
//! transfer a short prefix; only that prefix is initialized/consumed. A nonempty recv
//! returning zero means EOF. Empty buffers return zero without probing peer state.
//! No operation retains a buffer, allocates user memory, or starts a thread.

const std = @import("std");
const builtin = @import("builtin");

pub const is_supported = builtin.os.tag == .linux;
/// Shares std.Io.net's address representation: host-endian port/interface index;
/// IPv6 flow is copied verbatim to/from sockaddr, matching std.Io.net providers.
pub const Address = std.Io.net.IpAddress;
pub const Family = enum { ip4, ip6 };
pub const ShutdownHow = enum { recv, send, both };
pub const invalid_fd: i32 = -1;

pub const Error = error{
    Unsupported,
    InvalidAddress,
    InvalidArgument,
    InvalidDescriptor,
    WouldBlock,
    Interrupted,
    AccessDenied,
    AddressInUse,
    AddressNotAvailable,
    ConnectionAborted,
    ConnectionReset,
    ConnectionRefused,
    NotConnected,
    BrokenPipe,
    NetworkDown,
    NetworkUnreachable,
    HostUnreachable,
    TransientNetworkError,
    TimedOut,
    ResourceLimit,
    SystemResources,
    Unexpected,
};

pub const ListenOptions = struct {
    /// Positive backlog, at most maxInt(i32); the kernel may cap it further.
    backlog: u32 = 128,
    reuse_address: bool = true,
    /// Explicitly controls IPV6_V6ONLY for IPv6; ignored for IPv4.
    ipv6_only: bool = true,
};

pub const Accepted = struct {
    /// The caller must close this descriptor, including after registration failure.
    fd: i32,
    peer: Address,
};

/// Pure numeric parsing; no DNS or interface-name resolution. Port is host-endian.
/// Scoped IPv6 can instead be constructed with Address.ip6.interface.index.
pub fn parseAddress(text: []const u8, port: u16) Error!Address {
    return Address.parse(text, port) catch error.InvalidAddress;
}

/// Returns a new, unbound NONBLOCK|CLOEXEC TCP descriptor.
pub fn createSocket(family: Family) Error!i32 {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    return native.createSocket(switch (family) {
        .ip4 => .ip4,
        .ip6 => .ip6,
    }, true);
}

/// Creates, configures, binds, and listens; failures close the partially created fd.
/// A zero address port requests an ephemeral port, queryable through localAddress().
pub fn listen(address: Address, options: ListenOptions) Error!i32 {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    if (options.backlog == 0 or options.backlog > std.math.maxInt(i32)) {
        return error.InvalidArgument;
    }
    const fd = try createSocket(switch (address) {
        .ip4 => .ip4,
        .ip6 => .ip6,
    });
    errdefer native.closeDiscard(fd);

    if (options.reuse_address) {
        try native.setReuseAddress(fd);
    }
    if (address == .ip6) {
        try native.setIpv6Only(fd, options.ipv6_only);
    }
    try bind(fd, address);
    try native.listenSocket(fd, @intCast(options.backlog));
    return fd;
}

pub const ConnectStatus = enum { connected, pending };

/// Starts a nonblocking connection on a caller-owned, previously unconnected socket.
/// The socket must already be nonblocking. Pending requires writable/error readiness
/// followed by pendingError(), not another connect call. Failure retains ownership.
pub fn connectStart(fd: i32, address: Address) Error!ConnectStatus {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    return if (try native.connectStart(fd, address)) .connected else .pending;
}

/// Borrows an unbound socket; failure leaves it owned by the caller.
pub fn bind(fd: i32, address: Address) Error!void {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    try native.bindSocket(fd, address);
}

pub fn localAddress(fd: i32) Error!Address {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    return native.localAddress(fd);
}

/// Accepts one connection with NONBLOCK|CLOEXEC, regardless of listener inheritance.
/// `ConnectionAborted` and `TransientNetworkError` may be transient; retry policy belongs to
/// the caller, whose fairness budget must include failed accept attempts.
pub fn accept(fd: i32) Error!Accepted {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    const accepted = try native.acceptSocket(fd);
    return .{ .fd = accepted.fd, .peer = accepted.peer };
}

/// On failure the buffer prefix is unspecified and no bytes are reported consumed.
pub fn recv(fd: i32, buffer: []u8) Error!usize {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    if (buffer.len == 0) {
        return 0;
    }
    return native.recvSocket(fd, buffer);
}

/// Borrows immutable bytes until return. MSG_NOSIGNAL prevents SIGPIPE termination.
pub fn send(fd: i32, bytes: []const u8) Error!usize {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    if (bytes.len == 0) {
        return 0;
    }
    return native.sendSocket(fd, bytes);
}

/// Shuts down a direction without relinquishing descriptor ownership.
pub fn shutdown(fd: i32, how: ShutdownHow) Error!void {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    try native.shutdownSocket(fd, switch (how) {
        .recv => .recv,
        .send => .send,
        .both => .both,
    });
}

/// Returns and CLEARS SO_ERROR. null means no pending error; the error-union failure
/// describes the query itself. Readiness code must consume this value only once.
pub fn pendingError(fd: i32) Error!?Error {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    return native.pendingSocketError(fd);
}

/// Consumes *fd and sets it to -1 before close, including when close returns an error.
/// -1 is already closed and succeeds. Never retry close: Linux releases the fd even
/// after EINTR, and a retry could close an unrelated descriptor that reused the number.
/// On Unsupported the value is unchanged. No concurrent users may remain.
pub fn close(fd: *i32) Error!void {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    if (fd.* == invalid_fd) {
        return;
    }
    try validateFd(fd.*);
    const owned = fd.*;
    fd.* = invalid_fd;
    try native.closeOnce(owned);
}

fn validateFd(fd: i32) Error!void {
    if (fd < 0) {
        return error.InvalidDescriptor;
    }
}

const native = if (is_supported) @import("linux_abi.zig") else struct {};

test "numeric addresses preserve port and reject DNS names" {
    const ip4 = try parseAddress("127.0.0.1", 43210);
    const ip6 = try parseAddress("::1", 12345);

    try std.testing.expectEqual(@as(u16, 43210), ip4.getPort());
    try std.testing.expectEqual(@as(u16, 12345), ip6.getPort());
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &ip4.ip4.bytes);
    try std.testing.expectEqual(@as(u8, 1), ip6.ip6.bytes[15]);
    try std.testing.expectError(error.InvalidAddress, parseAddress("localhost", 80));
    try std.testing.expectError(error.InvalidAddress, parseAddress("", 80));
}

test "Linux rejects invalid descriptors before attempting socket operations" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const address = try parseAddress("127.0.0.1", 0);
    var byte: [1]u8 = undefined;
    var fd: i32 = -2;
    try std.testing.expectError(error.InvalidDescriptor, connectStart(-1, address));
    try std.testing.expectError(error.InvalidArgument, listen(address, .{ .backlog = 0 }));
    try std.testing.expectError(error.InvalidDescriptor, bind(-1, address));
    try std.testing.expectError(error.InvalidDescriptor, localAddress(-1));
    try std.testing.expectError(error.InvalidDescriptor, accept(-1));
    try std.testing.expectError(error.InvalidDescriptor, recv(-1, &byte));
    try std.testing.expectError(error.InvalidDescriptor, send(-1, &byte));
    try std.testing.expectError(error.InvalidDescriptor, shutdown(-1, .both));
    try std.testing.expectError(error.InvalidDescriptor, pendingError(-1));
    try std.testing.expectError(error.InvalidDescriptor, close(&fd));
    try std.testing.expectEqual(@as(i32, -2), fd);
}

test "Linux listener binds an ephemeral port and accept creates nonblocking cloexec sockets" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const address = try parseAddress("127.0.0.1", 0);
    var listener = try listen(address, .{});
    defer close(&listener) catch unreachable;
    const bound = try localAddress(listener);
    try std.testing.expect(bound.getPort() != 0);
    try std.testing.expectError(error.WouldBlock, accept(listener));

    var client = try native.createSocket(.ip4, false);
    defer close(&client) catch unreachable;
    try native.connectSocket(client, bound);

    var accepted = try accept(listener);
    defer close(&accepted.fd) catch unreachable;
    const flags = try native.descriptorFlags(accepted.fd);
    try std.testing.expect(flags.nonblocking);
    try std.testing.expect(flags.close_on_exec);
    try std.testing.expectEqual(@as(?Error, null), try pendingError(accepted.fd));
}

test "non Linux exposes the complete API and returns Unsupported" {
    if (comptime is_supported) {
        return error.SkipZigTest;
    }
    const address = try parseAddress("::1", 0);
    var byte: [1]u8 = undefined;
    var fd: i32 = -1;
    try std.testing.expectError(error.Unsupported, createSocket(.ip4));
    try std.testing.expectError(error.Unsupported, connectStart(fd, address));
    try std.testing.expectError(error.Unsupported, listen(address, .{}));
    try std.testing.expectError(error.Unsupported, bind(fd, address));
    try std.testing.expectError(error.Unsupported, localAddress(fd));
    try std.testing.expectError(error.Unsupported, accept(fd));
    try std.testing.expectError(error.Unsupported, recv(fd, &byte));
    try std.testing.expectError(error.Unsupported, send(fd, &byte));
    try std.testing.expectError(error.Unsupported, shutdown(fd, .both));
    try std.testing.expectError(error.Unsupported, pendingError(fd));
    try std.testing.expectError(error.Unsupported, close(&fd));
    try std.testing.expectEqual(@as(i32, -1), fd);
}
