//! epoll uses the shared readiness engine and native Linux syscalls.

pub const Driver = @import("../drivers/readiness.zig").Driver(@import("EpollPoll.zig"));
