//! Portable UDP datagram operations built on a caller-supplied `std.Io`.
//!
//! This module owns no runtime, thread, allocator, or operating-system backend.
//! `UdpSocket` retains the supplied `std.Io` value; its implementation userdata
//! must remain valid until the socket is closed. Callers must serialize operations
//! on a socket and must not close it while send or receive is in progress.

const std = @import("std");
const net = std.Io.net;

/// IP endpoint address. Parsing accepts numeric IPv4 or IPv6 literals, not hostnames.
pub const Address = net.IpAddress;

/// Maximum payload representable by UDP's 16-bit length field, excluding its 8-byte header; address
/// families and providers may impose smaller limits.
pub const max_datagram_size: usize = std.math.maxInt(u16) - 8;

/// Parse a numeric IP literal and attach a host-order port.
/// Scoped IPv6 addresses and hostnames require a separate resolver and are not accepted here.
pub fn parseAddress(text: []const u8, port: u16) error{InvalidAddress}!Address {
    return Address.parse(text, port) catch error.InvalidAddress;
}

/// Socket options forwarded to the standard library's datagram bind operation.
pub const BindOptions = struct {
    /// Restrict an IPv6 socket to IPv6 traffic. `null` leaves the OS default unchanged.
    ip6_only: ?bool = null,
    /// Permit sending to broadcast destinations.
    allow_broadcast: bool = false,
};

/// One received datagram. `bytes` aliases the caller's receive buffer and remains
/// valid only until that buffer is modified, reused, or released. A truncated
/// datagram contains only the received prefix and has `truncated = true`.
pub const Datagram = struct {
    /// Sender address and source port reported by the socket API.
    source: Address,
    /// Destination is unavailable from the portable `std.Io` receive operation.
    destination: ?Address,
    /// Borrowed prefix of the received datagram in the caller-provided buffer.
    bytes: []u8,
    /// True when the OS reports that the datagram exceeded the receive buffer.
    truncated: bool,
};

/// A bound UDP socket. The socket and its retained `std.Io` must not be copied
/// after initialization; use one owner and serialize its operations. `close` is
/// explicit and idempotent. The caller owns the `std.Io` implementation and must
/// keep its userdata alive through close.
pub const UdpSocket = struct {
    io: std.Io,
    socket: ?net.Socket,

    pub const BindError = net.IpAddress.BindError || error{InvalidBindOptions};
    pub const SendError = net.Socket.SendError || error{ Closed, DatagramTooLarge };
    pub const ReceiveError = net.Socket.ReceiveError || error{ Closed, DatagramTruncated, InvalidBufferCapacity };

    /// Bind a UDP socket to `address`. Port zero requests an ephemeral port;
    /// `localAddress` returns the address selected by the system.
    pub fn bind(io: std.Io, address: Address, options: BindOptions) BindError!UdpSocket {
        try validateBindOptions(address, options);

        const socket = try Address.bind(&address, io, .{
            .mode = .dgram,
            .protocol = .udp,
            .ip6_only = options.ip6_only,
            .allow_broadcast = options.allow_broadcast,
        });
        return .{ .io = io, .socket = socket };
    }

    /// Return the bound address, including an OS-assigned port when bound to port zero.
    pub fn localAddress(self: *const UdpSocket) error{Closed}!Address {
        const socket = self.socket orelse return error.Closed;
        return socket.address;
    }

    /// Send exactly one datagram. The input bytes are borrowed only for this
    /// synchronous call and are not retained after it returns.
    pub fn send(
        self: *const UdpSocket,
        destination: Address,
        bytes: []const u8,
    ) SendError!void {
        try validateDatagramLength(bytes.len);
        const socket = self.socket orelse return error.Closed;
        socket.send(self.io, &destination, bytes) catch |err| return mapSendError(err);
    }

    /// Receive one datagram into caller-owned storage. A zero-capacity buffer is
    /// rejected; buffers larger than the maximum UDP payload are rejected as well.
    /// When the provider reports truncation, it returns the received prefix and flag.
    /// Backends that only report an oversized datagram as an error return
    /// `error.DatagramTruncated`; that packet cannot be recovered by this call.
    pub fn receive(self: *const UdpSocket, buffer: []u8) ReceiveError!Datagram {
        try validateReceiveBuffer(buffer.len);
        const socket = self.socket orelse return error.Closed;
        const incoming = socket.receive(self.io, buffer) catch |err| return mapReceiveError(err);
        return .{
            .source = incoming.from,
            .destination = null,
            .bytes = incoming.data,
            .truncated = incoming.flags.trunc,
        };
    }

    /// Close the socket. Repeated calls are harmless. Do not race close with I/O.
    pub fn close(self: *UdpSocket) void {
        if (self.socket) |socket| {
            socket.close(self.io);
            self.socket = null;
        }
    }
};

fn validateBindOptions(address: Address, options: BindOptions) error{InvalidBindOptions}!void {
    if (options.ip6_only != null and address != .ip6) return error.InvalidBindOptions;
}

fn mapSendError(err: net.Socket.SendError) UdpSocket.SendError {
    return switch (err) {
        error.MessageOversize => error.DatagramTooLarge,
        else => err,
    };
}

fn mapReceiveError(err: net.Socket.ReceiveError) UdpSocket.ReceiveError {
    return switch (err) {
        error.MessageOversize => error.DatagramTruncated,
        else => err,
    };
}

fn validateReceiveBuffer(capacity: usize) error{InvalidBufferCapacity}!void {
    if (capacity == 0 or capacity > max_datagram_size) return error.InvalidBufferCapacity;
}

fn validateDatagramLength(length: usize) error{DatagramTooLarge}!void {
    if (length > max_datagram_size) return error.DatagramTooLarge;
}

test "parseAddress accepts IPv4 and IPv6 literals with their ports" {
    const ipv4 = try parseAddress("127.0.0.1", 8080);
    const expected_ipv4 = try Address.parse("127.0.0.1", 8080);
    try std.testing.expect(Address.eql(&ipv4, &expected_ipv4));
    try std.testing.expectEqual(@as(u16, 8080), ipv4.getPort());

    const ipv6 = try parseAddress("::1", 53);
    const expected_ipv6 = try Address.parse("::1", 53);
    try std.testing.expect(Address.eql(&ipv6, &expected_ipv6));
    try std.testing.expectEqual(@as(u16, 53), ipv6.getPort());
}

test "parseAddress rejects hostnames and malformed literals" {
    try std.testing.expectError(error.InvalidAddress, parseAddress("localhost", 80));
    try std.testing.expectError(error.InvalidAddress, parseAddress("300.1.1.1", 80));
    try std.testing.expectError(error.InvalidAddress, parseAddress("2001:::1", 80));
}

test "receive capacity rejects empty and protocol-oversized buffers" {
    try std.testing.expectError(error.InvalidBufferCapacity, validateReceiveBuffer(0));
    try std.testing.expectError(
        error.InvalidBufferCapacity,
        validateReceiveBuffer(max_datagram_size + 1),
    );
    try validateReceiveBuffer(1);
    try validateReceiveBuffer(max_datagram_size);
}

test "send length allows empty datagrams and rejects oversized payloads" {
    try validateDatagramLength(0);
    try validateDatagramLength(max_datagram_size);
    try std.testing.expectError(
        error.DatagramTooLarge,
        validateDatagramLength(max_datagram_size + 1),
    );
}
test "IPv4 bind rejects an IPv6-only option" {
    const address = try parseAddress("127.0.0.1", 0);
    try std.testing.expectError(
        error.InvalidBindOptions,
        validateBindOptions(address, .{ .ip6_only = true }),
    );
}

test "oversize operation errors remain explicit" {
    try std.testing.expect(mapSendError(error.MessageOversize) == error.DatagramTooLarge);
    try std.testing.expect(mapReceiveError(error.MessageOversize) == error.DatagramTruncated);
}

test "public socket methods match the std.Io UDP API" {
    const send_fn: *const fn (*const UdpSocket, Address, []const u8) UdpSocket.SendError!void =
        UdpSocket.send;
    const receive_fn: *const fn (*const UdpSocket, []u8) UdpSocket.ReceiveError!Datagram =
        UdpSocket.receive;
    const close_fn: *const fn (*UdpSocket) void = UdpSocket.close;
    const local_address_fn: *const fn (*const UdpSocket) error{Closed}!Address =
        UdpSocket.localAddress;
    _ = .{ send_fn, receive_fn, close_fn, local_address_fn };
}
