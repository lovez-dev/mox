//! Internal fixtures exported only in test compilations.

pub const Loop = @import("loop.zig").Engine;

pub fn Runtime(comptime Backend: type) type {
    return @import("runtime/pool.zig").Runtime(Loop(Backend));
}

pub const Stream = @import("io/stream.zig").Stream;
pub const Group = @import("io/group.zig").Group;
pub const Dispatcher = @import("io/dispatch.zig").Dispatcher;
pub const Socket = @import("net/socket.zig").Socket;
pub const Udp = @import("net/udp.zig").Udp;
pub const Dial = @import("net/dial.zig").Dial;
pub const File = @import("fs/file.zig").File;
pub const protocol = @import("core/protocol.zig");
pub const Layout = @import("mem/layout.zig").Layout;
pub const Queue = @import("core/queue.zig").Queue;
pub const ReadinessDriver = @import("drivers/readiness.zig").Driver;
pub const system = @import("system.zig");
pub const errors = @import("error.zig");
pub const error_mappings = @import("native_error.zig");

pub const drivers = struct {
    pub const Iocp = @import("windows/Iocp.zig");
    pub const Epoll = @import("linux/epoll.zig").Driver;
    pub const Uring = @import("linux/Uring.zig");
    pub const Kqueue = @import("unix/bsd/kqueue.zig").Driver;
};

pub const DefaultBackend = switch (@import("builtin").os.tag) {
    .windows => drivers.Iocp,
    .linux => drivers.Epoll,
    .macos, .freebsd => drivers.Kqueue,
    else => @compileError("unsupported operating system"),
};

pub const AddressCodec = @import("net/codec.zig").Codec;
pub const AddressProfile = @import("net/codec.zig").Profile;
