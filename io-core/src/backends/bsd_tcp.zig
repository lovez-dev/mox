//! Allocation-free macOS and FreeBSD TCP primitives for an externally owned event loop.
//!
//! createSocket(), listen(), and accept() transfer descriptor ownership to the caller.
//! Their descriptors are nonblocking and close-on-exec. Other calls borrow descriptors
//! only until return. Serialize use and close, unregister from the event loop before
//! close/reuse, and never duplicate an ownership token. Flag setup uses fcntl; callers
//! must serialize socket creation/accept with fork/exec. Link libc on supported targets.
//! Addresses are returned by value, with no borrowed sockaddr storage or text.
//!
//! Each syscall is attempted once: WouldBlock and Interrupted return to the scheduler.
//! The caller owns fairness, retry, cancellation, and deadline policy. recv/send may
//! transfer a short prefix; only that prefix is initialized/consumed. A nonempty recv
//! returning zero means EOF. Empty buffers return zero without probing peer state.
//! No operation retains a buffer, allocates user memory, or starts a thread.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("bsd_abi.zig");

pub const is_supported = builtin.os.tag == .macos or builtin.os.tag == .freebsd;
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

/// Returns a new, unbound NONBLOCK|CLOEXEC TCP descriptor with SIGPIPE suppressed.
pub fn createSocket(family: Family) Error!i32 {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    const domain: i32 = switch (family) {
        .ip4 => native.c.AF.INET,
        .ip6 => native.c.AF.INET6,
    };
    var fd: i32 = @intCast(try native.result(native.c.socket(
        domain,
        native.c.SOCK.STREAM,
        native.c.IPPROTO.TCP,
    )));
    errdefer native.closeDiscard(&fd);
    try native.configure(fd);
    return fd;
}

/// A pending connection must wait for writable readiness, then query pendingError().
/// EINTR may leave a nonblocking connect in progress, so it is also pending. Never
/// call connectStart again for that attempt; close the descriptor to abandon it.
pub const ConnectStatus = enum { connected, pending };

pub fn connectStart(fd: i32, address: Address) Error!ConnectStatus {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    const encoded = native.encode(address);
    return switch (abi.errno(abi.connect(fd, @ptrCast(&encoded.storage), encoded.len))) {
        .SUCCESS => .connected,
        .INPROGRESS, .INTR => .pending,
        else => |code| native.mapError(code),
    };
}

/// Converts the errno carried by a kqueue EV_ERROR/EV_EOF record without querying
/// or clearing SO_ERROR again. Invalid errno values map to Unexpected.
pub fn errorFromCode(code: u32) Error {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    if (code == 0 or code > std.math.maxInt(u16)) return error.Unexpected;
    return native.mapError(@fromBackingInt(@intCast(@as(u16, @intCast(code)))));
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
        try native.setOption(fd, native.c.SOL.SOCKET, native.c.SO.REUSEADDR, 1);
    }
    if (address == .ip6) {
        try native.setOption(
            fd,
            native.c.IPPROTO.IPV6,
            native.c.IPV6.V6ONLY,
            @intFromBool(options.ipv6_only),
        );
    }
    try bind(fd, address);
    _ = try native.result(native.c.listen(fd, @intCast(options.backlog)));
    return fd;
}

/// Borrows an unbound socket; failure leaves it owned by the caller.
pub fn bind(fd: i32, address: Address) Error!void {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    const encoded = native.encode(address);
    _ = try native.result(native.c.bind(fd, @ptrCast(&encoded.storage), encoded.len));
}

pub fn localAddress(fd: i32) Error!Address {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    var storage: native.c.sockaddr.storage = undefined;
    var len: native.c.socklen_t = @sizeOf(@TypeOf(storage));
    _ = try native.result(native.c.getsockname(fd, @ptrCast(&storage), &len));
    return native.decode(&storage, len);
}

/// Accepts one connection, then sets NONBLOCK|CLOEXEC independently of inheritance.
/// Configuration or address decoding failure closes the new fd before returning.
/// ConnectionAborted and TransientNetworkError may be transient; the caller's fairness
/// budget must include failed accept attempts, and the caller decides whether to retry.
pub fn accept(fd: i32) Error!Accepted {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    var storage: native.c.sockaddr.storage = undefined;
    var len: native.c.socklen_t = @sizeOf(@TypeOf(storage));
    var accepted_fd: i32 = @intCast(try native.acceptResult(native.c.accept(
        fd,
        @ptrCast(&storage),
        &len,
    )));
    errdefer native.closeDiscard(&accepted_fd);
    try native.configure(accepted_fd);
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
    return native.result(native.c.recvfrom(
        fd,
        buffer.ptr,
        buffer.len,
        native.c.MSG.DONTWAIT,
        null,
        null,
    ));
}

/// Borrows immutable bytes until return. MSG_NOSIGNAL prevents SIGPIPE termination;
/// created and accepted Apple sockets also have SO_NOSIGPIPE explicitly enabled.
pub fn send(fd: i32, bytes: []const u8) Error!usize {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    if (bytes.len == 0) {
        return 0;
    }
    return native.result(native.c.sendto(
        fd,
        bytes.ptr,
        bytes.len,
        native.c.MSG.NOSIGNAL | native.c.MSG.DONTWAIT,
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
        .recv => native.c.SHUT.RD,
        .send => native.c.SHUT.WR,
        .both => native.c.SHUT.RDWR,
    };
    _ = try native.result(native.c.shutdown(fd, direction));
}

/// Returns and CLEARS SO_ERROR. null means no pending error; the error-union failure
/// describes the query itself. Readiness code must consume this value only once.
pub fn pendingError(fd: i32) Error!?Error {
    if (comptime !is_supported) {
        return error.Unsupported;
    }
    try validateFd(fd);
    var code: i32 = 0;
    var len: native.c.socklen_t = @sizeOf(i32);
    _ = try native.result(native.c.getsockopt(
        fd,
        native.c.SOL.SOCKET,
        native.c.SO.ERROR,
        &code,
        &len,
    ));
    if (len != @sizeOf(i32) or code < 0 or code > std.math.maxInt(u16)) {
        return error.Unexpected;
    }
    if (code == 0) {
        return null;
    }
    return native.mapError(@fromBackingInt(@intCast(@as(u16, @intCast(code)))));
}

/// Consumes *fd and sets it to -1 before close, including when close returns an error.
/// -1 is already closed and succeeds. Never retry close, including after EINTR: the
/// descriptor state can be ambiguous and a retry risks closing a reused descriptor.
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
    _ = try native.result(native.c.close(owned));
}

fn validateFd(fd: i32) Error!void {
    if (fd < 0) {
        return error.InvalidDescriptor;
    }
}

const native = if (is_supported) struct {
    const c = abi;
    const Encoded = struct {
        storage: c.sockaddr.storage,
        len: c.socklen_t,
    };

    fn encode(address: Address) Encoded {
        var encoded: Encoded = .{ .storage = std.mem.zeroes(c.sockaddr.storage), .len = 0 };
        switch (address) {
            .ip4 => |ip| {
                const value: c.sockaddr.in = .{
                    .port = std.mem.nativeToBig(u16, ip.port),
                    .addr = @bitCast(ip.bytes),
                };
                @as(*c.sockaddr.in, @ptrCast(&encoded.storage)).* = value;
                encoded.len = @sizeOf(@TypeOf(value));
            },
            .ip6 => |ip| {
                const value: c.sockaddr.in6 = .{
                    .port = std.mem.nativeToBig(u16, ip.port),
                    .flowinfo = ip.flow,
                    .addr = ip.bytes,
                    .scope_id = ip.interface.index,
                };
                @as(*c.sockaddr.in6, @ptrCast(&encoded.storage)).* = value;
                encoded.len = @sizeOf(@TypeOf(value));
            },
        }
        return encoded;
    }

    fn decode(storage: *const c.sockaddr.storage, len: c.socklen_t) Error!Address {
        // BSD sockaddr starts with a length byte followed by the family byte.
        if (len < 2 or len > @sizeOf(c.sockaddr.storage)) {
            return error.InvalidAddress;
        }
        if (storage.len < 2 or storage.len > len) {
            return error.InvalidAddress;
        }
        switch (storage.family) {
            c.AF.INET => {
                if (storage.len < @sizeOf(c.sockaddr.in)) {
                    return error.InvalidAddress;
                }
                const ip: *const c.sockaddr.in = @ptrCast(storage);
                return .{ .ip4 = .{
                    .bytes = @bitCast(ip.addr),
                    .port = std.mem.bigToNative(u16, ip.port),
                } };
            },
            c.AF.INET6 => {
                if (storage.len < @sizeOf(c.sockaddr.in6)) {
                    return error.InvalidAddress;
                }
                const ip: *const c.sockaddr.in6 = @ptrCast(storage);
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

    fn configure(fd: i32) Error!void {
        const status_raw: u32 = @intCast(try result(c.fcntl(fd, c.F.GETFL)));
        var status: c.O = @bitCast(status_raw);
        status.NONBLOCK = true;
        _ = try result(c.fcntlArg(fd, c.F.SETFL, @as(c_int, @bitCast(status))));

        const descriptor_flags: c_int = @intCast(try result(c.fcntl(fd, c.F.GETFD)));
        _ = try result(c.fcntlArg(fd, c.F.SETFD, descriptor_flags | @as(c_int, c.FD_CLOEXEC)));
        if (comptime builtin.os.tag == .macos) {
            try setOption(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, 1);
        }
    }

    fn setOption(fd: i32, level: i32, option: i32, value: i32) Error!void {
        _ = try result(c.setsockopt(fd, level, option, &value, @sizeOf(i32)));
    }

    fn closeDiscard(fd: *i32) void {
        // Construction cleanup consumes ownership even if its one close call fails.
        const owned = fd.*;
        fd.* = invalid_fd;
        _ = c.close(owned);
    }

    fn result(raw: isize) Error!usize {
        const code = c.errno(raw);
        if (code == .SUCCESS) {
            return @intCast(raw);
        }
        return mapError(code);
    }

    fn acceptResult(raw: c_int) Error!usize {
        const code = c.errno(raw);
        if (code == .SUCCESS) {
            return @intCast(raw);
        }
        return mapAcceptError(code);
    }

    fn mapAcceptError(code: c.E) Error {
        return switch (code) {
            .NETDOWN, .NETUNREACH, .HOSTDOWN, .HOSTUNREACH => error.TransientNetworkError,
            .NOPROTOOPT, .OPNOTSUPP, .PROTO => error.TransientNetworkError,
            else => mapError(code),
        };
    }

    fn mapError(code: c.E) Error {
        return switch (code) {
            // EWOULDBLOCK is the same value as EAGAIN on both supported platforms.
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

    fn expectFlags(fd: i32) !void {
        const raw: u32 = @intCast(try result(c.fcntl(fd, c.F.GETFL)));
        const status: c.O = @bitCast(raw);
        const descriptor_flags = try result(c.fcntl(fd, c.F.GETFD));
        try std.testing.expect(status.NONBLOCK);
        try std.testing.expect(descriptor_flags & @as(usize, c.FD_CLOEXEC) != 0);

        if (comptime builtin.os.tag == .macos) {
            var enabled: i32 = 0;
            var len: c.socklen_t = @sizeOf(i32);
            _ = try result(c.getsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &enabled, &len));
            try std.testing.expectEqual(@as(c.socklen_t, @sizeOf(i32)), len);
            try std.testing.expectEqual(@as(i32, 1), enabled);
        }
    }

    fn waitReady(fd: i32, events: i16) !void {
        var descriptors = [_]c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 1), try result(c.poll(&descriptors, 1, 2000)));
        try std.testing.expect(descriptors[0].revents & (events | c.POLL.HUP) != 0);
        try std.testing.expect(descriptors[0].revents & (c.POLL.ERR | c.POLL.NVAL) == 0);
    }

    fn testLoopback(address: Address) !void {
        var listener = try listen(address, .{});
        defer close(&listener) catch unreachable;
        try expectFlags(listener);
        const bound = try localAddress(listener);
        try std.testing.expect(bound.getPort() != 0);
        var expected_bound = address;
        expected_bound.setPort(bound.getPort());
        try std.testing.expectEqualDeep(expected_bound, bound);
        try std.testing.expectError(error.WouldBlock, accept(listener));

        var client = try createSocket(switch (address) {
            .ip4 => .ip4,
            .ip6 => .ip6,
        });
        defer close(&client) catch unreachable;
        try expectFlags(client);
        try bind(client, address);
        const client_bound = try localAddress(client);
        try std.testing.expect(client_bound.getPort() != 0);

        const encoded = encode(bound);
        const connect_code = c.errno(c.connect(client, @ptrCast(&encoded.storage), encoded.len));
        switch (connect_code) {
            .SUCCESS, .INPROGRESS => {},
            else => return mapError(connect_code),
        }
        try waitReady(client, c.POLL.OUT);
        try std.testing.expectEqual(@as(?Error, null), try pendingError(client));
        try waitReady(listener, c.POLL.IN);

        // Prove accept configures its own flags rather than relying on inheritance.
        const listener_raw: u32 = @intCast(try result(c.fcntl(listener, c.F.GETFL)));
        var listener_status: c.O = @bitCast(listener_raw);
        listener_status.NONBLOCK = false;
        _ = try result(c.fcntlArg(listener, c.F.SETFL, @as(c_int, @bitCast(listener_status))));
        const listener_descriptor_flags: c_int = @intCast(try result(c.fcntl(listener, c.F.GETFD)));
        _ = try result(c.fcntlArg(
            listener,
            c.F.SETFD,
            listener_descriptor_flags & ~@as(c_int, c.FD_CLOEXEC),
        ));

        var accepted = try accept(listener);
        defer close(&accepted.fd) catch unreachable;
        try expectFlags(accepted.fd);
        try std.testing.expectEqualDeep(client_bound, accepted.peer);
        try std.testing.expectEqualDeep(bound, try localAddress(accepted.fd));
        try std.testing.expectEqual(@as(?Error, null), try pendingError(accepted.fd));

        var byte: [1]u8 = undefined;
        try std.testing.expectError(error.WouldBlock, recv(accepted.fd, &byte));
        try std.testing.expectEqual(@as(usize, 0), try recv(accepted.fd, byte[0..0]));
        try std.testing.expectEqual(@as(usize, 0), try send(accepted.fd, ""));
        try std.testing.expectEqual(@as(usize, 1), try send(client, "q"));
        try waitReady(accepted.fd, c.POLL.IN);
        try std.testing.expectEqual(@as(usize, 1), try recv(accepted.fd, &byte));
        try std.testing.expectEqual(@as(u8, 'q'), byte[0]);

        try std.testing.expectEqual(@as(usize, 1), try send(accepted.fd, "a"));
        try waitReady(client, c.POLL.IN);
        try std.testing.expectEqual(@as(usize, 1), try recv(client, &byte));
        try std.testing.expectEqual(@as(u8, 'a'), byte[0]);

        try shutdown(client, .send);
        try std.testing.expectError(error.BrokenPipe, send(client, "x"));
        try waitReady(accepted.fd, c.POLL.IN);
        try std.testing.expectEqual(@as(usize, 0), try recv(accepted.fd, &byte));

        // Exercise SHUT_RD before the peer sends its FIN. After both FINs, FreeBSD
        // may already consider the client disconnected and return ENOTCONN.
        try shutdown(client, .recv);
        shutdown(accepted.fd, .both) catch |err| switch (err) {
            // Darwin can report ENOTCONN after observing the peer's send-half EOF.
            error.NotConnected => {},
            else => return err,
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

test "BSD address encoding preserves IPv4 and scoped IPv6 values and lengths" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const ip4 = try parseAddress("192.0.2.15", 49152);
    var ip6 = try parseAddress("fe80::1234", 54321);
    ip6.ip6.flow = 0x12345;
    ip6.ip6.interface.index = 7;
    const encoded4 = native.encode(ip4);
    const encoded6 = native.encode(ip6);

    try std.testing.expectEqual(@as(u8, @sizeOf(native.c.sockaddr.in)), encoded4.storage.len);
    try std.testing.expectEqual(@as(u8, @sizeOf(native.c.sockaddr.in6)), encoded6.storage.len);
    try std.testing.expectEqualDeep(ip4, try native.decode(&encoded4.storage, encoded4.len));
    try std.testing.expectEqualDeep(ip6, try native.decode(&encoded6.storage, encoded6.len));
    try std.testing.expectError(error.InvalidAddress, native.decode(&encoded6.storage, 1));
    try std.testing.expectError(error.InvalidAddress, native.decode(&encoded6.storage, 2));
    try std.testing.expectError(error.InvalidAddress, native.decode(&encoded4.storage, 129));

    var malformed = encoded6;
    malformed.storage.len = 2;
    try std.testing.expectError(
        error.InvalidAddress,
        native.decode(&malformed.storage, malformed.len),
    );
    malformed.storage.len = @intCast(malformed.len);
    malformed.storage.family = native.c.AF.UNIX;
    try std.testing.expectError(
        error.InvalidAddress,
        native.decode(&malformed.storage, malformed.len),
    );
}

test "BSD errors retain retry and peer failure distinctions" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectEqual(@as(usize, 23), try native.result(23));
    try std.testing.expectEqual(error.WouldBlock, native.mapError(.AGAIN));
    try std.testing.expectEqual(error.Interrupted, native.mapError(.INTR));
    try std.testing.expectEqual(error.BrokenPipe, native.mapError(.PIPE));
    try std.testing.expectEqual(error.ConnectionReset, native.mapError(.CONNRESET));
    try std.testing.expectEqual(error.ConnectionRefused, native.mapError(.CONNREFUSED));
    try std.testing.expectEqual(error.NotConnected, native.mapError(.NOTCONN));
    try std.testing.expectEqual(error.ResourceLimit, native.mapError(.MFILE));
    try std.testing.expectEqual(error.SystemResources, native.mapError(.NOBUFS));
    try std.testing.expectEqual(error.Unexpected, native.mapError(.IO));
}

test "BSD accept classifies pending network failures as retryable" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const codes = [_]native.c.E{
        .NETDOWN,
        .NETUNREACH,
        .HOSTDOWN,
        .HOSTUNREACH,
        .NOPROTOOPT,
        .OPNOTSUPP,
        .PROTO,
    };
    for (codes) |code| {
        try std.testing.expectEqual(error.TransientNetworkError, native.mapAcceptError(code));
    }
    try std.testing.expectEqual(error.ConnectionAborted, native.mapAcceptError(.CONNABORTED));
    try std.testing.expectEqual(error.WouldBlock, native.mapAcceptError(.AGAIN));
    try std.testing.expectEqual(error.Interrupted, native.mapAcceptError(.INTR));
}

test "BSD rejects invalid descriptors and backlog before attempting socket operations" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    const address = try parseAddress("127.0.0.1", 0);
    var byte: [1]u8 = undefined;
    var fd: i32 = -2;
    try std.testing.expectError(error.InvalidArgument, listen(address, .{ .backlog = 0 }));
    try std.testing.expectError(error.InvalidArgument, listen(address, .{ .backlog = 0x80000000 }));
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

test "BSD IPv4 loopback binds ephemeral ports and exchanges bytes with safe socket flags" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    try native.testLoopback(try parseAddress("127.0.0.1", 0));
}

test "BSD IPv6 loopback binds ephemeral ports and exchanges bytes with safe socket flags" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    try native.testLoopback(try parseAddress("::1", 0));
}

test "BSD close consumes ownership on success and syscall failure" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var fd = try createSocket(.ip4);
    try close(&fd);
    try std.testing.expectEqual(invalid_fd, fd);
    try close(&fd);

    // No descriptor-creating calls intervene between the raw close and the API call.
    fd = try createSocket(.ip4);
    _ = try native.result(native.c.close(fd));
    try std.testing.expectError(error.InvalidDescriptor, close(&fd));
    try std.testing.expectEqual(invalid_fd, fd);
}

test "non BSD targets expose the complete API and return Unsupported without consuming fd" {
    if (comptime is_supported) {
        return error.SkipZigTest;
    }
    const address = try parseAddress("::1", 0);
    var byte: [1]u8 = undefined;
    var fd: i32 = 123;
    try std.testing.expectError(error.Unsupported, createSocket(.ip4));
    try std.testing.expectError(error.Unsupported, createSocket(.ip6));
    try std.testing.expectError(error.Unsupported, connectStart(fd, address));
    try std.testing.expectEqual(error.Unsupported, errorFromCode(61));
    try std.testing.expectError(error.Unsupported, listen(address, .{}));
    try std.testing.expectError(error.Unsupported, bind(fd, address));
    try std.testing.expectError(error.Unsupported, localAddress(fd));
    try std.testing.expectError(error.Unsupported, accept(fd));
    try std.testing.expectError(error.Unsupported, recv(fd, &byte));
    try std.testing.expectError(error.Unsupported, send(fd, &byte));
    try std.testing.expectError(error.Unsupported, shutdown(fd, .both));
    try std.testing.expectError(error.Unsupported, pendingError(fd));
    try std.testing.expectError(error.Unsupported, close(&fd));
    try std.testing.expectEqual(@as(i32, 123), fd);
}
