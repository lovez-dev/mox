//! Public condition type; native implementation is selected at compile time.

const native = if (@import("builtin").os.tag == .windows)
    @import("../windows/sync.zig")
else
    @import("../unix/sync.zig");
pub const Condition = native.Condition;
