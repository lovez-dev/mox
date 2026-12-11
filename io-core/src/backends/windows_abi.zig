//! Project-owned Windows ABI for completion ports and overlapped Winsock I/O.
//!
//! OS entry points use their SDK linker names and require kernel32, ws2_32, and
//! ntdll (for completion NTSTATUS translation). No stdlib OS wrappers are used.
//! Raw Winsock calls retain SDK return values: WSAStartup returns its error
//! directly; other failures use WSAGetLastError, not GetLastError. Each successful
//! startup must be balanced by cleanup after all sockets and operations finish.
//!
//! Overlapped operations borrow stable OVERLAPPED and payload storage until the
//! completion is dequeued, including after cancellation or closesocket. A return
//! of SOCKET_ERROR with WSA_IO_PENDING is a successful asynchronous submission;
//! other synchronous failures must be handled without waiting for a completion.
//! Immediate success still queues a completion unless suppression was enabled.
//! WSABUF descriptors are captured during submission; their payloads stay borrowed.
//! For IOCP, pass null completion routines and leave OVERLAPPED.hEvent's low bit clear.

const std = @import("std");
const builtin = @import("builtin");
const WINAPI = if (builtin.os.tag == .windows)
    std.lang.CallingConvention.winapi
else
    std.lang.CallingConvention.c;

pub const HANDLE = *anyopaque;
pub const SOCKET = usize;
pub const DWORD = u32;
pub const ULONG_PTR = usize;
pub const BOOL = i32;
pub const WORD = u16;

pub const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(~@as(usize, 0));
pub const INVALID_SOCKET: SOCKET = ~@as(SOCKET, 0);
pub const SOCKET_ERROR: i32 = -1;
pub const INFINITE: DWORD = 0xffffffff;
pub const WAIT_TIMEOUT: DWORD = 258;
pub const ERROR_ACCESS_DENIED: DWORD = 5;
pub const ERROR_INVALID_HANDLE: DWORD = 6;
pub const ERROR_NOT_FOUND: DWORD = 1168;
pub const ERROR_NOT_ENOUGH_MEMORY: DWORD = 8;
pub const ERROR_OUTOFMEMORY: DWORD = 14;
pub const ERROR_ABANDONED_WAIT_0: DWORD = 735;
pub const ERROR_OPERATION_ABORTED: DWORD = 995;
pub const ERROR_IO_PENDING: DWORD = 997;
pub const ERROR_CONNECTION_REFUSED: DWORD = 1225;
pub const ERROR_NO_SYSTEM_RESOURCES: DWORD = 1450;
pub const ERROR_NOT_ENOUGH_QUOTA: DWORD = 1816;

pub const WSA_OPERATION_ABORTED: i32 = 995;
pub const WSA_IO_PENDING: i32 = 997;
pub const WSAEINTR: i32 = 10004;
pub const WSAEACCES: i32 = 10013;
pub const WSAEINVAL: i32 = 10022;
pub const WSAEMFILE: i32 = 10024;
pub const WSAEWOULDBLOCK: i32 = 10035;
pub const WSAEINPROGRESS: i32 = 10036;
pub const WSAENOTSOCK: i32 = 10038;
pub const WSAEOPNOTSUPP: i32 = 10045;
pub const WSAEAFNOSUPPORT: i32 = 10047;
pub const WSAEADDRINUSE: i32 = 10048;
pub const WSAEADDRNOTAVAIL: i32 = 10049;
pub const WSAENETDOWN: i32 = 10050;
pub const WSAENETUNREACH: i32 = 10051;
pub const WSAENETRESET: i32 = 10052;
pub const WSAENOPROTOOPT: i32 = 10042;
pub const WSAEPROTONOSUPPORT: i32 = 10043;
pub const WSAEHOSTDOWN: i32 = 10064;
pub const WSAEHOSTUNREACH: i32 = 10065;
pub const WSAECONNABORTED: i32 = 10053;
pub const WSAECONNRESET: i32 = 10054;
pub const WSAENOBUFS: i32 = 10055;
pub const WSAENOTCONN: i32 = 10057;
pub const WSAESHUTDOWN: i32 = 10058;
pub const WSAETIMEDOUT: i32 = 10060;
pub const WSAECONNREFUSED: i32 = 10061;
pub const WSANOTINITIALISED: i32 = 10093;

pub const AF_UNSPEC: i32 = 0;
pub const AF_INET: i32 = 2;
pub const AF_INET6: i32 = 23;
pub const SOCK_STREAM: i32 = 1;
pub const IPPROTO_TCP: i32 = 6;
pub const IPPROTO_IPV6: i32 = 41;
pub const SOL_SOCKET: i32 = 0xffff;
pub const SO_REUSEADDR: i32 = 0x0004;
pub const SO_KEEPALIVE: i32 = 0x0008;
pub const SO_TYPE: i32 = 0x1008;
pub const SO_ERROR: i32 = 0x1007;
pub const SO_UPDATE_ACCEPT_CONTEXT: i32 = 0x700b;
pub const TCP_NODELAY: i32 = 1;
pub const IPV6_V6ONLY: i32 = 27;
pub const SOMAXCONN: i32 = 0x7fffffff;
pub const WSA_FLAG_OVERLAPPED: DWORD = 0x01;
pub const WSA_FLAG_NO_HANDLE_INHERIT: DWORD = 0x80;
pub const SIO_GET_EXTENSION_FUNCTION_POINTER: DWORD = 0xc8000006;
pub const SD_RECEIVE: i32 = 0;
pub const SD_SEND: i32 = 1;
pub const SD_BOTH: i32 = 2;
pub const winsock_version: WORD = 0x0202;

pub const OVERLAPPED = extern struct {
    Internal: ULONG_PTR = 0,
    InternalHigh: ULONG_PTR = 0,
    position: extern union {
        offset: extern struct {
            Offset: DWORD,
            OffsetHigh: DWORD,
        },
        Pointer: ?*anyopaque,
    } = .{ .Pointer = null },
    hEvent: ?HANDLE = null,
};

pub const OVERLAPPED_ENTRY = extern struct {
    lpCompletionKey: ULONG_PTR,
    lpOverlapped: ?*OVERLAPPED,
    Internal: ULONG_PTR,
    dwNumberOfBytesTransferred: DWORD,
};

pub const WSABUF = extern struct {
    len: u32,
    buf: ?[*]u8,
};

/// Ports and address bytes use network byte order; family and scope ID use host order.
pub const sockaddr = extern struct {
    sa_family: u16,
    sa_data: [14]u8,
};

pub const IN_ADDR = extern struct {
    s_addr: u32,
};

pub const IN6_ADDR = extern union {
    Byte: [16]u8,
    Word: [8]u16,
};

pub const sockaddr_in = extern struct {
    sin_family: u16 = AF_INET,
    sin_port: u16 = 0,
    sin_addr: IN_ADDR = .{ .s_addr = 0 },
    sin_zero: [8]u8 = @splat(0),
};

pub const sockaddr_in6 = extern struct {
    sin6_family: u16 = AF_INET6,
    sin6_port: u16 = 0,
    sin6_flowinfo: u32 = 0,
    sin6_addr: IN6_ADDR = .{ .Byte = @splat(0) },
    sin6_scope_id: u32 = 0,
};

pub const sockaddr_storage = extern struct {
    ss_family: u16,
    __ss_pad1: [6]u8,
    __ss_align: i64 align(8),
    __ss_pad2: [112]u8,
};

pub const GUID = extern struct {
    Data1: u32,
    Data2: u16,
    Data3: u16,
    Data4: [8]u8,
};

// WSADATA changes field order under _WIN64, not just pointer size/alignment.
pub const WSADATA = if (@sizeOf(usize) == 8) extern struct {
    wVersion: WORD,
    wHighVersion: WORD,
    iMaxSockets: u16,
    iMaxUdpDg: u16,
    lpVendorInfo: ?[*:0]u8,
    szDescription: [257]u8,
    szSystemStatus: [129]u8,
} else extern struct {
    wVersion: WORD,
    wHighVersion: WORD,
    szDescription: [257]u8,
    szSystemStatus: [129]u8,
    iMaxSockets: u16,
    iMaxUdpDg: u16,
    lpVendorInfo: ?[*:0]u8,
};

pub const WSAPROTOCOLCHAIN = extern struct {
    ChainLen: i32,
    ChainEntries: [7]DWORD,
};

pub const WSAPROTOCOL_INFOW = extern struct {
    dwServiceFlags1: DWORD,
    dwServiceFlags2: DWORD,
    dwServiceFlags3: DWORD,
    dwServiceFlags4: DWORD,
    dwProviderFlags: DWORD,
    ProviderId: GUID,
    dwCatalogEntryId: DWORD,
    ProtocolChain: WSAPROTOCOLCHAIN,
    iVersion: i32,
    iAddressFamily: i32,
    iMaxSockAddr: i32,
    iMinSockAddr: i32,
    iSocketType: i32,
    iProtocol: i32,
    iProtocolMaxOffset: i32,
    iNetworkByteOrder: i32,
    iSecurityScheme: i32,
    dwMessageSize: DWORD,
    dwProviderReserved: DWORD,
    szProtocol: [256]u16,
};

pub const WsaCompletionRoutine = *const fn (
    error_code: DWORD,
    bytes_transferred: DWORD,
    overlapped: *OVERLAPPED,
    flags: DWORD,
) callconv(WINAPI) void;

pub extern "kernel32" fn CreateIoCompletionPort(
    FileHandle: HANDLE,
    ExistingCompletionPort: ?HANDLE,
    CompletionKey: ULONG_PTR,
    NumberOfConcurrentThreads: DWORD,
) callconv(WINAPI) ?HANDLE;

pub extern "kernel32" fn GetQueuedCompletionStatusEx(
    CompletionPort: HANDLE,
    lpCompletionPortEntries: [*]OVERLAPPED_ENTRY,
    ulCount: DWORD,
    ulNumEntriesRemoved: *DWORD,
    dwMilliseconds: DWORD,
    fAlertable: BOOL,
) callconv(WINAPI) BOOL;

pub extern "kernel32" fn PostQueuedCompletionStatus(
    CompletionPort: HANDLE,
    dwNumberOfBytesTransferred: DWORD,
    dwCompletionKey: ULONG_PTR,
    lpOverlapped: ?*OVERLAPPED,
) callconv(WINAPI) BOOL;

pub extern "kernel32" fn GetLastError() callconv(WINAPI) DWORD;
pub extern "kernel32" fn CancelIoEx(
    hFile: HANDLE,
    lpOverlapped: ?*OVERLAPPED,
) callconv(WINAPI) BOOL;
pub extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(WINAPI) BOOL;
extern "ntdll" fn RtlNtStatusToDosError(Status: i32) callconv(WINAPI) DWORD;

pub extern "ws2_32" fn WSAStartup(
    wVersionRequested: WORD,
    lpWSAData: *WSADATA,
) callconv(WINAPI) i32;
pub extern "ws2_32" fn WSACleanup() callconv(WINAPI) i32;
pub extern "ws2_32" fn WSAGetLastError() callconv(WINAPI) i32;

pub extern "ws2_32" fn WSASocketW(
    af: i32,
    socket_type: i32,
    protocol: i32,
    lpProtocolInfo: ?*WSAPROTOCOL_INFOW,
    g: u32,
    dwFlags: DWORD,
) callconv(WINAPI) SOCKET;

/// Address and option lengths are bytes, not element counts. Output lengths are
/// in/out capacities; other output values are valid only on successful return.
pub extern "ws2_32" fn bind(s: SOCKET, name: *const sockaddr, namelen: i32) callconv(WINAPI) i32;
pub extern "ws2_32" fn listen(s: SOCKET, backlog: i32) callconv(WINAPI) i32;
pub extern "ws2_32" fn getsockname(s: SOCKET, name: *sockaddr, namelen: *i32) callconv(WINAPI) i32;
pub extern "ws2_32" fn setsockopt(
    s: SOCKET,
    level: i32,
    optname: i32,
    optval: ?[*]const u8,
    optlen: i32,
) callconv(WINAPI) i32;

pub extern "ws2_32" fn getsockopt(
    s: SOCKET,
    level: i32,
    optname: i32,
    optval: [*]u8,
    optlen: *i32,
) callconv(WINAPI) i32;

pub extern "ws2_32" fn closesocket(s: SOCKET) callconv(WINAPI) i32;
pub extern "ws2_32" fn shutdown(s: SOCKET, how: i32) callconv(WINAPI) i32;

/// Buffer sizes and returned counts are bytes. Null buffers require zero lengths.
/// For synchronous extension lookup pass null overlapped and completion routine.
pub extern "ws2_32" fn WSAIoctl(
    s: SOCKET,
    dwIoControlCode: DWORD,
    lpvInBuffer: ?*anyopaque,
    cbInBuffer: DWORD,
    lpvOutBuffer: ?*anyopaque,
    cbOutBuffer: DWORD,
    lpcbBytesReturned: *DWORD,
    lpOverlapped: ?*OVERLAPPED,
    lpCompletionRoutine: ?WsaCompletionRoutine,
) callconv(WINAPI) i32;

/// Buffer counts are WSABUF elements. Use null byte-count outputs for overlapped
/// calls and read completion results instead. Flags are captured during submission.
pub extern "ws2_32" fn WSARecv(
    s: SOCKET,
    lpBuffers: [*]WSABUF,
    dwBufferCount: DWORD,
    lpNumberOfBytesRecvd: ?*DWORD,
    lpFlags: *DWORD,
    lpOverlapped: ?*OVERLAPPED,
    lpCompletionRoutine: ?WsaCompletionRoutine,
) callconv(WINAPI) i32;

pub extern "ws2_32" fn WSASend(
    s: SOCKET,
    lpBuffers: [*]WSABUF,
    dwBufferCount: DWORD,
    lpNumberOfBytesSent: ?*DWORD,
    dwFlags: DWORD,
    lpOverlapped: ?*OVERLAPPED,
    lpCompletionRoutine: ?WsaCompletionRoutine,
) callconv(WINAPI) i32;

/// Obtain these provider-specific pointers with WSAIoctl and the corresponding
/// GUID, using a socket from the provider that will perform the accept. These are
/// extension pointers, not imports from mswsock. AcceptEx borrows an unbound accept
/// socket, OVERLAPPED, and output buffer until completion. Each address region must
/// fit its sockaddr plus 16 bytes; total buffer size also includes receive bytes.
/// After success set SO_UPDATE_ACCEPT_CONTEXT before normal accepted-socket use.
pub const AcceptEx = *const fn (
    sListenSocket: SOCKET,
    sAcceptSocket: SOCKET,
    lpOutputBuffer: *anyopaque,
    dwReceiveDataLength: DWORD,
    dwLocalAddressLength: DWORD,
    dwRemoteAddressLength: DWORD,
    lpdwBytesReceived: *DWORD,
    lpOverlapped: *OVERLAPPED,
) callconv(WINAPI) BOOL;

/// Pass the same buffer and lengths supplied to AcceptEx. Returned addresses
/// borrow that buffer and remain valid only while it is alive and unchanged.
pub const GetAcceptExSockaddrs = *const fn (
    lpOutputBuffer: *anyopaque,
    dwReceiveDataLength: DWORD,
    dwLocalAddressLength: DWORD,
    dwRemoteAddressLength: DWORD,
    LocalSockaddr: *?*sockaddr,
    LocalSockaddrLength: *i32,
    RemoteSockaddr: *?*sockaddr,
    RemoteSockaddrLength: *i32,
) callconv(WINAPI) void;

/// ConnectEx requires a bound socket. Both address and OVERLAPPED storage remain
/// borrowed through dequeue; call SO_UPDATE_CONNECT_CONTEXT after success.
pub const ConnectEx = *const fn (
    s: SOCKET,
    name: *const sockaddr,
    namelen: i32,
    lpSendBuffer: ?*const anyopaque,
    dwSendDataLength: DWORD,
    lpdwBytesSent: ?*DWORD,
    lpOverlapped: *OVERLAPPED,
) callconv(WINAPI) BOOL;

pub const SO_UPDATE_CONNECT_CONTEXT: i32 = 0x7010;
pub const WSAID_CONNECTEX: GUID = .{
    .Data1 = 0x25a207b9,
    .Data2 = 0xddf3,
    .Data3 = 0x4660,
    .Data4 = .{ 0x8e, 0xe9, 0x76, 0xe5, 0x8c, 0x74, 0x06, 0x3e },
};
pub const WSAID_ACCEPTEX: GUID = .{
    .Data1 = 0xb5367df1,
    .Data2 = 0xcbac,
    .Data3 = 0x11cf,
    .Data4 = .{ 0x95, 0xca, 0x00, 0x80, 0x5f, 0x48, 0xa1, 0x92 },
};
pub const WSAID_GETACCEPTEXSOCKADDRS: GUID = .{
    .Data1 = 0xb5367df2,
    .Data2 = 0xcbac,
    .Data3 = 0x11cf,
    .Data4 = .{ 0x95, 0xca, 0x00, 0x80, 0x5f, 0x48, 0xa1, 0x92 },
};

pub const CompletionPortError = error{
    Closed,
    InvalidHandle,
    AccessDenied,
    SystemResources,
    Unexpected,
};

/// Owns the returned port. Exactly one create attempt; no retries or socket startup.
pub fn createCompletionPort(concurrency: u32) CompletionPortError!HANDLE {
    const port = CreateIoCompletionPort(
        INVALID_HANDLE_VALUE,
        null,
        0,
        concurrency,
    ) orelse return lastCompletionPortError();
    return port;
}

/// Borrows both handles and leaves their ownership and completion modes unchanged.
pub fn associateCompletionPort(port: HANDLE, handle: HANDLE, key: usize) CompletionPortError!void {
    if (handle == INVALID_HANDLE_VALUE) {
        return error.InvalidHandle;
    }
    _ = CreateIoCompletionPort(handle, port, key, 0) orelse return lastCompletionPortError();
}

/// Requires an owned, live port with all users stopped and outstanding I/O drained.
/// Matches Poller.deinit's void contract: one close attempt, without retrying.
pub fn closeCompletionPort(port: HANDLE) void {
    _ = CloseHandle(port);
}

/// Null overlapped denotes an application wake. Other operations remain borrowed.
pub fn postCompletion(
    port: HANDLE,
    bytes_transferred: u32,
    key: usize,
    overlapped: ?*OVERLAPPED,
) CompletionPortError!void {
    if (PostQueuedCompletionStatus(port, bytes_transferred, key, overlapped) == 0) {
        return lastCompletionPortError();
    }
}

/// One non-alertable dequeue attempt. Only entries[0..count] are initialized on
/// success. Empty output consumes nothing. Timeout returns zero, without retrying.
pub fn dequeueCompletions(
    port: HANDLE,
    entries: []OVERLAPPED_ENTRY,
    timeout_ms: u32,
) CompletionPortError!u32 {
    if (entries.len == 0) {
        return 0;
    }
    var removed: u32 = 0;
    const succeeded = GetQueuedCompletionStatusEx(
        port,
        entries.ptr,
        @intCast(entries.len),
        &removed,
        timeout_ms,
        0,
    );
    if (succeeded == 0) {
        const code = GetLastError();
        if (code == WAIT_TIMEOUT) {
            return 0;
        }
        return mapCompletionPortError(code);
    }
    return removed;
}

fn lastCompletionPortError() CompletionPortError {
    return mapCompletionPortError(GetLastError());
}

fn mapCompletionPortError(code: u32) CompletionPortError {
    return switch (code) {
        ERROR_ACCESS_DENIED => error.AccessDenied,
        ERROR_INVALID_HANDLE => error.InvalidHandle,
        ERROR_NOT_ENOUGH_MEMORY,
        ERROR_OUTOFMEMORY,
        ERROR_NO_SYSTEM_RESOURCES,
        ERROR_NOT_ENOUGH_QUOTA,
        => error.SystemResources,
        ERROR_ABANDONED_WAIT_0 => error.Closed,
        else => error.Unexpected,
    };
}

/// GQCSEx reports per-operation NTSTATUS in Internal, not GetLastError values.
/// Preserve the low 32 bits of the pointer-sized field before conversion.
pub fn completionError(status: usize) u32 {
    const ntstatus: u32 = @truncate(status);
    if (ntstatus == 0) {
        return 0;
    }
    return RtlNtStatusToDosError(@bitCast(ntstatus));
}

comptime {
    const wide = @sizeOf(usize) == 8;
    if (@sizeOf(usize) != 4 and !wide) {
        @compileError("Windows ABI requires 32-bit or 64-bit pointers");
    }
    if (@sizeOf(OVERLAPPED) != (if (wide) @as(usize, 32) else 20) or
        @sizeOf(OVERLAPPED_ENTRY) != (if (wide) @as(usize, 32) else 16) or
        @sizeOf(WSABUF) != (if (wide) @as(usize, 16) else 8) or
        @sizeOf(WSADATA) != (if (wide) @as(usize, 408) else 400))
    {
        @compileError("Windows pointer-dependent ABI layout mismatch");
    }
    if (@sizeOf(sockaddr) != 16 or @sizeOf(sockaddr_in) != 16 or
        @sizeOf(sockaddr_in6) != 28 or @sizeOf(sockaddr_storage) != 128 or
        @alignOf(sockaddr_storage) != 8 or @sizeOf(GUID) != 16 or
        @sizeOf(WSAPROTOCOL_INFOW) != 628)
    {
        @compileError("Windows socket ABI layout mismatch");
    }
}

test "overlapped and completion entries match Windows pointer-sized ABI" {
    const pointer_size = @sizeOf(usize);
    try std.testing.expectEqual(pointer_size, @alignOf(OVERLAPPED));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(OVERLAPPED, "Internal"));
    try std.testing.expectEqual(pointer_size, @offsetOf(OVERLAPPED, "InternalHigh"));
    try std.testing.expectEqual(2 * pointer_size, @offsetOf(OVERLAPPED, "position"));
    try std.testing.expectEqual(2 * pointer_size + 8, @offsetOf(OVERLAPPED, "hEvent"));
    try std.testing.expectEqual(pointer_size, @alignOf(OVERLAPPED_ENTRY));
    try std.testing.expectEqual(pointer_size, @offsetOf(OVERLAPPED_ENTRY, "lpOverlapped"));
    try std.testing.expectEqual(2 * pointer_size, @offsetOf(OVERLAPPED_ENTRY, "Internal"));
    try std.testing.expectEqual(
        3 * pointer_size,
        @offsetOf(OVERLAPPED_ENTRY, "dwNumberOfBytesTransferred"),
    );

    const operation: OVERLAPPED = .{};
    try std.testing.expectEqual(@as(usize, 0), operation.Internal);
    try std.testing.expectEqual(@as(usize, 0), operation.InternalHigh);
    try std.testing.expectEqual(@as(?*anyopaque, null), operation.position.Pointer);
    try std.testing.expectEqual(@as(?HANDLE, null), operation.hEvent);
}

test "Winsock buffers startup data and protocol info match SDK layout" {
    const wide = @sizeOf(usize) == 8;
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(WSABUF, "len"));
    try std.testing.expectEqual(@sizeOf(usize), @offsetOf(WSABUF, "buf"));
    try std.testing.expectEqual(@sizeOf(usize), @alignOf(WSABUF));
    try std.testing.expectEqual(
        @as(usize, if (wide) 16 else 4),
        @offsetOf(WSADATA, "szDescription"),
    );
    try std.testing.expectEqual(
        @as(usize, if (wide) 8 else 396),
        @offsetOf(WSADATA, "lpVendorInfo"),
    );
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(WSAPROTOCOL_INFOW, "ProviderId"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(WSAPROTOCOL_INFOW, "ProtocolChain"));
    try std.testing.expectEqual(@as(usize, 116), @offsetOf(WSAPROTOCOL_INFOW, "szProtocol"));
}

test "socket addresses preserve Windows family offsets and alignment" {
    try std.testing.expectEqual(@as(usize, 2), @alignOf(sockaddr));
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(sockaddr, "sa_data"));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(sockaddr_in));
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(sockaddr_in, "sin_port"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(sockaddr_in, "sin_addr"));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(sockaddr_in6));
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(sockaddr_in6, "sin6_port"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(sockaddr_in6, "sin6_addr"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(sockaddr_in6, "sin6_scope_id"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(sockaddr_storage, "__ss_align"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(sockaddr_storage, "__ss_pad2"));
}

test "completion port errors retain existing classifications" {
    try std.testing.expectEqual(error.AccessDenied, mapCompletionPortError(ERROR_ACCESS_DENIED));
    try std.testing.expectEqual(error.InvalidHandle, mapCompletionPortError(ERROR_INVALID_HANDLE));
    try std.testing.expectEqual(
        error.SystemResources,
        mapCompletionPortError(ERROR_NOT_ENOUGH_MEMORY),
    );
    try std.testing.expectEqual(error.SystemResources, mapCompletionPortError(ERROR_OUTOFMEMORY));
    try std.testing.expectEqual(
        error.SystemResources,
        mapCompletionPortError(ERROR_NO_SYSTEM_RESOURCES),
    );
    try std.testing.expectEqual(
        error.SystemResources,
        mapCompletionPortError(ERROR_NOT_ENOUGH_QUOTA),
    );
    try std.testing.expectEqual(error.Closed, mapCompletionPortError(ERROR_ABANDONED_WAIT_0));
    try std.testing.expectEqual(error.Unexpected, mapCompletionPortError(0xffffffff));
}

test "native refused connection status maps to Win32 rather than Winsock error" {
    if (builtin.os.tag != .windows) {
        return error.SkipZigTest;
    }
    // STATUS_CONNECTION_REFUSED is carried in OVERLAPPED_ENTRY.Internal by IOCP.
    try std.testing.expectEqual(ERROR_CONNECTION_REFUSED, completionError(0xc0000236));
}

test "native Winsock ABI creates a loopback listener and loads accept extensions" {
    if (builtin.os.tag != .windows) {
        return error.SkipZigTest;
    }
    var startup_data: WSADATA = undefined;
    try std.testing.expectEqual(@as(i32, 0), WSAStartup(winsock_version, &startup_data));
    defer _ = WSACleanup();
    try std.testing.expectEqual(winsock_version, startup_data.wVersion);

    const socket = WSASocketW(
        AF_INET,
        SOCK_STREAM,
        IPPROTO_TCP,
        null,
        0,
        WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT,
    );
    try std.testing.expect(socket != INVALID_SOCKET);
    defer _ = closesocket(socket);

    var keepalive: i32 = 1;
    try std.testing.expectEqual(@as(i32, 0), setsockopt(
        socket,
        SOL_SOCKET,
        SO_KEEPALIVE,
        std.mem.asBytes(&keepalive),
        @sizeOf(i32),
    ));
    keepalive = 0;
    var option_length: i32 = @sizeOf(i32);
    try std.testing.expectEqual(@as(i32, 0), getsockopt(
        socket,
        SOL_SOCKET,
        SO_KEEPALIVE,
        std.mem.asBytes(&keepalive),
        &option_length,
    ));
    try std.testing.expectEqual(@as(i32, 1), keepalive);
    try std.testing.expect(option_length > 0 and option_length <= @sizeOf(i32));

    // Byte representation is 127.0.0.1 on either target endianness.
    var address: sockaddr_in = .{
        .sin_addr = .{ .s_addr = @bitCast([4]u8{ 127, 0, 0, 1 }) },
    };
    try std.testing.expectEqual(@as(i32, 0), bind(
        socket,
        @ptrCast(&address),
        @sizeOf(sockaddr_in),
    ));
    try std.testing.expectEqual(@as(i32, 0), listen(socket, 1));
    var address_length: i32 = @sizeOf(sockaddr_in);
    try std.testing.expectEqual(@as(i32, 0), getsockname(
        socket,
        @ptrCast(&address),
        &address_length,
    ));
    try std.testing.expectEqual(@as(i32, @sizeOf(sockaddr_in)), address_length);
    try std.testing.expectEqual(@as(u16, AF_INET), address.sin_family);
    try std.testing.expect(address.sin_port != 0);

    var accept_guid = WSAID_ACCEPTEX;
    var accept_ex: ?AcceptEx = null;
    var bytes_returned: DWORD = 0;
    try std.testing.expectEqual(@as(i32, 0), WSAIoctl(
        socket,
        SIO_GET_EXTENSION_FUNCTION_POINTER,
        &accept_guid,
        @sizeOf(GUID),
        @ptrCast(&accept_ex),
        @sizeOf(@TypeOf(accept_ex)),
        &bytes_returned,
        null,
        null,
    ));
    try std.testing.expect(accept_ex != null);
    try std.testing.expectEqual(@as(DWORD, @sizeOf(AcceptEx)), bytes_returned);

    var addresses_guid = WSAID_GETACCEPTEXSOCKADDRS;
    var get_addresses: ?GetAcceptExSockaddrs = null;
    try std.testing.expectEqual(@as(i32, 0), WSAIoctl(
        socket,
        SIO_GET_EXTENSION_FUNCTION_POINTER,
        &addresses_guid,
        @sizeOf(GUID),
        @ptrCast(&get_addresses),
        @sizeOf(@TypeOf(get_addresses)),
        &bytes_returned,
        null,
        null,
    ));
    try std.testing.expect(get_addresses != null);
    try std.testing.expectEqual(@as(DWORD, @sizeOf(GetAcceptExSockaddrs)), bytes_returned);

    // Link-check the remaining transport entry points without submitting I/O.
    std.mem.doNotOptimizeAway(&WSARecv);
    std.mem.doNotOptimizeAway(&WSASend);
    std.mem.doNotOptimizeAway(&shutdown);
    try std.testing.expectEqual(SOCKET_ERROR, closesocket(INVALID_SOCKET));
    try std.testing.expectEqual(WSAENOTSOCK, WSAGetLastError());
}
