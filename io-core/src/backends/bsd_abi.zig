//! Project-owned libc ABI for BSD sockets and kqueue.
//!
//! The declarations below intentionally model only the layouts and constants used by
//! this project. Socket ABI is used on macOS and FreeBSD; kqueue ABI also covers
//! OpenBSD and DragonFly, whose event layouts differ from Darwin and FreeBSD.

const builtin = @import("builtin");
const std = @import("std");

pub const is_tcp_supported = builtin.os.tag == .macos or builtin.os.tag == .freebsd;
pub const is_kqueue_supported = switch (builtin.os.tag) {
    .macos,
    .ios,
    .tvos,
    .watchos,
    .visionos,
    .maccatalyst,
    .driverkit,
    => @sizeOf(usize) == 8,
    .freebsd, .openbsd, .dragonfly => true,
    else => false,
};

pub const E = enum(u16) {
    SUCCESS = 0,
    PERM = 1,
    NOENT = 2,
    INTR = 4,
    IO = 5,
    BADF = 9,
    NOMEM = 12,
    ACCES = 13,
    INVAL = 22,
    NFILE = 23,
    MFILE = 24,
    PIPE = 32,
    AGAIN = 35,
    INPROGRESS = 36,
    NOTSOCK = 38,
    NOPROTOOPT = 42,
    PROTONOSUPPORT = 43,
    OPNOTSUPP = 45,
    AFNOSUPPORT = 47,
    ADDRINUSE = 48,
    ADDRNOTAVAIL = 49,
    NETDOWN = 50,
    NETUNREACH = 51,
    CONNABORTED = 53,
    CONNRESET = 54,
    NOBUFS = 55,
    NOTCONN = 57,
    SHUTDOWN = 58,
    TIMEDOUT = 60,
    CONNREFUSED = 61,
    HOSTDOWN = 64,
    HOSTUNREACH = 65,
    NOSYS = 78,
    PROTO = switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos, .maccatalyst, .driverkit => 100,
        .openbsd => 95,
        else => 92,
    },
    _,
};

pub const socklen_t = u32;
pub const sa_family_t = u8;
pub const time_t = switch (builtin.os.tag) {
    .freebsd => if (builtin.cpu.arch == .x86) i32 else i64,
    .openbsd => i64,
    else => isize,
};

pub const timespec = extern struct {
    sec: time_t,
    nsec: isize,
};

pub const sockaddr = if (is_tcp_supported) struct {
    pub const storage = extern struct {
        len: u8 align(8),
        family: sa_family_t,
        padding: [126]u8 = undefined,
    };

    pub const in = extern struct {
        len: u8 = @sizeOf(in),
        family: sa_family_t = AF.INET,
        port: u16,
        addr: u32,
        zero: [8]u8 = @splat(0),
    };

    pub const in6 = extern struct {
        len: u8 = @sizeOf(in6),
        family: sa_family_t = AF.INET6,
        port: u16,
        flowinfo: u32,
        addr: [16]u8,
        scope_id: u32,
    };
} else struct {};

pub const AF = if (is_tcp_supported) struct {
    pub const INET: u8 = 2;
    pub const INET6: u8 = if (builtin.os.tag == .macos) 30 else 28;
    pub const UNIX: u8 = 1;
} else struct {};

pub const SOCK = if (is_tcp_supported) struct {
    pub const STREAM: i32 = 1;
} else struct {};

pub const IPPROTO = if (is_tcp_supported) struct {
    pub const TCP: i32 = 6;
    pub const IPV6: i32 = 41;
} else struct {};

pub const SOL = if (is_tcp_supported) struct {
    pub const SOCKET: i32 = 0xffff;
} else struct {};

pub const SO = if (is_tcp_supported) struct {
    pub const REUSEADDR: i32 = 0x0004;
    pub const ERROR: i32 = 0x1007;
    pub const NOSIGPIPE: i32 = if (builtin.os.tag == .freebsd) 0x0800 else 0x1022;
} else struct {};

pub const IPV6 = if (is_tcp_supported) struct {
    pub const V6ONLY: i32 = 27;
} else struct {};

pub const MSG = if (is_tcp_supported) struct {
    pub const DONTWAIT: i32 = 0x0080;
    pub const NOSIGNAL: i32 = if (builtin.os.tag == .freebsd) 0x0002_0000 else 0;
} else struct {};

pub const SHUT = if (is_tcp_supported) struct {
    pub const RD: i32 = 0;
    pub const WR: i32 = 1;
    pub const RDWR: i32 = 2;
} else struct {};

pub const F = struct {
    pub const GETFD: i32 = 1;
    pub const SETFD: i32 = 2;
    pub const GETFL: i32 = 3;
    pub const SETFL: i32 = 4;
};

pub const FD_CLOEXEC: i32 = 1;

pub const O = if (builtin.os.tag == .macos) packed struct(u32) {
    ACCMODE: u2 = 0,
    NONBLOCK: bool = false,
    APPEND: bool = false,
    SHLOCK: bool = false,
    EXLOCK: bool = false,
    ASYNC: bool = false,
    SYNC: bool = false,
    NOFOLLOW: bool = false,
    CREAT: bool = false,
    TRUNC: bool = false,
    EXCL: bool = false,
    RESOLVE_BENEATH: bool = false,
    _13: u2 = 0,
    EVTONLY: bool = false,
    _16: u1 = 0,
    NOCTTY: bool = false,
    _18: u2 = 0,
    DIRECTORY: bool = false,
    SYMLINK: bool = false,
    DSYNC: bool = false,
    _23: u1 = 0,
    CLOEXEC: bool = false,
    _25: u4 = 0,
    ALERT: bool = false,
    _30: u1 = 0,
    POPUP: bool = false,
} else if (builtin.os.tag == .freebsd) packed struct(u32) {
    ACCMODE: u2 = 0,
    NONBLOCK: bool = false,
    APPEND: bool = false,
    SHLOCK: bool = false,
    EXLOCK: bool = false,
    ASYNC: bool = false,
    SYNC: bool = false,
    NOFOLLOW: bool = false,
    CREAT: bool = false,
    TRUNC: bool = false,
    EXCL: bool = false,
    _12: u3 = 0,
    NOCTTY: bool = false,
    DIRECT: bool = false,
    DIRECTORY: bool = false,
    EXEC: bool = false,
    TTY_INIT: bool = false,
    CLOEXEC: bool = false,
    VERIFY: bool = false,
    PATH: bool = false,
    RESOLVE_BENEATH: bool = false,
    DSYNC: bool = false,
    EMPTY_PATH: bool = false,
    XATTR: bool = false,
    CLOFORK: bool = false,
    _28: u4 = 0,
} else u32;

pub const Kevent = if (is_kqueue_supported) switch (builtin.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos, .maccatalyst, .driverkit => extern struct {
        ident: usize,
        filter: i16,
        flags: u16,
        fflags: u32,
        data: isize,
        udata: usize,

        comptime {
            std.debug.assert(@offsetOf(@This(), "ident") == 0);
            std.debug.assert(@offsetOf(@This(), "filter") == 8);
            std.debug.assert(@offsetOf(@This(), "flags") == 10);
            std.debug.assert(@offsetOf(@This(), "fflags") == 12);
            std.debug.assert(@offsetOf(@This(), "data") == 16);
            std.debug.assert(@offsetOf(@This(), "udata") == 24);
            std.debug.assert(@sizeOf(@This()) == 32);
        }
    },
    .freebsd => extern struct {
        ident: usize,
        filter: i16,
        flags: u16,
        fflags: u32,
        data: i64,
        udata: usize,
        ext: [4]u64 = @splat(0),
    },
    .openbsd => extern struct {
        ident: usize,
        filter: i16,
        flags: u16,
        fflags: u32,
        data: i64,
        udata: usize,
    },
    .dragonfly => extern struct {
        ident: usize,
        filter: i16,
        flags: u16,
        fflags: u32,
        data: isize,
        udata: usize,
    },
    else => void,
} else void;

pub const EV = if (is_kqueue_supported) struct {
    pub const ADD: u16 = 0x0001;
    pub const DELETE: u16 = 0x0002;
    pub const CLEAR: u16 = 0x0020;
    pub const RECEIPT: u16 = 0x0040;
    pub const EOF: u16 = 0x8000;
    pub const ERROR: u16 = 0x4000;
} else struct {};

pub const EVFILT = if (is_kqueue_supported) struct {
    pub const READ: i16 = -1;
    pub const WRITE: i16 = -2;
    pub const USER: i16 = switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos, .maccatalyst, .driverkit, .openbsd => -10,
        .freebsd => -11,
        .dragonfly => -9,
        else => unreachable,
    };
} else struct {};

pub const NOTE = if (is_kqueue_supported) struct {
    pub const TRIGGER: u32 = 0x0100_0000;
} else struct {};

pub const POLL = if (is_tcp_supported or is_kqueue_supported) struct {
    pub const IN: i16 = 0x0001;
    pub const OUT: i16 = 0x0004;
    pub const ERR: i16 = 0x0008;
    pub const HUP: i16 = 0x0010;
    pub const NVAL: i16 = 0x0020;
} else struct {};

pub const pollfd = extern struct {
    fd: i32,
    events: i16,
    revents: i16,
};

const c = struct {
    extern "c" fn socket(domain: i32, socket_type: i32, protocol: i32) i32;
    extern "c" fn bind(fd: i32, address: *const anyopaque, address_len: socklen_t) i32;
    extern "c" fn listen(fd: i32, backlog: i32) i32;
    extern "c" fn accept(fd: i32, address: *anyopaque, address_len: *socklen_t) i32;
    extern "c" fn getsockname(fd: i32, address: *anyopaque, address_len: *socklen_t) i32;
    extern "c" fn recvfrom(
        fd: i32,
        buffer: *anyopaque,
        length: usize,
        flags: i32,
        address: ?*anyopaque,
        address_len: ?*socklen_t,
    ) isize;
    extern "c" fn sendto(
        fd: i32,
        buffer: *const anyopaque,
        length: usize,
        flags: i32,
        address: ?*const anyopaque,
        address_len: socklen_t,
    ) isize;
    extern "c" fn shutdown(fd: i32, how: i32) i32;
    extern "c" fn getsockopt(
        fd: i32,
        level: i32,
        option: i32,
        value: *anyopaque,
        value_len: *socklen_t,
    ) i32;
    extern "c" fn setsockopt(
        fd: i32,
        level: i32,
        option: i32,
        value: *const anyopaque,
        value_len: socklen_t,
    ) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn fcntl(fd: i32, command: i32, ...) i32;
    extern "c" fn connect(fd: i32, address: *const anyopaque, address_len: socklen_t) i32;
    extern "c" fn poll(descriptors: [*]pollfd, count: u32, timeout_ms: i32) i32;
    extern "c" fn kqueue() i32;
    extern "c" fn kevent(
        queue_fd: i32,
        changes: [*]const Kevent,
        change_count: i32,
        events: [*]Kevent,
        event_count: i32,
        timeout: ?*const timespec,
    ) i32;
    extern "c" fn clock_gettime(clock_id: i32, time: *timespec) i32;
    extern "c" fn pipe(fds: *[2]i32) i32;
    extern "c" fn read(fd: i32, buffer: *anyopaque, length: usize) isize;
    extern "c" fn write(fd: i32, buffer: *const anyopaque, length: usize) isize;

    extern "c" fn __error() *i32;
    extern "c" fn __errno() *i32;
    extern threadlocal var errno: i32;
};

pub fn errno(raw: anytype) E {
    if (raw != -1) {
        return .SUCCESS;
    }
    const code = errnoValue();
    if (code < 0 or code > std.math.maxInt(u16)) {
        return @fromBackingInt(@intCast(std.math.maxInt(u16)));
    }
    return @fromBackingInt(@intCast(@as(u16, @intCast(code))));
}

fn errnoValue() i32 {
    return switch (builtin.os.tag) {
        .macos,
        .ios,
        .tvos,
        .watchos,
        .visionos,
        .maccatalyst,
        .driverkit,
        .freebsd,
        => c.__error().*,
        .openbsd => c.__errno().*,
        .dragonfly => c.errno,
        else => 0,
    };
}

pub fn socket(domain: i32, socket_type: i32, protocol: i32) i32 {
    return c.socket(domain, socket_type, protocol);
}

pub fn bind(fd: i32, address: *const anyopaque, address_len: socklen_t) i32 {
    return c.bind(fd, address, address_len);
}

pub fn listen(fd: i32, backlog: i32) i32 {
    return c.listen(fd, backlog);
}

pub fn accept(fd: i32, address: *anyopaque, address_len: *socklen_t) i32 {
    return c.accept(fd, address, address_len);
}

pub fn getsockname(fd: i32, address: *anyopaque, address_len: *socklen_t) i32 {
    return c.getsockname(fd, address, address_len);
}

pub fn recvfrom(
    fd: i32,
    buffer: *anyopaque,
    length: usize,
    flags: i32,
    address: ?*anyopaque,
    address_len: ?*socklen_t,
) isize {
    return c.recvfrom(fd, buffer, length, flags, address, address_len);
}

pub fn sendto(
    fd: i32,
    buffer: *const anyopaque,
    length: usize,
    flags: i32,
    address: ?*const anyopaque,
    address_len: socklen_t,
) isize {
    return c.sendto(fd, buffer, length, flags, address, address_len);
}

pub fn shutdown(fd: i32, how: i32) i32 {
    return c.shutdown(fd, how);
}

pub fn getsockopt(
    fd: i32,
    level: i32,
    option: i32,
    value: *anyopaque,
    value_len: *socklen_t,
) i32 {
    return c.getsockopt(fd, level, option, value, value_len);
}

pub fn setsockopt(
    fd: i32,
    level: i32,
    option: i32,
    value: *const anyopaque,
    value_len: socklen_t,
) i32 {
    return c.setsockopt(fd, level, option, value, value_len);
}

pub fn close(fd: i32) i32 {
    return c.close(fd);
}

pub fn fcntl(fd: i32, command: i32) i32 {
    return c.fcntl(fd, command);
}

pub fn fcntlArg(fd: i32, command: i32, argument: i32) i32 {
    return c.fcntl(fd, command, argument);
}

pub fn connect(fd: i32, address: *const anyopaque, address_len: socklen_t) i32 {
    return c.connect(fd, address, address_len);
}

pub fn poll(descriptors: [*]pollfd, count: u32, timeout_ms: i32) i32 {
    return c.poll(descriptors, count, timeout_ms);
}

pub fn kqueue() i32 {
    return c.kqueue();
}

pub fn kevent(
    queue_fd: i32,
    changes: [*]const Kevent,
    change_count: i32,
    events: [*]Kevent,
    event_count: i32,
    timeout: ?*const timespec,
) i32 {
    return c.kevent(queue_fd, changes, change_count, events, event_count, timeout);
}

pub fn clockGettime(clock_id: i32, time: *timespec) i32 {
    return c.clock_gettime(clock_id, time);
}

pub fn pipe(fds: *[2]i32) i32 {
    return c.pipe(fds);
}

pub fn read(fd: i32, buffer: *anyopaque, length: usize) isize {
    return c.read(fd, buffer, length);
}

pub fn write(fd: i32, buffer: *const anyopaque, length: usize) isize {
    return c.write(fd, buffer, length);
}

pub const CLOCK_MONOTONIC: i32 = switch (builtin.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos, .maccatalyst, .driverkit => 6,
    .freebsd => 4,
    .openbsd => 3,
    .dragonfly => 4,
    else => 0,
};

comptime {
    if (is_tcp_supported) {
        std.debug.assert(@sizeOf(sockaddr.storage) == 128);
        std.debug.assert(@alignOf(sockaddr.storage) == 8);
        std.debug.assert(@sizeOf(sockaddr.in) == 16);
        std.debug.assert(@sizeOf(sockaddr.in6) == 28);
    }
}

test "BSD ABI layouts match the supported sockaddr and kevent contracts" {
    if (comptime is_tcp_supported) {
        try std.testing.expectEqual(@as(usize, 128), @sizeOf(sockaddr.storage));
        try std.testing.expectEqual(@as(usize, 16), @sizeOf(sockaddr.in));
        try std.testing.expectEqual(@as(usize, 28), @sizeOf(sockaddr.in6));
        try std.testing.expectEqual(@as(usize, 8), @alignOf(sockaddr.storage));
    }
    if (comptime is_kqueue_supported) {
        try std.testing.expectEqual(@as(usize, 24), @offsetOf(Kevent, "udata"));
        if (builtin.os.tag == .freebsd) {
            try std.testing.expectEqual(@as(usize, 64), @sizeOf(Kevent));
            try std.testing.expectEqual(@as(usize, 32), @offsetOf(Kevent, "ext"));
        } else if (builtin.os.tag == .macos) {
            try std.testing.expectEqual(@as(usize, 32), @sizeOf(Kevent));
        } else if (builtin.os.tag == .openbsd or builtin.os.tag == .dragonfly) {
            try std.testing.expectEqual(@as(usize, 32), @sizeOf(Kevent));
        }
    }
}

test "BSD socket ABI uses owned target layouts and constants" {
    if (comptime !is_tcp_supported) {
        return error.SkipZigTest;
    }
    try std.testing.expect(socklen_t == u32);
    try std.testing.expect(sa_family_t == u8);
    try std.testing.expectEqual(@as(u8, 2), AF.INET);
    try std.testing.expectEqual(@as(u8, 1), AF.UNIX);
    try std.testing.expectEqual(@as(u8, if (builtin.os.tag == .macos) 30 else 28), AF.INET6);
    try std.testing.expectEqual(@as(i32, 0x0004), SO.REUSEADDR);
    try std.testing.expectEqual(@as(i32, 0x1007), SO.ERROR);
    try std.testing.expectEqual(@as(i32, if (builtin.os.tag == .freebsd) 0x0800 else 0x1022), SO.NOSIGPIPE);
    try std.testing.expectEqual(@as(i32, 0x0080), MSG.DONTWAIT);
    try std.testing.expectEqual(@as(u32, 0x0004), @as(u32, @bitCast(O{ .NONBLOCK = true })));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(pollfd));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(pollfd, "fd"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(pollfd, "events"));
    try std.testing.expectEqual(@as(usize, 6), @offsetOf(pollfd, "revents"));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(sockaddr.storage));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(sockaddr.in));
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(sockaddr.in6));
    try std.testing.expectEqual(@as(usize, 2 * @sizeOf(usize)), @sizeOf(timespec));
}
