//! Project-owned overlapped TCP primitives; completion dispatch belongs to the caller.
//!
//! A Winsock owns one successful startup and its matching cleanup. Keep it at a stable
//! address after creating sockets. Do not copy a live Winsock or Socket. Each Socket
//! owns one handle and borrows its Winsock; serialize use, cancellation, and close.
//! Cleanup refuses live sockets. Before cleanup, also drain all submitted completions,
//! including those for sockets already closed. No operation starts a thread or retries.
//!
//! Submissions borrow stable OVERLAPPED and payload/address storage until completion,
//! even after cancel or close. Immediate success ALSO requires observing completion;
//! synchronous failure does not. Use ordinary IOCP completion modes and a zeroed,
//! otherwise idle OVERLAPPED with hEvent's low bit clear. Cancellation only requests
//! cancellation; it neither waits nor permits reusing operation storage.

const std = @import("std");
const builtin = @import("builtin");
const windows_abi = @import("windows_abi.zig");

pub const is_supported = builtin.os.tag == .windows;
pub const Address = std.Io.net.IpAddress;
pub const Family = enum { ip4, ip6 };
pub const ShutdownHow = enum { recv, send, both };
pub const Overlapped = windows_abi.OVERLAPPED;
/// Both values mean the operation was submitted and its completion must be observed.
pub const Submission = enum { immediate, pending };

pub const Error = error{
    Unsupported,
    Closed,
    Busy,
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
    TransientNetworkError,
    TimedOut,
    ResourceLimit,
    SystemResources,
    Cancelled,
    NotInitialized,
    Unexpected,
};

/// Pure numeric parsing; no DNS or interface-name resolution. Ports are host endian.
/// Construct scoped IPv6 addresses using Address.ip6.interface.index instead.
pub fn parseAddress(text: []const u8, port: u16) Error!Address {
    return Address.parse(text, port) catch error.InvalidAddress;
}

pub const Winsock = struct {
    active: bool = false,
    socket_count: usize = 0,

    pub fn init() Error!Winsock {
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        var data: windows_abi.WSADATA = undefined;
        // WSAStartup returns its error directly; WSAGetLastError is not applicable.
        const code = windows_abi.WSAStartup(windows_abi.winsock_version, &data);
        if (code != 0) {
            return mapWsaError(code);
        }
        if (data.wVersion != windows_abi.winsock_version) {
            try check(windows_abi.WSACleanup());
            return error.Unsupported;
        }
        return .{ .active = true };
    }

    /// Requires exclusive access and all completions drained. Busy leaves startup
    /// ownership intact. Successful cleanup is idempotent; a failed cleanup is retryable.
    pub fn deinit(self: *Winsock) Error!void {
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        if (!self.active) {
            return;
        }
        if (self.socket_count != 0) {
            return error.Busy;
        }
        try check(windows_abi.WSACleanup());
        self.active = false;
    }

    /// Transfers one unbound overlapped TCP socket to the caller. Handles cannot be
    /// inherited by child processes. Close it before deinitializing this context.
    pub fn createSocket(self: *Winsock, family: Family) Error!Socket {
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        if (!self.active) {
            return error.Closed;
        }
        if (self.socket_count == std.math.maxInt(usize)) {
            return error.ResourceLimit;
        }
        const handle = windows_abi.WSASocketW(
            switch (family) {
                .ip4 => windows_abi.AF_INET,
                .ip6 => windows_abi.AF_INET6,
            },
            windows_abi.SOCK_STREAM,
            windows_abi.IPPROTO_TCP,
            null,
            0,
            windows_abi.WSA_FLAG_OVERLAPPED | windows_abi.WSA_FLAG_NO_HANDLE_INHERIT,
        );
        if (handle == windows_abi.INVALID_SOCKET) {
            return lastError();
        }
        self.socket_count += 1;
        return .{ .owner = self, .handle = handle, .family = family };
    }
};

pub const Socket = struct {
    owner: ?*Winsock = null,
    handle: windows_abi.SOCKET = windows_abi.INVALID_SOCKET,
    family: Family = .ip4,

    /// Borrows the native handle, for example for IOCP association. Never close it
    /// independently or alter completion-suppression modes behind this owner.
    pub fn nativeHandle(self: *const Socket) Error!windows_abi.SOCKET {
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        if (self.handle == windows_abi.INVALID_SOCKET) {
            return error.Closed;
        }
        const owner = self.owner orelse return error.Closed;
        if (!owner.active) {
            return error.Closed;
        }
        return self.handle;
    }

    /// A zero port requests an ephemeral port, queryable with localAddress().
    pub fn bind(self: *const Socket, address: Address) Error!void {
        const handle = try self.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        if (familyOf(address) != self.family) {
            return error.InvalidAddress;
        }
        const encoded = encode(address);
        try check(windows_abi.bind(handle, @ptrCast(&encoded.storage), encoded.len));
    }

    /// Call after bind. Backlog must be positive and fit in i32.
    pub fn listen(self: *const Socket, backlog: u32) Error!void {
        const handle = try self.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        if (backlog == 0 or backlog > std.math.maxInt(i32)) {
            return error.InvalidArgument;
        }
        try check(windows_abi.listen(handle, @intCast(backlog)));
    }

    pub fn localAddress(self: *const Socket) Error!Address {
        const handle = try self.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        var storage: windows_abi.sockaddr_storage = std.mem.zeroes(windows_abi.sockaddr_storage);
        var len: i32 = @sizeOf(@TypeOf(storage));
        try check(windows_abi.getsockname(handle, @ptrCast(&storage), &len));
        return decode(std.mem.asBytes(&storage), len);
    }

    /// Configure before bind. Windows SO_REUSEADDR permits sharing an address;
    /// it does not provide exclusive-listener semantics.
    pub fn setReuseAddress(self: *const Socket, enabled: bool) Error!void {
        try self.setOption(windows_abi.SOL_SOCKET, windows_abi.SO_REUSEADDR, enabled);
    }

    /// Only valid for IPv6 sockets; configure before bind.
    pub fn setIpv6Only(self: *const Socket, enabled: bool) Error!void {
        _ = try self.nativeHandle();
        if (self.family != .ip6) {
            return error.InvalidArgument;
        }
        try self.setOption(windows_abi.IPPROTO_IPV6, windows_abi.IPV6_V6ONLY, enabled);
    }

    fn setOption(self: *const Socket, level: i32, option: i32, enabled: bool) Error!void {
        const handle = try self.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        const value: i32 = @intFromBool(enabled);
        try check(windows_abi.setsockopt(
            handle,
            level,
            option,
            std.mem.asBytes(&value).ptr,
            @sizeOf(i32),
        ));
    }

    /// Loads provider-specific pointers synchronously. The returned extensions borrow
    /// this socket at a stable address; reload after closing/replacing the listener.
    pub fn loadConnectEx(self: *const Socket) Error!ConnectEx {
        const handle = try self.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        return .{
            .socket = self,
            .connect_ex = try extension(windows_abi.ConnectEx, handle, windows_abi.WSAID_CONNECTEX),
        };
    }

    /// Only valid after successful ConnectEx completion.
    pub fn updateConnectContext(self: *const Socket) Error!void {
        const handle = try self.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        try check(windows_abi.setsockopt(
            handle,
            windows_abi.SOL_SOCKET,
            windows_abi.SO_UPDATE_CONNECT_CONTEXT,
            null,
            0,
        ));
    }

    pub fn loadAcceptEx(self: *const Socket) Error!AcceptEx {
        const handle = try self.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        return .{
            .listener = self,
            .accept_ex = try extension(windows_abi.AcceptEx, handle, windows_abi.WSAID_ACCEPTEX),
            .get_addresses = try extension(
                windows_abi.GetAcceptExSockaddrs,
                handle,
                windows_abi.WSAID_GETACCEPTEXSOCKADDRS,
            ),
        };
    }

    /// Call only after successful AcceptEx completion, before normal accepted-socket
    /// use. Neither socket is consumed. Both must still belong to the same context.
    pub fn updateAcceptContext(self: *const Socket, listener: *const Socket) Error!void {
        const handle = try self.nativeHandle();
        const listener_handle = try listener.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        try compatible(self, listener);
        try check(windows_abi.setsockopt(
            handle,
            windows_abi.SOL_SOCKET,
            windows_abi.SO_UPDATE_ACCEPT_CONTEXT,
            std.mem.asBytes(&listener_handle).ptr,
            @sizeOf(windows_abi.SOCKET),
        ));
    }

    /// Submits one borrowed buffer (including empty buffers), at most maxInt(u32)
    /// bytes. Only the completed byte prefix is initialized; zero bytes on a nonempty
    /// receive means EOF. Read byte counts and errors from the eventual completion.
    pub fn recv(self: *const Socket, buffer: []u8, overlapped: *Overlapped) Error!Submission {
        const handle = try self.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        try validateSubmission(buffer.len, overlapped);
        var descriptor: windows_abi.WSABUF = .{ .len = @intCast(buffer.len), .buf = buffer.ptr };
        var flags: u32 = 0;
        return submission(windows_abi.WSARecv(
            handle,
            @ptrCast(&descriptor),
            1,
            null,
            &flags,
            overlapped,
            null,
        ));
    }

    /// Borrows immutable bytes until completion. Partial sends consume only the
    /// completed prefix. WSASend captures the stack WSABUF during submission.
    pub fn send(self: *const Socket, bytes: []const u8, overlapped: *Overlapped) Error!Submission {
        const handle = try self.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        try validateSubmission(bytes.len, overlapped);
        var descriptor: windows_abi.WSABUF = .{
            .len = @intCast(bytes.len),
            .buf = @constCast(bytes.ptr),
        };
        return submission(windows_abi.WSASend(
            handle,
            @ptrCast(&descriptor),
            1,
            null,
            0,
            overlapped,
            null,
        ));
    }

    /// Null requests cancellation of all I/O on this socket; otherwise requests one
    /// exact operation. false means ERROR_NOT_FOUND (already completed or no match).
    /// Either result still requires observing every submitted operation's completion.
    /// Returns Unsupported when the project ABI does not expose CancelIoEx.
    pub fn cancel(self: *const Socket, overlapped: ?*Overlapped) Error!bool {
        const handle = try self.nativeHandle();
        if (comptime !is_supported or !@hasDecl(windows_abi, "CancelIoEx")) {
            return error.Unsupported;
        } else {
            if (windows_abi.CancelIoEx(@ptrFromInt(handle), overlapped) != 0) {
                return true;
            }
            // CancelIoEx uses Win32 errors, not WSAGetLastError.
            return switch (windows_abi.GetLastError()) {
                windows_abi.ERROR_NOT_FOUND => false, // ERROR_NOT_FOUND
                windows_abi.ERROR_INVALID_HANDLE => error.InvalidDescriptor,
                windows_abi.ERROR_ACCESS_DENIED => error.AccessDenied,
                windows_abi.ERROR_NOT_ENOUGH_MEMORY,
                windows_abi.ERROR_OUTOFMEMORY,
                windows_abi.ERROR_NO_SYSTEM_RESOURCES,
                windows_abi.ERROR_NOT_ENOUGH_QUOTA,
                => error.SystemResources,
                else => error.Unexpected,
            };
        }
    }

    /// Shuts down a direction without consuming the handle or cancelling ownership.
    pub fn shutdown(self: *const Socket, how: ShutdownHow) Error!void {
        const handle = try self.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        try check(windows_abi.shutdown(handle, switch (how) {
            .recv => windows_abi.SD_RECEIVE,
            .send => windows_abi.SD_SEND,
            .both => windows_abi.SD_BOTH,
        }));
    }

    /// Consumes ownership only on success; repeated close succeeds. Do not configure
    /// blocking linger. After close, pending I/O still borrows operation storage until
    /// completion: drain it before Winsock cleanup. Failure retains ownership.
    pub fn close(self: *Socket) Error!void {
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        if (self.handle == windows_abi.INVALID_SOCKET) {
            return;
        }
        const handle = try self.nativeHandle();
        try check(windows_abi.closesocket(handle));
        self.owner.?.socket_count -= 1;
        self.handle = windows_abi.INVALID_SOCKET;
        self.owner = null;
    }
};

/// Fixed address-only AcceptEx output: no initial payload receive that could delay
/// acceptance until the peer sends data. Keep this storage stable until completion.
pub const AcceptBuffer = struct {
    bytes: [2 * accept_address_len]u8 align(8) = undefined,
};

pub const AcceptedAddresses = struct { local: Address, peer: Address };

pub const AcceptEx = struct {
    listener: *const Socket,
    accept_ex: windows_abi.AcceptEx,
    get_addresses: windows_abi.GetAcceptExSockaddrs,

    /// Borrows a distinct, unbound overlapped socket from the same context/family as
    /// the listener. On failure it remains caller-owned; on success it also remains
    /// caller-owned and needs updateAcceptContext after successful completion.
    pub fn accept(
        self: *const AcceptEx,
        accepted: *const Socket,
        buffer: *AcceptBuffer,
        overlapped: *Overlapped,
    ) Error!Submission {
        const listener_handle = try self.listener.nativeHandle();
        const accepted_handle = try accepted.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        try compatible(self.listener, accepted);
        try validateSubmission(0, overlapped);
        var received: u32 = 0;
        if (self.accept_ex(
            listener_handle,
            accepted_handle,
            &buffer.bytes,
            0,
            accept_address_len,
            accept_address_len,
            &received,
            overlapped,
        ) != 0) {
            return .immediate;
        }
        const code = windows_abi.WSAGetLastError();
        if (code == windows_abi.WSA_IO_PENDING) {
            return .pending;
        }
        return mapWsaError(code);
    }

    /// Only valid after successful accept completion using this exact buffer.
    /// Copies addresses out of provider-owned regions; returned values borrow nothing.
    pub fn addresses(self: *const AcceptEx, buffer: *AcceptBuffer) Error!AcceptedAddresses {
        _ = try self.listener.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        var local: ?*windows_abi.sockaddr = null;
        var peer: ?*windows_abi.sockaddr = null;
        var local_len: i32 = 0;
        var peer_len: i32 = 0;
        self.get_addresses(
            &buffer.bytes,
            0,
            accept_address_len,
            accept_address_len,
            &local,
            &local_len,
            &peer,
            &peer_len,
        );
        return .{
            .local = try decodeRegion(buffer, local, local_len),
            .peer = try decodeRegion(buffer, peer, peer_len),
        };
    }
};

/// Stable address storage borrowed by ConnectEx until its completion is dequeued.
pub const ConnectBuffer = struct {
    encoded: Encoded,

    pub fn init(address: Address) ConnectBuffer {
        return .{ .encoded = encode(address) };
    }
};

pub const ConnectEx = struct {
    socket: *const Socket,
    connect_ex: windows_abi.ConnectEx,

    /// Socket must already be bound to a local address of the destination family.
    /// No initial payload is sent. Both success variants require IOCP retirement.
    pub fn connect(
        self: *const ConnectEx,
        buffer: *const ConnectBuffer,
        overlapped: *Overlapped,
    ) Error!Submission {
        const handle = try self.socket.nativeHandle();
        if (comptime !is_supported) {
            return error.Unsupported;
        }
        try validateSubmission(0, overlapped);
        if (buffer.encoded.storage.ss_family != switch (self.socket.family) {
            .ip4 => @as(u16, windows_abi.AF_INET),
            .ip6 => @as(u16, windows_abi.AF_INET6),
        }) {
            return error.InvalidAddress;
        }
        if (self.connect_ex(
            handle,
            @ptrCast(&buffer.encoded.storage),
            buffer.encoded.len,
            null,
            0,
            null,
            overlapped,
        ) != 0) {
            return .immediate;
        }
        const code = windows_abi.WSAGetLastError();
        if (code == windows_abi.WSA_IO_PENDING) {
            return .pending;
        }
        return mapWsaError(code);
    }
};

/// Maps an IOCP Win32 status to the transport's owned error set.
/// A zero status is success and must be handled before calling this function.
pub fn completionFailure(code: u32) Error {
    return switch (code) {
        windows_abi.ERROR_OPERATION_ABORTED => error.Cancelled,
        64, 1236 => error.ConnectionReset,
        windows_abi.ERROR_CONNECTION_REFUSED => error.ConnectionRefused,
        121 => error.TimedOut,
        windows_abi.ERROR_ACCESS_DENIED => error.AccessDenied,
        windows_abi.ERROR_INVALID_HANDLE => error.InvalidDescriptor,
        windows_abi.ERROR_NOT_ENOUGH_MEMORY,
        windows_abi.ERROR_OUTOFMEMORY,
        windows_abi.ERROR_NO_SYSTEM_RESOURCES,
        windows_abi.ERROR_NOT_ENOUGH_QUOTA,
        => error.SystemResources,
        else => if (code <= std.math.maxInt(i32)) mapWsaError(@intCast(code)) else error.Unexpected,
    };
}

/// AcceptEx statuses that may be transient for one connection; retries are caller-owned.
pub fn acceptCompletionFailure(code: u32) Error {
    if (code <= @as(u32, std.math.maxInt(i32))) {
        switch (@as(i32, @intCast(code))) {
            windows_abi.WSAENETDOWN, windows_abi.WSAENETUNREACH, windows_abi.WSAEHOSTDOWN, windows_abi.WSAEHOSTUNREACH, windows_abi.WSAENOPROTOOPT, windows_abi.WSAEOPNOTSUPP, windows_abi.WSAEPROTONOSUPPORT => return error.TransientNetworkError,
            else => {},
        }
    }
    return completionFailure(code);
}

const accept_address_len = @sizeOf(windows_abi.sockaddr_in6) + 16;
const Encoded = struct { storage: windows_abi.sockaddr_storage, len: i32 };

fn familyOf(address: Address) Family {
    return switch (address) {
        .ip4 => .ip4,
        .ip6 => .ip6,
    };
}

fn encode(address: Address) Encoded {
    var encoded: Encoded = .{
        .storage = std.mem.zeroes(windows_abi.sockaddr_storage),
        .len = 0,
    };
    switch (address) {
        .ip4 => |ip| {
            const value: windows_abi.sockaddr_in = .{
                .sin_port = std.mem.nativeToBig(u16, ip.port),
                .sin_addr = .{ .s_addr = @bitCast(ip.bytes) },
            };
            @as(*windows_abi.sockaddr_in, @ptrCast(&encoded.storage)).* = value;
            encoded.len = @sizeOf(@TypeOf(value));
        },
        .ip6 => |ip| {
            const value: windows_abi.sockaddr_in6 = .{
                .sin6_port = std.mem.nativeToBig(u16, ip.port),
                .sin6_flowinfo = ip.flow,
                .sin6_addr = .{ .Byte = ip.bytes },
                .sin6_scope_id = ip.interface.index,
            };
            @as(*windows_abi.sockaddr_in6, @ptrCast(&encoded.storage)).* = value;
            encoded.len = @sizeOf(@TypeOf(value));
        },
    }
    return encoded;
}

// Copy into aligned locals: AcceptEx output pointers are not guaranteed to have
// sockaddr_storage alignment, and may not even align sockaddr_in6.
fn decode(bytes: []const u8, len: i32) Error!Address {
    if (len < @sizeOf(u16) or len > bytes.len or len > @sizeOf(windows_abi.sockaddr_storage)) {
        return error.InvalidAddress;
    }
    const count: usize = @intCast(len);
    var family: u16 = undefined;
    @memcpy(std.mem.asBytes(&family), bytes[0..@sizeOf(u16)]);
    switch (family) {
        windows_abi.AF_INET => {
            var ip: windows_abi.sockaddr_in = undefined;
            if (count < @sizeOf(@TypeOf(ip))) {
                return error.InvalidAddress;
            }
            @memcpy(std.mem.asBytes(&ip), bytes[0..@sizeOf(@TypeOf(ip))]);
            return .{ .ip4 = .{
                .bytes = @bitCast(ip.sin_addr.s_addr),
                .port = std.mem.bigToNative(u16, ip.sin_port),
            } };
        },
        windows_abi.AF_INET6 => {
            var ip: windows_abi.sockaddr_in6 = undefined;
            if (count < @sizeOf(@TypeOf(ip))) {
                return error.InvalidAddress;
            }
            @memcpy(std.mem.asBytes(&ip), bytes[0..@sizeOf(@TypeOf(ip))]);
            return .{ .ip6 = .{
                .bytes = ip.sin6_addr.Byte,
                .port = std.mem.bigToNative(u16, ip.sin6_port),
                .flow = ip.sin6_flowinfo,
                .interface = .{ .index = ip.sin6_scope_id },
            } };
        },
        else => return error.InvalidAddress,
    }
}

fn decodeRegion(buffer: *AcceptBuffer, address: ?*windows_abi.sockaddr, len: i32) Error!Address {
    const pointer = address orelse return error.InvalidAddress;
    if (len < 0) {
        return error.InvalidAddress;
    }
    const start = @intFromPtr(&buffer.bytes);
    const location = @intFromPtr(pointer);
    if (location < start or location - start > buffer.bytes.len) {
        return error.InvalidAddress;
    }
    const offset = location - start;
    return decode(buffer.bytes[offset..], len);
}

fn compatible(first: *const Socket, second: *const Socket) Error!void {
    if (first.handle == second.handle or first.owner != second.owner or
        first.family != second.family)
    {
        return error.InvalidArgument;
    }
}

fn validateSubmission(len: usize, overlapped: *const Overlapped) Error!void {
    if (len > std.math.maxInt(u32)) {
        return error.InvalidArgument;
    }
    if (overlapped.hEvent) |event| {
        if (@intFromPtr(event) & 1 != 0) {
            return error.InvalidArgument;
        }
    }
}

fn extension(comptime T: type, handle: windows_abi.SOCKET, guid: windows_abi.GUID) Error!T {
    var id = guid;
    var pointer: ?T = null;
    var returned: u32 = 0;
    try check(windows_abi.WSAIoctl(
        handle,
        windows_abi.SIO_GET_EXTENSION_FUNCTION_POINTER,
        &id,
        @sizeOf(windows_abi.GUID),
        @ptrCast(&pointer),
        @sizeOf(@TypeOf(pointer)),
        &returned,
        null,
        null,
    ));
    if (returned != @sizeOf(T)) {
        return error.Unexpected;
    }
    return pointer orelse error.Unexpected;
}

fn check(raw: i32) Error!void {
    if (raw == windows_abi.SOCKET_ERROR) {
        return lastError();
    }
}

fn submission(raw: i32) Error!Submission {
    if (raw == 0) {
        return .immediate;
    }
    const code = windows_abi.WSAGetLastError();
    if (code == windows_abi.WSA_IO_PENDING) {
        return .pending;
    }
    return mapWsaError(code);
}

fn lastError() Error {
    return mapWsaError(windows_abi.WSAGetLastError());
}

fn mapWsaError(code: i32) Error {
    return switch (code) {
        windows_abi.WSAEINTR => error.Interrupted,
        windows_abi.WSAEACCES => error.AccessDenied,
        windows_abi.WSAEINVAL => error.InvalidArgument,
        windows_abi.WSAEMFILE => error.ResourceLimit,
        windows_abi.WSAEWOULDBLOCK, windows_abi.WSAEINPROGRESS => error.WouldBlock,
        windows_abi.WSAENOTSOCK => error.InvalidDescriptor,
        windows_abi.WSAEOPNOTSUPP, windows_abi.WSAEAFNOSUPPORT => error.Unsupported,
        windows_abi.WSAEADDRINUSE => error.AddressInUse,
        windows_abi.WSAEADDRNOTAVAIL => error.AddressNotAvailable,
        windows_abi.WSAENETDOWN => error.NetworkDown,
        windows_abi.WSAECONNABORTED => error.ConnectionAborted,
        windows_abi.WSAECONNRESET => error.ConnectionReset,
        windows_abi.WSAECONNREFUSED => error.ConnectionRefused,
        windows_abi.WSAENOBUFS => error.SystemResources,
        windows_abi.WSAENOTCONN => error.NotConnected,
        windows_abi.WSAESHUTDOWN => error.BrokenPipe,
        windows_abi.WSAETIMEDOUT => error.TimedOut,
        windows_abi.WSAENETUNREACH, windows_abi.WSAEHOSTDOWN, windows_abi.WSAEHOSTUNREACH => error.TransientNetworkError,
        windows_abi.WSAENETRESET => error.ConnectionReset,
        windows_abi.WSAENOPROTOOPT, windows_abi.WSAEPROTONOSUPPORT => error.Unsupported,
        windows_abi.WSANOTINITIALISED => error.NotInitialized,
        windows_abi.WSA_OPERATION_ABORTED => error.Cancelled,
        10091, 10092 => error.Unsupported, // WSASYSNOTREADY, WSAVERNOTSUPPORTED
        else => error.Unexpected,
    };
}

test "numeric parsing rejects names and preserves ports" {
    try std.testing.expectEqual(@as(u16, 43210), (try parseAddress("127.0.0.1", 43210)).getPort());
    try std.testing.expectEqual(@as(u16, 54321), (try parseAddress("::1", 54321)).getPort());
    try std.testing.expectError(error.InvalidAddress, parseAddress("localhost", 80));
    try std.testing.expectError(error.InvalidAddress, parseAddress("", 80));
}

test "IPv4 encoding uses Windows family and network byte order" {
    const address = try parseAddress("192.0.2.17", 0x1234);
    const encoded = encode(address);
    const bytes = std.mem.asBytes(&encoded.storage);

    try std.testing.expectEqual(@as(i32, 16), encoded.len);
    try std.testing.expectEqual(@as(u16, windows_abi.AF_INET), encoded.storage.ss_family);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 192, 0, 2, 17 }, bytes[2..8]);
    try std.testing.expectEqualDeep(address, try decode(bytes, encoded.len));
}

test "IPv6 encoding round trips scope flow and network port from unaligned storage" {
    var address = try parseAddress("fe80::1234", 0xabcd);
    address.ip6.flow = 0x01020304;
    address.ip6.interface = .{ .index = 17 };
    const encoded = encode(address);
    var unaligned: [129]u8 = undefined;
    @memcpy(unaligned[1..], std.mem.asBytes(&encoded.storage));

    try std.testing.expectEqual(@as(i32, 28), encoded.len);
    try std.testing.expectEqual(@as(u16, windows_abi.AF_INET6), encoded.storage.ss_family);
    try std.testing.expectEqualSlices(u8, &.{ 0xab, 0xcd }, unaligned[3..5]);
    try std.testing.expectEqualDeep(address, try decode(unaligned[1..], encoded.len));
}

test "address decoding rejects invalid families lengths and provider regions" {
    var storage = std.mem.zeroes(windows_abi.sockaddr_storage);
    const bytes = std.mem.asBytes(&storage);
    try std.testing.expectError(error.InvalidAddress, decode(bytes, 128));
    storage.ss_family = windows_abi.AF_INET6;
    try std.testing.expectError(error.InvalidAddress, decode(bytes, 27));
    try std.testing.expectError(error.InvalidAddress, decode(bytes, -1));
    try std.testing.expectError(error.InvalidAddress, decode(bytes, 129));
    try std.testing.expectError(error.InvalidAddress, decode(bytes[0..1], 2));

    var buffer: AcceptBuffer = .{};
    try std.testing.expectError(error.InvalidAddress, decodeRegion(&buffer, null, 16));
    try std.testing.expectError(
        error.InvalidAddress,
        decodeRegion(&buffer, @ptrCast(&storage), 16),
    );
}

test "submission validation rejects suppressed completions and oversized buffers" {
    var overlapped: Overlapped = .{ .hEvent = @ptrFromInt(1) };
    try std.testing.expectError(error.InvalidArgument, validateSubmission(0, &overlapped));
    overlapped.hEvent = null;
    try validateSubmission(0, &overlapped);
    if (@sizeOf(usize) > 4) {
        try std.testing.expectError(
            error.InvalidArgument,
            validateSubmission(@as(usize, std.math.maxInt(u32)) + 1, &overlapped),
        );
    }
}

test "Winsock error translation retains pending abort and startup distinctions" {
    try std.testing.expectEqual(error.Cancelled, mapWsaError(windows_abi.WSA_OPERATION_ABORTED));
    try std.testing.expectEqual(
        error.ConnectionRefused,
        completionFailure(windows_abi.ERROR_CONNECTION_REFUSED),
    );
    try std.testing.expectEqual(error.WouldBlock, mapWsaError(windows_abi.WSAEWOULDBLOCK));
    try std.testing.expectEqual(error.NotInitialized, mapWsaError(windows_abi.WSANOTINITIALISED));
    try std.testing.expectEqual(error.AddressInUse, mapWsaError(windows_abi.WSAEADDRINUSE));
    try std.testing.expectEqual(error.TransientNetworkError, mapWsaError(windows_abi.WSAEHOSTUNREACH));
    try std.testing.expectEqual(error.ConnectionAborted, mapWsaError(windows_abi.WSAECONNABORTED));
    try std.testing.expectEqual(error.Unexpected, mapWsaError(-123));
}

test "AcceptEx preserves accept-specific transient network error classes" {
    inline for (.{
        windows_abi.WSAENETDOWN,
        windows_abi.WSAENETUNREACH,
        windows_abi.WSAEHOSTDOWN,
        windows_abi.WSAEHOSTUNREACH,
        windows_abi.WSAENOPROTOOPT,
        windows_abi.WSAEOPNOTSUPP,
        windows_abi.WSAEPROTONOSUPPORT,
    }) |code| {
        try std.testing.expectEqual(error.TransientNetworkError, acceptCompletionFailure(@intCast(code)));
    }
    try std.testing.expectEqual(
        error.ConnectionAborted,
        acceptCompletionFailure(windows_abi.WSAECONNABORTED),
    );
}

test "startup ownership refuses cleanup until sockets close and tolerates repeated cleanup" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var winsock = try Winsock.init();
    defer winsock.deinit() catch @panic("Winsock cleanup failed");
    var socket = try winsock.createSocket(.ip4);
    defer socket.close() catch @panic("Socket cleanup failed");

    try std.testing.expectError(error.Busy, winsock.deinit());
    try socket.close();
    try socket.close();
    try winsock.deinit();
    try winsock.deinit();
    try std.testing.expectError(error.Closed, winsock.createSocket(.ip4));
    try std.testing.expectError(error.Closed, socket.localAddress());
}

test "real IPv4 loopback listener reports ephemeral port and discovers AcceptEx" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var winsock = try Winsock.init();
    defer winsock.deinit() catch @panic("Winsock cleanup failed");
    var listener = try winsock.createSocket(.ip4);
    defer listener.close() catch @panic("Socket cleanup failed");
    try listener.setReuseAddress(true);
    try listener.bind(try parseAddress("127.0.0.1", 0));
    try listener.listen(8);
    const local = try listener.localAddress();

    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &local.ip4.bytes);
    try std.testing.expect(local.getPort() != 0);
    _ = try listener.loadAcceptEx();
    try std.testing.expectError(error.InvalidArgument, listener.listen(0));
    try std.testing.expectError(error.InvalidArgument, listener.setIpv6Only(true));
    try std.testing.expectError(error.InvalidAddress, listener.bind(try parseAddress("::1", 0)));
    try std.testing.expectEqual(false, try listener.cancel(null));
}

test "real IPv6 loopback listener preserves family and explicit v6 only option" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var winsock = try Winsock.init();
    defer winsock.deinit() catch @panic("Winsock cleanup failed");
    var listener = try winsock.createSocket(.ip6);
    defer listener.close() catch @panic("Socket cleanup failed");
    try listener.setIpv6Only(true);
    try listener.bind(try parseAddress("::1", 0));
    try listener.listen(1);
    const local = try listener.localAddress();

    try std.testing.expectEqualDeep((try parseAddress("::1", local.getPort())), local);
    try std.testing.expect(local.getPort() != 0);
}

test "unconnected sockets reject overlapped I/O synchronously without retaining buffers" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var winsock = try Winsock.init();
    defer winsock.deinit() catch @panic("Winsock cleanup failed");
    var socket = try winsock.createSocket(.ip4);
    defer socket.close() catch @panic("Socket cleanup failed");
    var overlapped: Overlapped = .{};
    var buffer: [1]u8 = .{42};

    try std.testing.expectError(error.NotConnected, socket.recv(&buffer, &overlapped));
    try std.testing.expectError(error.NotConnected, socket.send(&buffer, &overlapped));
    try std.testing.expectError(error.NotConnected, socket.shutdown(.both));
}

test "AcceptEx on a socket that never listened fails without a pending operation" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var winsock = try Winsock.init();
    defer winsock.deinit() catch @panic("Winsock cleanup failed");
    var listener = try winsock.createSocket(.ip4);
    defer listener.close() catch @panic("Socket cleanup failed");
    var accepted = try winsock.createSocket(.ip4);
    defer accepted.close() catch @panic("Socket cleanup failed");
    const extensions = try listener.loadAcceptEx();
    var buffer: AcceptBuffer = .{};
    var overlapped: Overlapped = .{};

    try std.testing.expectError(
        error.InvalidArgument,
        extensions.accept(&accepted, &buffer, &overlapped),
    );
    try std.testing.expectError(
        error.NotConnected,
        accepted.updateAcceptContext(&listener),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        extensions.accept(&listener, &buffer, &overlapped),
    );
}

test "ConnectEx rejects unbound sockets and incompatible address storage synchronously" {
    if (comptime !is_supported) {
        return error.SkipZigTest;
    }
    var winsock = try Winsock.init();
    defer winsock.deinit() catch @panic("Winsock cleanup failed");
    var socket = try winsock.createSocket(.ip4);
    defer socket.close() catch @panic("Socket cleanup failed");
    const port = try windows_abi.createCompletionPort(1);
    defer windows_abi.closeCompletionPort(port);
    try windows_abi.associateCompletionPort(port, @ptrFromInt(try socket.nativeHandle()), 1);
    const connect = try socket.loadConnectEx();
    var overlapped: Overlapped = .{};
    const address = ConnectBuffer.init(try parseAddress("127.0.0.1", 9));
    const incompatible = ConnectBuffer.init(try parseAddress("::1", 9));

    try std.testing.expectError(error.InvalidAddress, connect.connect(&incompatible, &overlapped));
    try std.testing.expectError(error.InvalidArgument, connect.connect(&address, &overlapped));
    try std.testing.expectEqual(@as(usize, 1), winsock.socket_count);
    // Winsock may modify OVERLAPPED.Internal even on synchronous rejection. The
    // observable guarantee is that no completion packet owns the supplied storage.
    var entries: [1]windows_abi.OVERLAPPED_ENTRY = undefined;
    try std.testing.expectEqual(@as(u32, 0), try windows_abi.dequeueCompletions(port, &entries, 0));
}

test "closed sockets reject all transport operations without submitting I/O" {
    const expected = if (is_supported) error.Closed else error.Unsupported;
    var socket: Socket = .{};
    var other: Socket = .{};
    var overlapped: Overlapped = .{};
    var buffer: [1]u8 = undefined;
    var accept_buffer: AcceptBuffer = .{};
    const extensions: AcceptEx = .{
        .listener = &socket,
        .accept_ex = undefined,
        .get_addresses = undefined,
    };

    try std.testing.expectError(expected, socket.nativeHandle());
    try std.testing.expectError(expected, socket.bind(try parseAddress("127.0.0.1", 0)));
    try std.testing.expectError(expected, socket.listen(1));
    try std.testing.expectError(expected, socket.localAddress());
    try std.testing.expectError(expected, socket.setReuseAddress(true));
    try std.testing.expectError(expected, socket.setIpv6Only(true));
    try std.testing.expectError(expected, socket.loadAcceptEx());
    try std.testing.expectError(expected, socket.loadConnectEx());
    try std.testing.expectError(expected, socket.updateConnectContext());
    const connect: ConnectEx = .{ .socket = &socket, .connect_ex = undefined };
    const connect_buffer = ConnectBuffer.init(try parseAddress("127.0.0.1", 9));
    try std.testing.expectError(expected, connect.connect(&connect_buffer, &overlapped));
    try std.testing.expectError(expected, socket.updateAcceptContext(&other));
    try std.testing.expectError(expected, socket.recv(&buffer, &overlapped));
    try std.testing.expectError(expected, socket.send(&buffer, &overlapped));
    try std.testing.expectError(expected, socket.cancel(&overlapped));
    try std.testing.expectError(expected, socket.shutdown(.both));
    try std.testing.expectError(expected, extensions.accept(&other, &accept_buffer, &overlapped));
    try std.testing.expectError(expected, extensions.addresses(&accept_buffer));
}

test "unsupported targets expose callable lifecycle stubs" {
    if (comptime is_supported) {
        return error.SkipZigTest;
    }
    var winsock: Winsock = .{};
    var socket: Socket = .{};

    try std.testing.expectError(error.Unsupported, Winsock.init());
    try std.testing.expectError(error.Unsupported, winsock.createSocket(.ip4));
    try std.testing.expectError(error.Unsupported, winsock.deinit());
    try std.testing.expectError(error.Unsupported, socket.close());
}
