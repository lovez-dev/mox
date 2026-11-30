//! Logical CPU discovery respects platform affinity and processor groups.

pub const count = @import("../system.zig").native.cpuCount;
