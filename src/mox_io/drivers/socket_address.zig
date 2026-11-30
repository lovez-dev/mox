//! Compile-time native address profile; conversion itself is pure and bounded.

const builtin = @import("builtin");

pub const native = switch (builtin.os.tag) {
    .windows => @import("../windows/address.zig"),
    .linux => @import("../linux/address.zig"),
    .macos, .freebsd => @import("../unix/bsd/address.zig"),
    else => @compileError("unsupported socket address ABI"),
};

pub const encode = native.encode;
pub const decodeSlice = native.decodeSlice;
pub const decodePeerSlice = native.decodePeerSlice;
pub const family4 = native.family4;
pub const family6 = native.family6;
pub const family_unix = native.family_unix;
