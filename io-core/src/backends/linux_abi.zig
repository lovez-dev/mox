//! Project-owned Linux raw syscall boundary for x86_64 and aarch64.
//!
//! All syscall numbers, register conventions, layouts, and errno translation live here.
//! Socket/ring calls use raw syscalls; monotonic time uses the libc or stdlib vDSO entry.
//! Socket and poller helpers translate failures into their respective error sets.
//! Socket calls make one attempt; poller retry/deadline policy remains with its owner.
//! Buffers and descriptors are borrowed until return; successful creation transfers
//! ownership. No call retains user buffers. closeOnce never retries, even after EINTR.

const std = @import("std");
const builtin = @import("builtin");
const uring_abi = @import("uring_abi.zig");

pub const Address = std.Io.net.IpAddress;
pub const Family = enum { ip4, ip6 };
pub const ShutdownHow = enum { recv, send, both };
pub const Control = enum { add, modify, delete };
pub const SocketError = error{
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
pub const PollError = error{
    Unsupported,
    InvalidDescriptor,
    InvalidArgument,
    AlreadyRegistered,
    NotRegistered,
    AccessDenied,
    ResourceLimit,
    SystemResources,
    Interrupted,
    WouldBlock,
    Unexpected,
};
pub const Accepted = struct { fd: i32, peer: Address };
pub const Interest = struct {
    readable: bool = false,
    writable: bool = false,
    priority: bool = false,
    edge_triggered: bool = true,
};
pub const Event = struct {
    token: u64,
    readable: bool,
    writable: bool,
    priority: bool,
    failed: bool,
    hangup: bool,
    read_closed: bool,
};

// Linux x86_64 uses packed epoll_event (12-byte stride), whereas aarch64 uses
// natural alignment (16-byte stride). Never cast this array to application events.
const EpollEvent = extern struct {
    events: u32 align(if (builtin.cpu.arch == .x86_64) 1 else 4),
    data: u64 align(if (builtin.cpu.arch == .x86_64) 1 else 8),
};
pub const SockLen = u32;
const SockAddr4 = extern struct {
    family: u16 = af_inet,
    port: u16,
    address: [4]u8,
    padding: [8]u8 = @splat(0),
};
const SockAddr6 = extern struct {
    family: u16 = af_inet6,
    port: u16,
    flow: u32,
    address: [16]u8,
    scope: u32,
};
pub const SockStorage = extern struct {
    family: u16 align(8) = 0,
    padding: [126]u8 = @splat(0),
};
pub const Encoded = struct { storage: SockStorage, len: SockLen };
const Timespec = extern struct { seconds: i64, nanoseconds: i64 };

const af_inet = 2;
const af_inet6 = 10;
const sock_stream = 1;
const nonblock = 0x800;
const cloexec = 0x80000;
const sol_socket = 1;
const so_reuseaddr = 2;
const so_error = 4;
const ipproto_tcp = 6;
const ipproto_ipv6 = 41;
const ipv6_v6only = 26;
const msg_dontwait = 0x40;
const msg_nosignal = 0x4000;
const epoll_in = 0x001;
const epoll_pri = 0x002;
const epoll_out = 0x004;
const epoll_err = 0x008;
const epoll_hup = 0x010;
const epoll_rdhup = 0x2000;
const epoll_et = 0x80000000;
const epoll_ctl_add = 1;
const epoll_ctl_del = 2;
const epoll_ctl_mod = 3;
const shut_rd = 0;
const shut_wr = 1;
const shut_rdwr = 2;
const f_getfd = 1;
const f_getfl = 3;
const fd_cloexec = 1;
const clock_monotonic = 1;
const kernel_sigset_size = 8;

const errno_codes = struct {
    const perm = 1;
    const noent = 2;
    const intr = 4;
    const badf = 9;
    const again = 11;
    const nomem = 12;
    const acces = 13;
    const exist = 17;
    const inval = 22;
    const nfile = 23;
    const mfile = 24;
    const nospc = 28;
    const pipe = 32;
    const nosys = 38;
    const nonet = 64;
    const proto = 71;
    const notsock = 88;
    const noprotoopt = 92;
    const protonosupport = 93;
    const opnotsupp = 95;
    const afnosupport = 97;
    const addrinuse = 98;
    const addrnotavail = 99;
    const netdown = 100;
    const netunreach = 101;
    const connaborted = 103;
    const connreset = 104;
    const nobufs = 105;
    const notconn = 107;
    const shutdown = 108;
    const timedout = 110;
    const connrefused = 111;
    const hostdown = 112;
    const hostunreach = 113;
    const already = 114;
    const inprogress = 115;
};

// The register convention follows the project's native Linux ABI. Syscall numbers
// are checked against Linux UAPI asm/unistd_64.h for each supported architecture.
const nr = struct {
    const read = number(0, 63);
    const write = number(1, 64);
    const close = number(3, 57);
    const socket = number(41, 198);
    const connect = number(42, 203);
    const sendto = number(44, 206);
    const recvfrom = number(45, 207);
    const shutdown = number(48, 210);
    const bind = number(49, 200);
    const listen = number(50, 201);
    const getsockname = number(51, 204);
    const setsockopt = number(54, 208);
    const getsockopt = number(55, 209);
    const fcntl = number(72, 25);
    const clock_gettime = number(228, 113);
    const epoll_ctl = number(233, 21);
    const epoll_pwait = number(281, 22);
    const accept4 = number(288, 242);
    const eventfd2 = number(290, 19);
    const epoll_create1 = number(291, 20);
    const pipe2 = number(293, 59);
    const mmap = number(9, 222);
    const munmap = number(11, 215);
    const io_uring_setup = number(425, 425);
    const io_uring_enter = number(426, 426);
    const io_uring_register = number(427, 427);
};

fn number(x86_64: usize, aarch64: usize) usize {
    return switch (builtin.cpu.arch) {
        .x86_64 => x86_64,
        .aarch64 => aarch64,
        else => @compileError("unsupported Linux architecture"),
    };
}

// Linux preserves the low SIMD lanes, but may clear SVE predicates and upper lanes.
// An SVE build must not keep those values live across svc.
const arm_clobbers: std.lang.assembly.Clobbers = if (builtin.cpu.arch == .aarch64 and
    builtin.zig_backend != .stage2_aarch64 and builtin.cpu.has(.aarch64, .sve))
    .{
        .memory = true,
        .p0 = true,
        .p1 = true,
        .p2 = true,
        .p3 = true,
        .p4 = true,
        .p5 = true,
        .p6 = true,
        .p7 = true,
        .p8 = true,
        .p9 = true,
        .p10 = true,
        .p11 = true,
        .p12 = true,
        .p13 = true,
        .p14 = true,
        .p15 = true,
        .z0 = true,
        .z1 = true,
        .z2 = true,
        .z3 = true,
        .z4 = true,
        .z5 = true,
        .z6 = true,
        .z7 = true,
        .z8 = true,
        .z9 = true,
        .z10 = true,
        .z11 = true,
        .z12 = true,
        .z13 = true,
        .z14 = true,
        .z15 = true,
        .z16 = true,
        .z17 = true,
        .z18 = true,
        .z19 = true,
        .z20 = true,
        .z21 = true,
        .z22 = true,
        .z23 = true,
        .z24 = true,
        .z25 = true,
        .z26 = true,
        .z27 = true,
        .z28 = true,
        .z29 = true,
        .z30 = true,
        .z31 = true,
    }
else
    .{ .memory = true };

// Keep syscall numbers and register handling private. The memory clobber covers
// kernel reads/writes through pointer arguments.
fn syscall(syscall_number: usize, args: [6]usize) isize {
    if (comptime builtin.os.tag != .linux) {
        return -errno_codes.nosys;
    }
    if (builtin.cpu.arch == .x86_64) {
        return asm volatile ("syscall"
            : [result] "={rax}" (-> isize),
            : [n] "{rax}" (syscall_number),
              [a] "{rdi}" (args[0]),
              [b] "{rsi}" (args[1]),
              [c] "{rdx}" (args[2]),
              [d] "{r10}" (args[3]),
              [e] "{r8}" (args[4]),
              [f] "{r9}" (args[5]),
            : .{ .rcx = true, .r11 = true, .memory = true });
    } else if (builtin.cpu.arch == .aarch64) {
        return asm volatile ("svc #0"
            : [result] "={x0}" (-> isize),
            : [n] "{x8}" (syscall_number),
              [a] "{x0}" (args[0]),
              [b] "{x1}" (args[1]),
              [c] "{x2}" (args[2]),
              [d] "{x3}" (args[3]),
              [e] "{x4}" (args[4]),
              [f] "{x5}" (args[5]),
            : arm_clobbers);
    } else {
        @compileError("unsupported Linux architecture");
    }
}

// Sign extension is required for negative fds and epoll's infinite timeout (-1).
fn signedArg(value: i32) usize {
    return @bitCast(@as(isize, value));
}

/// Returns a positive kernel errno for -4095..-1, or zero for any other result.
pub fn errno(result: isize) i32 {
    return if (result < 0 and result >= -4095) @intCast(-result) else 0;
}

/// Raw io_uring calls borrow caller-owned UAPI records until return; no retries.
/// params must point to writable Parameters storage initialized by the caller.
pub fn uringSetup(entries: u32, params: *anyopaque) isize {
    return syscall(nr.io_uring_setup, .{ entries, @intFromPtr(params), 0, 0, 0, 0 });
}

/// arg must satisfy the selected opcode's layout and count, and remain valid until return.
pub fn uringRegister(fd: i32, opcode: u32, arg: *anyopaque, count: u32) isize {
    return syscall(nr.io_uring_register, .{
        signedArg(fd), opcode, @intFromPtr(arg), count, 0, 0,
    });
}

/// With EXT_ARG, args points to WaitArguments; otherwise it is a kernel signal mask.
/// null supplies no optional record. Borrowed records and pointees live until return.
pub fn uringEnter(
    fd: i32,
    submit: u32,
    minimum: u32,
    flags: u32,
    args: ?*const anyopaque,
) isize {
    const argument_size: usize = if (flags & uring_abi.enter_ext_arg != 0)
        @sizeOf(uring_abi.WaitArguments)
    else
        kernel_sigset_size;
    return syscall(nr.io_uring_enter, .{
        signedArg(fd),                                   submit,        minimum, flags,
        if (args) |pointer| @intFromPtr(pointer) else 0, argument_size,
    });
}

/// Raw mmap; length and offset are bytes. On success the caller owns the mapping
/// until munmap. Check errno before interpreting the result bits as an address.
pub fn mmap(
    address: ?*anyopaque,
    length: usize,
    protection: u32,
    flags: u32,
    fd: i32,
    offset: usize,
) isize {
    return syscall(nr.mmap, .{
        if (address) |pointer| @intFromPtr(pointer) else 0,
        length,
        protection,
        flags,
        signedArg(fd),
        offset,
    });
}

/// Releases a mapping; bytes must span the original mapping and no users may remain.
pub fn munmap(bytes: []u8) isize {
    return syscall(nr.munmap, .{ @intFromPtr(bytes.ptr), bytes.len, 0, 0, 0, 0 });
}

/// Creates an initially zero, nonblocking CLOEXEC eventfd owned by the caller.
pub fn eventfd() isize {
    return syscall(nr.eventfd2, .{ 0, nonblock | cloexec, 0, 0, 0, 0 });
}

/// Borrows writable bytes until return; only a successful read prefix is initialized.
/// Empty buffers reach the kernel. Errors leave the buffer unspecified; no retries.
pub fn read(fd: i32, buffer: []u8) isize {
    return syscall(nr.read, .{ signedArg(fd), @intFromPtr(buffer.ptr), buffer.len, 0, 0, 0 });
}

/// Borrows immutable bytes until return; may consume a short prefix. No retries.
pub fn write(fd: i32, buffer: []const u8) isize {
    return syscall(nr.write, .{ signedArg(fd), @intFromPtr(buffer.ptr), buffer.len, 0, 0, 0 });
}

/// Makes one close attempt. Never retry, including after EINTR: Linux releases the fd.
pub fn close(fd: i32) isize {
    return syscall(nr.close, .{ signedArg(fd), 0, 0, 0, 0, 0 });
}

comptime {
    if (builtin.os.tag == .linux and
        builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64)
    {
        @compileError("linux_abi supports Linux x86_64 and aarch64");
    }
    std.debug.assert(@sizeOf(i32) == 4 and @sizeOf(SockLen) == 4);
    std.debug.assert(@sizeOf(SockAddr4) == 16 and @sizeOf(SockAddr6) == 28);
    std.debug.assert(@offsetOf(SockAddr6, "scope") == 24);
    std.debug.assert(@sizeOf(SockStorage) == 128 and @alignOf(SockStorage) >= 8);
    std.debug.assert(@sizeOf(usize) == 8);
    std.debug.assert(@sizeOf(Timespec) == 16 and @offsetOf(Timespec, "nanoseconds") == 8);
    const packed_event = builtin.cpu.arch == .x86_64;
    std.debug.assert(@sizeOf(EpollEvent) == (if (packed_event) @as(usize, 12) else 16));
    std.debug.assert(@offsetOf(EpollEvent, "data") == (if (packed_event) @as(usize, 4) else 8));
}

pub fn mapSocketError(code: i32) SocketError {
    return switch (code) {
        errno_codes.again => error.WouldBlock,
        errno_codes.intr => error.Interrupted,
        errno_codes.badf, errno_codes.notsock => error.InvalidDescriptor,
        errno_codes.inval => error.InvalidArgument,
        errno_codes.acces, errno_codes.perm => error.AccessDenied,
        errno_codes.addrinuse => error.AddressInUse,
        errno_codes.addrnotavail => error.AddressNotAvailable,
        errno_codes.connaborted => error.ConnectionAborted,
        errno_codes.connreset => error.ConnectionReset,
        errno_codes.connrefused => error.ConnectionRefused,
        errno_codes.notconn => error.NotConnected,
        errno_codes.pipe, errno_codes.shutdown => error.BrokenPipe,
        errno_codes.netdown => error.NetworkDown,
        errno_codes.netunreach => error.NetworkUnreachable,
        errno_codes.hostunreach => error.HostUnreachable,
        errno_codes.timedout => error.TimedOut,
        errno_codes.mfile, errno_codes.nfile => error.ResourceLimit,
        errno_codes.nomem, errno_codes.nobufs => error.SystemResources,
        errno_codes.nosys,
        errno_codes.afnosupport,
        errno_codes.protonosupport,
        errno_codes.opnotsupp,
        => error.Unsupported,
        else => error.Unexpected,
    };
}

pub fn mapAcceptError(code: i32) SocketError {
    return switch (code) {
        errno_codes.netdown,
        errno_codes.netunreach,
        errno_codes.hostdown,
        errno_codes.hostunreach,
        errno_codes.nonet,
        errno_codes.noprotoopt,
        errno_codes.opnotsupp,
        errno_codes.proto,
        => error.TransientNetworkError,
        else => mapSocketError(code),
    };
}

fn mapPollError(code: i32) PollError {
    return switch (code) {
        errno_codes.intr => error.Interrupted,
        errno_codes.again => error.WouldBlock,
        errno_codes.badf => error.InvalidDescriptor,
        errno_codes.exist => error.AlreadyRegistered,
        errno_codes.noent => error.NotRegistered,
        errno_codes.inval => error.InvalidArgument,
        errno_codes.perm, errno_codes.acces => error.AccessDenied,
        errno_codes.mfile, errno_codes.nfile => error.ResourceLimit,
        errno_codes.nomem, errno_codes.nospc => error.SystemResources,
        errno_codes.nosys => error.Unsupported,
        else => error.Unexpected,
    };
}

fn socketResult(raw: isize) SocketError!usize {
    const code = errno(raw);
    if (code != 0) {
        return mapSocketError(code);
    }
    if (raw < 0) {
        return error.Unexpected;
    }
    return @intCast(raw);
}

fn pollResult(raw: isize) PollError!usize {
    const code = errno(raw);
    if (code != 0) {
        return mapPollError(code);
    }
    if (raw < 0) {
        return error.Unexpected;
    }
    return @intCast(raw);
}

pub fn encode(address: Address) Encoded {
    var encoded: Encoded = .{ .storage = .{}, .len = 0 };
    switch (address) {
        .ip4 => |ip| {
            const value: SockAddr4 = .{
                .port = std.mem.nativeToBig(u16, ip.port),
                .address = ip.bytes,
            };
            @as(*SockAddr4, @ptrCast(&encoded.storage)).* = value;
            encoded.len = @sizeOf(SockAddr4);
        },
        .ip6 => |ip| {
            const value: SockAddr6 = .{
                .port = std.mem.nativeToBig(u16, ip.port),
                .flow = ip.flow,
                .address = ip.bytes,
                .scope = ip.interface.index,
            };
            @as(*SockAddr6, @ptrCast(&encoded.storage)).* = value;
            encoded.len = @sizeOf(SockAddr6);
        },
    }
    return encoded;
}

pub fn decode(storage: *const SockStorage, len: SockLen) SocketError!Address {
    if (len < @sizeOf(u16) or len > 128) {
        return error.InvalidAddress;
    }
    switch (storage.family) {
        af_inet => {
            if (len < @sizeOf(SockAddr4)) {
                return error.InvalidAddress;
            }
            const ip: *const SockAddr4 = @ptrCast(storage);
            return .{ .ip4 = .{
                .bytes = ip.address,
                .port = std.mem.bigToNative(u16, ip.port),
            } };
        },
        af_inet6 => {
            if (len < @sizeOf(SockAddr6)) {
                return error.InvalidAddress;
            }
            const ip: *const SockAddr6 = @ptrCast(storage);
            return .{ .ip6 = .{
                .bytes = ip.address,
                .port = std.mem.bigToNative(u16, ip.port),
                .flow = ip.flow,
                .interface = .{ .index = ip.scope },
            } };
        },
        else => return error.InvalidAddress,
    }
}

/// Returns a new CLOEXEC TCP socket; nonblocking is explicit for test clients too.
pub fn createSocket(family: Family, nonblocking: bool) SocketError!i32 {
    const domain: i32 = switch (family) {
        .ip4 => af_inet,
        .ip6 => af_inet6,
    };
    const flags: i32 = sock_stream | cloexec | (if (nonblocking) @as(i32, nonblock) else 0);
    return @intCast(try socketResult(syscall(nr.socket, .{
        @intCast(domain), @intCast(flags), ipproto_tcp, 0, 0, 0,
    })));
}

pub fn setReuseAddress(fd: i32) SocketError!void {
    try setOption(fd, sol_socket, so_reuseaddr, 1);
}

pub fn setIpv6Only(fd: i32, enabled: bool) SocketError!void {
    try setOption(fd, ipproto_ipv6, ipv6_v6only, @intFromBool(enabled));
}

fn setOption(fd: i32, level: i32, option: i32, value: i32) SocketError!void {
    _ = try socketResult(syscall(nr.setsockopt, .{
        signedArg(fd), @intCast(level), @intCast(option), @intFromPtr(&value), @sizeOf(i32), 0,
    }));
}

pub fn bindSocket(fd: i32, address: Address) SocketError!void {
    const encoded = encode(address);
    _ = try socketResult(syscall(nr.bind, .{
        signedArg(fd), @intFromPtr(&encoded.storage), encoded.len, 0, 0, 0,
    }));
}

pub fn listenSocket(fd: i32, backlog: i32) SocketError!void {
    _ = try socketResult(syscall(nr.listen, .{ signedArg(fd), signedArg(backlog), 0, 0, 0, 0 }));
}

pub fn localAddress(fd: i32) SocketError!Address {
    var storage: SockStorage = .{};
    var len: SockLen = 128;
    _ = try socketResult(syscall(nr.getsockname, .{
        signedArg(fd), @intFromPtr(&storage), @intFromPtr(&len), 0, 0, 0,
    }));
    return decode(&storage, len);
}

pub fn acceptSocket(fd: i32) SocketError!Accepted {
    var storage: SockStorage = .{};
    var len: SockLen = 128;
    const raw = syscall(nr.accept4, .{
        signedArg(fd), @intFromPtr(&storage), @intFromPtr(&len), nonblock | cloexec, 0, 0,
    });
    const code = errno(raw);
    if (code != 0) {
        return mapAcceptError(code);
    }
    if (raw < 0 or raw > std.math.maxInt(i32)) {
        return error.Unexpected;
    }
    const accepted_fd: i32 = @intCast(raw);
    errdefer closeDiscard(accepted_fd);
    return .{ .fd = accepted_fd, .peer = try decode(&storage, len) };
}

/// Empty buffers return zero; otherwise only the returned prefix is initialized.
/// On failure buffer contents are unspecified. No automatic EINTR retry.
pub fn recvSocket(fd: i32, buffer: []u8) SocketError!usize {
    if (buffer.len == 0) {
        return 0;
    }
    return socketResult(syscall(nr.recvfrom, .{
        signedArg(fd), @intFromPtr(buffer.ptr), buffer.len, msg_dontwait, 0, 0,
    }));
}

/// Sends a possibly short prefix with DONTWAIT|NOSIGNAL, suppressing SIGPIPE.
pub fn sendSocket(fd: i32, bytes: []const u8) SocketError!usize {
    if (bytes.len == 0) {
        return 0;
    }
    return socketResult(syscall(nr.sendto, .{
        signedArg(fd), @intFromPtr(bytes.ptr), bytes.len, msg_dontwait | msg_nosignal, 0, 0,
    }));
}

pub fn shutdownSocket(fd: i32, how: ShutdownHow) SocketError!void {
    const direction: i32 = switch (how) {
        .recv => shut_rd,
        .send => shut_wr,
        .both => shut_rdwr,
    };
    _ = try socketResult(syscall(nr.shutdown, .{ signedArg(fd), @intCast(direction), 0, 0, 0, 0 }));
}

/// Starts connect once. false retains a pending handshake; wait for readiness before
/// querying SO_ERROR. EINTR may leave the handshake active and must not restart it.
pub fn connectStart(fd: i32, address: Address) SocketError!bool {
    const encoded = encode(address);
    const raw = syscall(nr.connect, .{
        signedArg(fd), @intFromPtr(&encoded.storage), encoded.len, 0, 0, 0,
    });
    switch (errno(raw)) {
        errno_codes.inprogress, errno_codes.already, errno_codes.intr => return false,
        else => {
            _ = try socketResult(raw);
            return true;
        },
    }
}

/// Queries and clears SO_ERROR. Failure describes the query, not the pending error.
pub fn pendingSocketError(fd: i32) SocketError!?SocketError {
    var code: i32 = 0;
    var len: SockLen = @sizeOf(i32);
    _ = try socketResult(syscall(nr.getsockopt, .{
        signedArg(fd), sol_socket, so_error, @intFromPtr(&code), @intFromPtr(&len), 0,
    }));
    if (len != @sizeOf(i32) or code < 0 or code > std.math.maxInt(u16)) {
        return error.Unexpected;
    }
    return if (code == 0) null else mapSocketError(code);
}

/// Makes exactly one close attempt; the descriptor must not be used or retried.
pub fn closeOnce(fd: i32) SocketError!void {
    _ = try socketResult(close(fd));
}

/// Cleanup cannot recover a released descriptor, regardless of the close result.
pub fn closeDiscard(fd: i32) void {
    _ = close(fd);
}

/// Owns an ABI event allocation; do not copy. Only a successful wait prefix is valid.
pub const PollBatch = struct {
    native: []EpollEvent,

    pub fn init(
        allocator: std.mem.Allocator,
        event_capacity: usize,
    ) std.mem.Allocator.Error!PollBatch {
        return .{ .native = try allocator.alloc(EpollEvent, event_capacity) };
    }

    pub fn deinit(self: *PollBatch, allocator: std.mem.Allocator) void {
        allocator.free(self.native);
        self.native = &.{};
    }

    pub fn capacity(self: PollBatch) usize {
        return self.native.len;
    }

    /// max_events must be 1..capacity and fit i32. Returns at most max_events.
    /// A failure invalidates the batch. The caller handles EINTR and deadlines.
    pub fn wait(self: *PollBatch, fd: i32, max_events: usize, timeout_ms: i32) PollError!usize {
        if (max_events == 0 or max_events > self.native.len or
            max_events > std.math.maxInt(i32))
        {
            return error.InvalidArgument;
        }
        // epoll_pwait is available on both architectures. A null mask keeps epoll_wait
        // semantics; the final argument is the kernel sigset size, not libc sigset_t.
        const count = try pollResult(syscall(nr.epoll_pwait, .{
            signedArg(fd),         @intFromPtr(self.native.ptr), max_events,
            signedArg(timeout_ms), 0,                            kernel_sigset_size,
        }));
        if (count > max_events) {
            return error.Unexpected;
        }
        return count;
    }

    /// index must be within the initialized prefix of the last successful wait.
    /// Copies fields individually, respecting the architecture's native event stride.
    pub fn event(self: PollBatch, index: usize) Event {
        const native = self.native[index];
        return .{
            .token = native.data,
            .readable = native.events & epoll_in != 0,
            .writable = native.events & epoll_out != 0,
            .priority = native.events & epoll_pri != 0,
            .failed = native.events & epoll_err != 0,
            .hangup = native.events & epoll_hup != 0,
            .read_closed = native.events & epoll_rdhup != 0,
        };
    }
};

pub fn createEpoll() PollError!i32 {
    return @intCast(try pollResult(syscall(nr.epoll_create1, .{ cloexec, 0, 0, 0, 0, 0 })));
}

pub fn createEventFd() PollError!i32 {
    return @intCast(try pollResult(eventfd()));
}

pub fn controlEpoll(
    epoll_fd: i32,
    op: Control,
    fd: i32,
    token: u64,
    interest: Interest,
) PollError!void {
    const operation: i32 = switch (op) {
        .add => epoll_ctl_add,
        .delete => epoll_ctl_del,
        .modify => epoll_ctl_mod,
    };
    var flags: u32 = epoll_rdhup;
    if (interest.edge_triggered) {
        flags |= epoll_et;
    }
    if (interest.readable) {
        flags |= epoll_in;
    }
    if (interest.writable) {
        flags |= epoll_out;
    }
    if (interest.priority) {
        flags |= epoll_pri;
    }
    var native: EpollEvent = .{ .events = flags, .data = token };
    const event_ptr = if (op == .delete) 0 else @intFromPtr(&native);
    _ = try pollResult(syscall(nr.epoll_ctl, .{
        signedArg(epoll_fd), @intCast(operation), signedArg(fd), event_ptr, 0, 0,
    }));
}

/// Borrows bytes until return; only a successful read prefix is initialized.
/// No retries; output is unspecified on failure. Empty buffers reach the kernel.
pub fn readFd(fd: i32, buffer: []u8) PollError!usize {
    return pollResult(read(fd, buffer));
}

pub fn writeFd(fd: i32, bytes: []const u8) PollError!usize {
    return pollResult(write(fd, bytes));
}

/// Returns a monotonic timestamp; clock errors are distinct from I/O errors.
pub fn monotonicNs() error{ Interrupted, ClockUnavailable }!u128 {
    // Use libc's vDSO resolver with a libc entry point. Zig 0.17.1's Linux
    // resolver reads auxv initialized only by its own non-libc startup path.
    // Both providers retain CLOCK_MONOTONIC and their syscall fallback.
    var time: std.os.linux.timespec = undefined;
    if (builtin.link_libc) {
        if (std.c.clock_gettime(.MONOTONIC, &time) != 0) {
            return if (std.c.errno(@as(c_int, -1)) == .INTR)
                error.Interrupted
            else
                error.ClockUnavailable;
        }
    } else {
        const raw = std.os.linux.clock_gettime(.MONOTONIC, &time);
        if (raw != 0) {
            return if (errno(@bitCast(raw)) == errno_codes.intr)
                error.Interrupted
            else
                error.ClockUnavailable;
        }
    }
    if (time.sec < 0 or time.nsec < 0 or time.nsec >= std.time.ns_per_s) {
        return error.ClockUnavailable;
    }
    return @as(u128, @intCast(time.sec)) * std.time.ns_per_s +
        @as(u128, @intCast(time.nsec));
}

test "raw errno range and signed syscall arguments stay exact" {
    try std.testing.expectEqual(@as(i32, 0), errno(0));
    try std.testing.expectEqual(@as(i32, 0), errno(23));
    try std.testing.expectEqual(@as(i32, 1), errno(-1));
    try std.testing.expectEqual(@as(i32, 4095), errno(-4095));
    try std.testing.expectEqual(@as(i32, 0), errno(-4096));
    try std.testing.expectEqual(@as(usize, 23), try socketResult(23));
    try std.testing.expectError(error.WouldBlock, socketResult(-errno_codes.again));
    try std.testing.expectError(error.Interrupted, pollResult(-errno_codes.intr));
    try std.testing.expectError(error.Unexpected, socketResult(-4096));
    try std.testing.expectEqual(std.math.maxInt(usize), signedArg(-1));
}

test "Linux syscall errors are translated before exposing results" {
    if (comptime builtin.os.tag != .linux) {
        return error.SkipZigTest;
    }
    var byte: [1]u8 = undefined;
    try std.testing.expectError(error.InvalidDescriptor, recvSocket(-1, &byte));
    try std.testing.expectError(error.InvalidDescriptor, readFd(-1, &byte));
    try std.testing.expectError(error.InvalidDescriptor, closeOnce(-1));

    var native: [1]EpollEvent = undefined;
    var batch: PollBatch = .{ .native = &native };
    try std.testing.expectError(error.InvalidArgument, batch.wait(-1, 0, 0));
    try std.testing.expectError(error.InvalidArgument, batch.wait(-1, 2, 0));
    try std.testing.expectError(error.InvalidDescriptor, batch.wait(-1, 1, 0));
}

// Typed test support keeps socket/poller tests on this boundary too.
pub fn connectSocket(fd: i32, address: Address) SocketError!void {
    const encoded = encode(address);
    _ = try socketResult(syscall(nr.connect, .{
        signedArg(fd), @intFromPtr(&encoded.storage), encoded.len, 0, 0, 0,
    }));
}

pub fn descriptorFlags(fd: i32) SocketError!struct { nonblocking: bool, close_on_exec: bool } {
    const status = try socketResult(syscall(nr.fcntl, .{ signedArg(fd), f_getfl, 0, 0, 0, 0 }));
    const descriptor = try socketResult(syscall(nr.fcntl, .{ signedArg(fd), f_getfd, 0, 0, 0, 0 }));
    return .{
        .nonblocking = status & nonblock != 0,
        .close_on_exec = descriptor & fd_cloexec != 0,
    };
}

pub fn createPipe() PollError![2]i32 {
    var descriptors: [2]i32 = undefined;
    _ = try pollResult(syscall(nr.pipe2, .{
        @intFromPtr(&descriptors), nonblock | cloexec, 0, 0, 0, 0,
    }));
    return descriptors;
}

test "Linux address encoding preserves IPv4 and scoped IPv6 values" {
    const ip4 = try Address.parse("192.0.2.15", 49152);
    var ip6 = try Address.parse("fe80::1234", 54321);
    ip6.ip6.flow = 0x12345;
    ip6.ip6.interface.index = 7;
    const encoded4 = encode(ip4);
    const encoded6 = encode(ip6);
    try std.testing.expectEqualDeep(ip4, try decode(&encoded4.storage, encoded4.len));
    try std.testing.expectEqualDeep(ip6, try decode(&encoded6.storage, encoded6.len));
    try std.testing.expectError(error.InvalidAddress, decode(&encoded6.storage, 2));
    try std.testing.expectError(error.InvalidAddress, decode(&encoded4.storage, 129));
    var invalid: SockStorage = .{};
    try std.testing.expectError(error.InvalidAddress, decode(&invalid, 128));
}

test "Linux raw errors retain retry and peer failure distinctions" {
    try std.testing.expectEqual(error.WouldBlock, mapSocketError(errno_codes.again));
    try std.testing.expectEqual(error.Interrupted, mapSocketError(errno_codes.intr));
    try std.testing.expectEqual(error.BrokenPipe, mapSocketError(errno_codes.pipe));
    try std.testing.expectEqual(error.ConnectionReset, mapSocketError(errno_codes.connreset));
    try std.testing.expectEqual(error.Unexpected, mapSocketError(9999));
    const codes = [_]i32{
        errno_codes.netdown, errno_codes.netunreach, errno_codes.hostdown,  errno_codes.hostunreach,
        errno_codes.nonet,   errno_codes.noprotoopt, errno_codes.opnotsupp, errno_codes.proto,
    };
    for (codes) |code| {
        try std.testing.expectEqual(error.TransientNetworkError, mapAcceptError(code));
    }
    try std.testing.expectEqual(error.ConnectionAborted, mapAcceptError(errno_codes.connaborted));
}

test "epoll translation uses native stride and preserves every token bit" {
    var native = [_]EpollEvent{
        .{ .events = epoll_in | epoll_err, .data = 0xfedcba9876543210 },
        .{ .events = epoll_out | epoll_pri | epoll_hup | epoll_rdhup, .data = 0xffffffffffffffff },
    };
    const batch: PollBatch = .{ .native = &native };
    const first = batch.event(0);
    const second = batch.event(1);
    try std.testing.expectEqual(@as(u64, 0xfedcba9876543210), first.token);
    try std.testing.expect(first.readable and first.failed and !first.writable);
    try std.testing.expectEqual(std.math.maxInt(u64), second.token);
    try std.testing.expect(
        second.writable and second.priority and second.hangup and second.read_closed,
    );
    try std.testing.expect(!second.readable and !second.failed);
}
