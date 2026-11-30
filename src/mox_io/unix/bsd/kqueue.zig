//! kqueue uses the shared readiness engine and its own BSD/Darwin bindings.

pub const Driver = @import("../../drivers/readiness.zig").Driver(@import("KqueuePoll.zig"));
