//! Native thread, mutex and condition types selected at compile time.

const native = if (@import("builtin").os.tag == .windows)
    @import("windows/sync.zig")
else
    @import("unix/sync.zig");
pub const Thread = native.Thread;
pub const Mutex = native.Mutex;
pub const Condition = native.Condition;
