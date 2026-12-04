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
    const domain: u32 = switch (family) {
        .ip4 => native.linux.AF.INET,
        .ip6 => native.linux.AF.INET6,
    };
    return @intCast(try native.result(native.linux.socket(
        domain,
        native.linux.SOCK.STREAM | native.linux.SOCK.NONBLOCK | native.linux.SOCK.CLOEXEC,
        native.linux.IPPROTO.TCP,
    )));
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
    var fd = try createSocket(switch (address) {
        .ip4 => .ip4,
        .ip6 => .ip6,
    });
    errdefer native.closeDiscard(&fd);

    if (options.reuse_address) {
        try native.setOption(fd, native.linux.SOL.SOCKET, native.linux.SO.REUSEADDR, 1);
    }
    if (address == .ip6) {
        try native.setOption(
            fd,
            native.linux.SOL.IPV6,
            native.linux.IPV6.V6ONLY,
            @intFromBool(options.ipv6_only),
        );
    }
    try bind(fd, address);
    _ = try native.result(native.linux.listen(fd, options.backlog));
    return fd;
}

/// Borrows an unbound socket; failure leaves it owned by the caller.
pub fn bind(fd: i32, address: Address) Error!void {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    const encoded = native.encode(address);
    _ = try native.result(native.linux.bind(fd, @ptrCast(&encoded.storage), encoded.len));
}

pub fn localAddress(fd: i32) Error!Address {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    var storage: native.linux.sockaddr.storage = undefined;
    var len: native.linux.socklen_t = @sizeOf(@TypeOf(storage));
    _ = try native.result(native.linux.getsockname(fd, @ptrCast(&storage), &len));
    return native.decode(&storage, len);
}

/// Accepts one connection with NONBLOCK|CLOEXEC, regardless of listener inheritance.
/// `ConnectionAborted` and `TransientNetworkError` may be transient; retry policy belongs to
/// the caller, whose fairness budget must include failed accept attempts.
pub fn accept(fd: i32) Error!Accepted {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    var storage: native.linux.sockaddr.storage = undefined;
    var len: native.linux.socklen_t = @sizeOf(@TypeOf(storage));
    var accepted_fd: i32 = @intCast(try native.acceptResult(native.linux.accept4(
        fd,
        @ptrCast(&storage),
        &len,
        native.linux.SOCK.NONBLOCK | native.linux.SOCK.CLOEXEC,
    )));
    errdefer native.closeDiscard(&accepted_fd);
    return .{ .fd = accepted_fd, .peer = try native.decode(&storage, len) };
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
    return native.result(native.linux.recvfrom(
        fd,
        buffer.ptr,
        buffer.len,
        native.linux.MSG.DONTWAIT,
        null,
        null,
    ));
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
    return native.result(native.linux.sendto(
        fd,
        bytes.ptr,
        bytes.len,
        native.linux.MSG.NOSIGNAL | native.linux.MSG.DONTWAIT,
        null,
        0,
    ));
}

/// Shuts down a direction without relinquishing descriptor ownership.
pub fn shutdown(fd: i32, how: ShutdownHow) Error!void {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    const direction: i32 = switch (how) {
        .recv => native.linux.SHUT.RD,
        .send => native.linux.SHUT.WR,
        .both => native.linux.SHUT.RDWR,
    };
    _ = try native.result(native.linux.shutdown(fd, direction));
}

/// Returns and CLEARS SO_ERROR. null means no pending error; the error-union failure
/// describes the query itself. Readiness code must consume this value only once.
pub fn pendingError(fd: i32) Error!?Error {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    var code: i32 = 0;
    var len: native.linux.socklen_t = @sizeOf(i32);
    _ = try native.result(native.linux.getsockopt(
        fd,
        native.linux.SOL.SOCKET,
        native.linux.SO.ERROR,
        std.mem.asBytes(&code).ptr,
        &len,
    ));
    if (len != @sizeOf(i32) or code < 0 or code > std.math.maxInt(u16)) {
        return error.Unexpected;
    }
    if (code == 0) {
        return null;
    }
    return native.mapError(@fromBackingInt(@intCast(code)));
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
    _ = try native.result(native.linux.close(owned));
}

fn validateFd(fd: i32) Error!void {
    if (fd < 0) {
        return error.InvalidDescriptor;
    }
}

const native = if (is_supported) struct {
    const linux = std.os.linux;
    const Encoded = struct {
        storage: linux.sockaddr.storage,
        len: linux.socklen_t,
    };

    fn encode(address: Address) Encoded {
        var encoded: Encoded = .{ .storage = std.mem.zeroes(linux.sockaddr.storage), .len = 0 };
        switch (address) {
            .ip4 => |ip| {
                const value: linux.sockaddr.in = .{
                    .port = std.mem.nativeToBig(u16, ip.port),
                    .addr = @bitCast(ip.bytes),
                };
                @as(*linux.sockaddr.in, @ptrCast(&encoded.storage)).* = value;
                encoded.len = @sizeOf(@TypeOf(value));
            },
            .ip6 => |ip| {
                const value: linux.sockaddr.in6 = .{
                    .port = std.mem.nativeToBig(u16, ip.port),
                    .flowinfo = ip.flow,
                    .addr = ip.bytes,
                    .scope_id = ip.interface.index,
                };
                @as(*linux.sockaddr.in6, @ptrCast(&encoded.storage)).* = value;
                encoded.len = @sizeOf(@TypeOf(value));
            },
        }
        return encoded;
    }

    fn decode(storage: *const linux.sockaddr.storage, len: linux.socklen_t) Error!Address {
        if (len < @sizeOf(linux.sa_family_t) or len > @sizeOf(linux.sockaddr.storage)) {
            return error.InvalidAddress;
        }
        switch (storage.family) {
            linux.AF.INET => {
                if (len < @sizeOf(linux.sockaddr.in)) {
                    return error.InvalidAddress;
                }
                const ip: *const linux.sockaddr.in = @ptrCast(storage);
                return .{ .ip4 = .{
                    .bytes = @bitCast(ip.addr),
                    .port = std.mem.bigToNative(u16, ip.port),
                } };
            },
            linux.AF.INET6 => {
                if (len < @sizeOf(linux.sockaddr.in6)) {
                    return error.InvalidAddress;
                }
                const ip: *const linux.sockaddr.in6 = @ptrCast(storage);
                return .{ .ip6 = .{
                    .bytes = ip.addr,
                    .port = std.mem.bigToNative(u16, ip.port),
                    .flow = ip.flowinfo,
                    .interface = .{ .index = ip.scope_id },
                } };
            },
            else => return error.InvalidAddress,
        }
    }

    fn setOption(fd: i32, level: i32, option: u32, value: i32) Error!void {
        _ = try result(linux.setsockopt(
            fd,
            level,
            option,
            std.mem.asBytes(&value).ptr,
            @sizeOf(i32),
        ));
    }

    fn closeDiscard(fd: *i32) void {
        // Construction cleanup has no resource left to recover if close reports an error.
        const owned = fd.*;
        fd.* = invalid_fd;
        _ = linux.close(owned);
    }

    fn result(raw: usize) Error!usize {
        const code = linux.errno(raw);
        if (code == .SUCCESS) {
            return raw;
        }
        return mapError(code);
    }

    fn acceptResult(raw: usize) Error!usize {
        const code = linux.errno(raw);
        if (code == .SUCCESS) return raw;
        return mapAcceptError(code);
    }

    fn mapAcceptError(code: linux.E) Error {
        return switch (code) {
            .NETDOWN, .NETUNREACH, .HOSTDOWN, .HOSTUNREACH => error.TransientNetworkError,
            .NONET, .NOPROTOOPT, .OPNOTSUPP, .PROTO => error.TransientNetworkError,
            else => mapError(code),
        };
    }

    fn mapError(code: linux.E) Error {
        return switch (code) {
            .AGAIN => error.WouldBlock,
            .INTR => error.Interrupted,
            .BADF, .NOTSOCK => error.InvalidDescriptor,
            .INVAL => error.InvalidArgument,
            .ACCES, .PERM => error.AccessDenied,
            .ADDRINUSE => error.AddressInUse,
            .ADDRNOTAVAIL => error.AddressNotAvailable,
            .CONNABORTED => error.ConnectionAborted,
            .CONNRESET => error.ConnectionReset,
            .CONNREFUSED => error.ConnectionRefused,
            .NOTCONN => error.NotConnected,
            .PIPE, .SHUTDOWN => error.BrokenPipe,
            .NETDOWN => error.NetworkDown,
            .NETUNREACH => error.NetworkUnreachable,
            .HOSTUNREACH => error.HostUnreachable,
            .TIMEDOUT => error.TimedOut,
            .MFILE, .NFILE => error.ResourceLimit,
            .NOMEM, .NOBUFS => error.SystemResources,
            .NOSYS, .AFNOSUPPORT, .PROTONOSUPPORT, .OPNOTSUPP => error.Unsupported,
            else => error.Unexpected,
        };
    }
} else struct {};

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

test "Linux address encoding preserves IPv4 and scoped IPv6 values" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const ip4 = try parseAddress("192.0.2.15", 49152);
    var ip6 = try parseAddress("fe80::1234", 54321);
    ip6.ip6.flow = 0x12345;
    ip6.ip6.interface.index = 7;
    const encoded4 = native.encode(ip4);
    const encoded6 = native.encode(ip6);

    try std.testing.expectEqualDeep(ip4, try native.decode(&encoded4.storage, encoded4.len));
    try std.testing.expectEqualDeep(ip6, try native.decode(&encoded6.storage, encoded6.len));
    try std.testing.expectError(error.InvalidAddress, native.decode(&encoded6.storage, 2));
}

test "Linux raw errors retain retry and peer failure distinctions" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const again: usize = @bitCast(-@as(isize, @backingInt(native.linux.E.AGAIN)));
    const interrupted: usize = @bitCast(-@as(isize, @backingInt(native.linux.E.INTR)));

    try std.testing.expectError(error.WouldBlock, native.result(again));
    try std.testing.expectError(error.Interrupted, native.result(interrupted));
    try std.testing.expectEqual(@as(usize, 23), try native.result(23));
    try std.testing.expectEqual(error.BrokenPipe, native.mapError(.PIPE));
    try std.testing.expectEqual(error.ConnectionReset, native.mapError(.CONNRESET));
}

test "accept classifies pending network failures as retryable" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const codes = [_]native.linux.E{
        .NETDOWN,
        .NETUNREACH,
        .HOSTDOWN,
        .HOSTUNREACH,
        .NONET,
        .NOPROTOOPT,
        .OPNOTSUPP,
        .PROTO,
    };
    for (codes) |code| {
        try std.testing.expectEqual(error.TransientNetworkError, native.mapAcceptError(code));
    }
    try std.testing.expectEqual(error.ConnectionAborted, native.mapAcceptError(.CONNABORTED));
}

test "Linux rejects invalid descriptors before attempting socket operations" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const address = try parseAddress("127.0.0.1", 0);
    var byte: [1]u8 = undefined;
    var fd: i32 = -2;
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
    const linux = std.os.linux;
    const address = try parseAddress("127.0.0.1", 0);
    var listener = try listen(address, .{});
    defer close(&listener) catch unreachable;
    const bound = try localAddress(listener);
    try std.testing.expect(bound.getPort() != 0);
    try std.testing.expectError(error.WouldBlock, accept(listener));

    const client_raw = try native.result(linux.socket(
        linux.AF.INET,
        linux.SOCK.STREAM | linux.SOCK.CLOEXEC,
        linux.IPPROTO.TCP,
    ));
    var client: i32 = @intCast(client_raw);
    defer close(&client) catch unreachable;
    const encoded = native.encode(bound);
    _ = try native.result(linux.connect(client, @ptrCast(&encoded.storage), encoded.len));

    var accepted = try accept(listener);
    defer close(&accepted.fd) catch unreachable;
    const status_flags_raw = try native.result(linux.fcntl(accepted.fd, linux.F.GETFL, 0));
    const status_flags: linux.O = @bitCast(@as(u32, @intCast(status_flags_raw)));
    const descriptor_flags = try native.result(linux.fcntl(accepted.fd, linux.F.GETFD, 0));
    try std.testing.expect(status_flags.NONBLOCK);
    try std.testing.expect(descriptor_flags & @as(usize, @intCast(linux.FD_CLOEXEC)) != 0);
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
