//! Explicit TCP transport over a caller-owned `std.Io` implementation.
//!
//! Every operation takes the same I/O provider that created the socket. This module owns
//! no runtime, threads, allocator, queues, or buffering. Calls may suspend or block according
//! to the provider. Cancellation and backend errors are returned without being discarded.
//!
//! Live listeners and streams have one owner: do not copy them. Transfer a stream with
//! `take`; pass pointers for borrowing. Serialize operations on each wrapper, including
//! close, and finish pending operations before closing or moving it. The I/O provider must
//! outlive its sockets. A separate higher-level runtime may provide concurrent ownership.

const std = @import("std");
const Io = std.Io;
const net = Io.net;

/// Numeric IPv4/IPv6 addresses, including ports. Use `parse`, `parseLiteral`, and `{f}`
/// formatting from `std.Io.net.IpAddress`. Parsing does not perform DNS resolution.
pub const Address = net.IpAddress;
pub const ShutdownHow = net.ShutdownHow;
pub const ClosedError = error{Closed};

pub const ListenOptions = struct {
    /// Maximum pending connections held by the kernel, not an application task limit.
    kernel_backlog: u31 = net.default_kernel_backlog,
    /// OS-specific address reuse behavior; no cross-platform exclusivity guarantee.
    reuse_address: bool = false,
};

pub const ConnectOptions = struct {
    /// Forwarded to the I/O provider; `.none` imposes no connect timeout.
    timeout: Io.Timeout = .none,
};

/// Owns one listening socket. A default-initialized listener is closed.
/// The caller must close successful listeners, even after accept fails.
pub const TcpListener = struct {
    inner: ?net.Server = null,

    pub const ListenError = Address.ListenError;
    pub const AcceptError = net.Server.AcceptError || ClosedError;

    pub fn listen(io: Io, address: Address, options: ListenOptions) ListenError!TcpListener {
        return .{ .inner = try address.listen(io, .{
            .kernel_backlog = options.kernel_backlog,
            .reuse_address = options.reuse_address,
            .mode = .stream,
            .protocol = .tcp,
        }) };
    }

    /// Returns a newly owned stream. Its lifetime is independent of the listener.
    /// Waiting and cancellation behavior are supplied by `io`.
    pub fn accept(self: *TcpListener, io: Io) AcceptError!TcpStream {
        const server = if (self.inner) |*value| value else return error.Closed;
        return .{ .inner = try server.accept(io) };
    }

    /// Reports the bound address, including the selected port when listening on port zero.
    pub fn localAddress(self: *const TcpListener) ClosedError!Address {
        const server = if (self.inner) |*value| value else return error.Closed;
        return server.socket.address;
    }

    pub fn isOpen(self: *const TcpListener) bool {
        return self.inner != null;
    }

    /// Transfers ownership and leaves this listener closed. No socket is duplicated.
    pub fn take(self: *TcpListener) TcpListener {
        const result: TcpListener = .{ .inner = self.inner };
        self.inner = null;
        return result;
    }

    /// Idempotent on this wrapper. Does not cancel or synchronize concurrent operations.
    /// The standard I/O close contract has no recoverable error result.
    pub fn close(self: *TcpListener, io: Io) void {
        if (self.inner) |*server| {
            server.deinit(io);
            self.inner = null;
        }
    }
};

/// Owns one connected TCP socket. A default-initialized stream is closed.
/// Buffers are borrowed only for the duration of an operation and never retained.
/// No read-ahead or deferred write buffering occurs in this facade.
pub const TcpStream = struct {
    inner: ?net.Stream = null,

    pub const ConnectError = Address.ConnectError;
    pub const ReadError = net.Stream.Reader.Error || ClosedError;
    pub const WriteError = net.Stream.Writer.Error || ClosedError;
    pub const WriteAllError = WriteError || error{WriteZero};
    pub const ShutdownError = net.ShutdownError || ClosedError;

    pub fn connect(io: Io, address: Address, options: ConnectOptions) ConnectError!TcpStream {
        return .{ .inner = try address.connect(io, .{
            .mode = .stream,
            .protocol = .tcp,
            .timeout = options.timeout,
        }) };
    }

    /// Reads at most `buffer.len` bytes; short reads are successful.
    /// Zero means peer EOF only when the supplied buffer is nonempty. An empty buffer
    /// returns zero without I/O. On failure, buffer contents are unspecified.
    pub fn read(self: *TcpStream, io: Io, buffer: []u8) ReadError!usize {
        const stream = if (self.inner) |*value| value else return error.Closed;
        if (buffer.len == 0) {
            return 0;
        }
        var buffers: [1][]u8 = .{buffer};
        return stream.read(io, &buffers);
    }

    /// Attempts one write, returning the number of bytes accepted by the provider.
    /// Short writes, including zero progress, are allowed. Empty input returns zero
    /// without I/O. Input must stay immutable until return. Errors may follow partial
    /// transmission; success does not acknowledge delivery to the peer application.
    pub fn write(self: *TcpStream, io: Io, bytes: []const u8) WriteError!usize {
        const stream = if (self.inner) |*value| value else return error.Closed;
        if (bytes.len == 0) {
            return 0;
        }
        // An empty writer buffer forces immediate transport I/O and retains no bytes.
        var writer = stream.writer(io, &.{});
        return writer.interface.write(bytes) catch {
            // Stream.Writer records the precise backend error before returning WriteFailed.
            return writer.err.?;
        };
    }

    /// Repeats short writes until all bytes are accepted. A zero-progress write returns
    /// WriteZero instead of spinning. On failure some prefix may already be sent;
    /// retrying the entire input can duplicate bytes. No delivery guarantee is implied.
    pub fn writeAll(self: *TcpStream, io: Io, bytes: []const u8) WriteAllError!void {
        if (!self.isOpen()) {
            return error.Closed;
        }
        var offset: usize = 0;
        while (offset < bytes.len) {
            const written = try self.write(io, bytes[offset..]);
            if (written == 0) {
                return error.WriteZero;
            }
            offset += written;
        }
    }

    /// Shuts down receive, send, or both directions. Does not release the socket.
    /// After send shutdown, bytes already accepted by TCP may still reach the peer.
    /// Repeated shutdown behavior and errors follow the caller's I/O provider.
    pub fn shutdown(self: *TcpStream, io: Io, how: ShutdownHow) ShutdownError!void {
        const stream = if (self.inner) |*value| value else return error.Closed;
        return stream.shutdown(io, how);
    }

    pub fn isOpen(self: *const TcpStream) bool {
        return self.inner != null;
    }

    /// Transfers ownership and leaves this stream closed. No socket is duplicated.
    pub fn take(self: *TcpStream) TcpStream {
        const result: TcpStream = .{ .inner = self.inner };
        self.inner = null;
        return result;
    }

    /// Idempotent on this wrapper. Finish all operations before calling it.
    /// Close releases the socket; graceful protocols should call shutdown as needed first.
    pub fn close(self: *TcpStream, io: Io) void {
        if (self.inner) |*stream| {
            stream.close(io);
            self.inner = null;
        }
    }
};

test "numeric IPv4 and IPv6 address parsing and formatting" {
    const ipv4 = try Address.parseLiteral("127.0.0.1:8080");
    const ipv6 = try Address.parseLiteral("[::1]:443");
    var buffer: [128]u8 = undefined;

    try std.testing.expectEqual(@as(u16, 8080), ipv4.getPort());
    try std.testing.expectEqualStrings(
        "127.0.0.1:8080",
        try std.fmt.bufPrint(&buffer, "{f}", .{ipv4}),
    );
    try std.testing.expectEqual(@as(u16, 443), ipv6.getPort());
    try std.testing.expectEqualStrings("[::1]:443", try std.fmt.bufPrint(&buffer, "{f}", .{ipv6}));
    try std.testing.expectError(error.InvalidAddress, Address.parseLiteral("localhost:80"));
    try std.testing.expectError(error.InvalidPort, Address.parseLiteral("127.0.0.1:65536"));
}

test "closed transport operations fail without consulting the provider" {
    var listener: TcpListener = .{};
    var stream: TcpStream = .{};
    var buffer: [8]u8 = undefined;

    listener.close(Io.failing);
    listener.close(Io.failing);
    stream.close(Io.failing);
    stream.close(Io.failing);
    try std.testing.expect(!listener.isOpen());
    try std.testing.expect(!stream.isOpen());
    try std.testing.expectError(error.Closed, listener.localAddress());
    try std.testing.expectError(error.Closed, listener.accept(Io.failing));
    try std.testing.expectError(error.Closed, stream.read(Io.failing, &buffer));
    try std.testing.expectError(error.Closed, stream.read(Io.failing, buffer[0..0]));
    try std.testing.expectError(error.Closed, stream.write(Io.failing, "payload"));
    try std.testing.expectError(error.Closed, stream.write(Io.failing, ""));
    try std.testing.expectError(error.Closed, stream.writeAll(Io.failing, ""));
    try std.testing.expectError(error.Closed, stream.shutdown(Io.failing, .both));
}

test "listen and connect preserve provider network errors" {
    const address = try Address.parse("127.0.0.1", 80);

    try std.testing.expectError(error.NetworkDown, TcpListener.listen(Io.failing, address, .{}));
    try std.testing.expectError(error.NetworkDown, TcpStream.connect(Io.failing, address, .{}));
}

// A per-test I/O boundary replacement exercises short writes and errors deterministically.
// Its inert socket handle is never passed to the operating system.
const TestTransport = struct {
    written: [32]u8 = undefined,
    written_len: usize = 0,
    max_write: usize = 2,
    read_remaining: ?[]const u8 = null,
    max_read: usize = 2,
    close_count: usize = 0,
    fail_write: bool = false,
    cancel_write: bool = false,

    const vtable: Io.VTable = value: {
        var table = Io.failing.vtable.*;
        table.operate = operate;
        table.netClose = close;
        break :value table;
    };

    fn io(self: *TestTransport) Io {
        return .{ .userdata = self, .vtable = &vtable };
    }

    fn stream() TcpStream {
        return .{ .inner = .{ .socket = .{
            .handle = if (@typeInfo(net.Socket.Handle) == .pointer) @ptrFromInt(1) else 1,
            .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 1 } },
        } } };
    }

    fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const self: *TestTransport = @ptrCast(@alignCast(userdata.?));
        return switch (operation) {
            .net_write => |request| result: {
                if (self.cancel_write) {
                    return error.Canceled;
                }
                if (self.fail_write) {
                    break :result .{ .net_write = error.ConnectionResetByPeer };
                }
                const bytes = request.data[0];
                const count = @min(bytes.len, self.max_write, self.written.len - self.written_len);
                @memcpy(self.written[self.written_len..][0..count], bytes[0..count]);
                self.written_len += count;
                break :result .{ .net_write = count };
            },
            .net_read => |request| result: {
                const remaining = self.read_remaining orelse
                    break :result .{ .net_read = error.ConnectionResetByPeer };
                const destination = request.data[0];
                const count = @min(destination.len, remaining.len, self.max_read);
                @memcpy(destination[0..count], remaining[0..count]);
                self.read_remaining = remaining[count..];
                break :result .{ .net_read = .{ .data_len = count } };
            },
            else => unreachable,
        };
    }

    fn close(userdata: ?*anyopaque, sockets: []const net.Socket) void {
        const self: *TestTransport = @ptrCast(@alignCast(userdata.?));
        self.close_count += sockets.len;
    }
};

test "read preserves short reads and distinguishes data from EOF" {
    var transport: TestTransport = .{ .read_remaining = "abc" };
    var stream = TestTransport.stream();
    defer stream.close(transport.io());
    var buffer: [8]u8 = undefined;

    const first = try stream.read(transport.io(), &buffer);
    try std.testing.expectEqual(@as(usize, 2), first);
    try std.testing.expectEqualStrings("ab", buffer[0..first]);
    const second = try stream.read(transport.io(), &buffer);
    try std.testing.expectEqual(@as(usize, 1), second);
    try std.testing.expectEqualStrings("c", buffer[0..second]);
    try std.testing.expectEqual(@as(usize, 0), try stream.read(transport.io(), &buffer));
}

test "write returns short progress and writeAll sends only the remaining suffix" {
    var transport: TestTransport = .{};
    var stream = TestTransport.stream();
    defer stream.close(transport.io());

    try std.testing.expectEqual(@as(usize, 2), try stream.write(transport.io(), "abcdef"));
    try stream.writeAll(transport.io(), "cdef");

    try std.testing.expectEqualStrings("abcdef", transport.written[0..transport.written_len]);
}

test "writeAll rejects zero progress and preserves backend errors and cancellation" {
    var transport: TestTransport = .{ .max_write = 0 };
    var stream = TestTransport.stream();
    defer stream.close(transport.io());
    var buffer: [1]u8 = undefined;

    try std.testing.expectError(error.WriteZero, stream.writeAll(transport.io(), "a"));
    transport.fail_write = true;
    try std.testing.expectError(error.ConnectionResetByPeer, stream.write(transport.io(), "a"));
    try std.testing.expectError(error.ConnectionResetByPeer, stream.read(transport.io(), &buffer));
    transport.cancel_write = true;
    try std.testing.expectError(error.Canceled, stream.writeAll(transport.io(), "a"));
}

test "ownership transfer invalidates the source and close is idempotent" {
    var transport: TestTransport = .{};
    var source = TestTransport.stream();
    var owner = source.take();
    defer owner.close(transport.io());

    source.close(transport.io());
    try std.testing.expect(!source.isOpen());
    try std.testing.expect(owner.isOpen());
    try std.testing.expectEqual(@as(usize, 0), transport.close_count);
    owner.close(transport.io());
    owner.close(transport.io());
    try std.testing.expectEqual(@as(usize, 1), transport.close_count);
}

test "empty operations on a live stream perform no I/O" {
    var transport: TestTransport = .{ .fail_write = true, .cancel_write = true };
    var stream = TestTransport.stream();
    defer stream.close(transport.io());
    var empty: [0]u8 = .{};

    try std.testing.expectEqual(@as(usize, 0), try stream.read(transport.io(), &empty));
    try std.testing.expectEqual(@as(usize, 0), try stream.write(transport.io(), ""));
    try stream.writeAll(transport.io(), "");
}

test "loopback transport supports bidirectional bytes and half-close EOF" {
    // These are the supported socket platforms. Other targets can still analyze the
    // pure address and boundary tests without instantiating an unavailable OS provider.
    switch (@import("builtin").os.tag) {
        .windows, .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => {},
        else => return error.SkipZigTest,
    }
    const io = std.testing.io;
    var original = try TcpListener.listen(io, try Address.parse("127.0.0.1", 0), .{});
    defer original.close(io);
    var listener = original.take();
    defer listener.close(io);
    try std.testing.expect(!original.isOpen());
    const address = try listener.localAddress();
    try std.testing.expect(address.getPort() != 0);
    var client = try TcpStream.connect(io, address, .{});
    defer client.close(io);
    var server = try listener.accept(io);
    defer server.close(io);
    listener.close(io);
    listener.close(io);
    try std.testing.expect(!listener.isOpen());

    try client.writeAll(io, "hello");
    try client.shutdown(io, .send);
    var received: [16]u8 = undefined;
    var count: usize = 0;
    while (count < 5) {
        const n = try server.read(io, received[count..]);
        try std.testing.expect(n > 0);
        count += n;
    }
    try std.testing.expectEqualStrings("hello", received[0..count]);
    try std.testing.expectEqual(@as(usize, 0), try server.read(io, &received));

    try server.writeAll(io, "ok");
    try server.shutdown(io, .send);
    var response: [2]u8 = undefined;
    count = 0;
    while (count < response.len) {
        const n = try client.read(io, response[count..]);
        try std.testing.expect(n > 0);
        count += n;
    }
    try std.testing.expectEqualStrings("ok", &response);
    try std.testing.expectEqual(@as(usize, 0), try client.read(io, &received));
}
