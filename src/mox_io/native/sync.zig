//! Native thread, mutex and condition types selected at compile time.

const native = @import("system.zig").native.sync;
pub const Thread = native.Thread;
pub const Mutex = native.Mutex;
pub const Condition = native.Condition;
