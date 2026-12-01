//! Darwin and FreeBSD libc directory record profiles.

const builtin = @import("builtin");
const abi = @import("../abi.zig");

pub const name_offset = if (builtin.os.tag == .macos) 21 else 24;
pub const kind_offset = if (builtin.os.tag == .macos) 20 else 18;
pub const name_capacity = if (builtin.os.tag == .macos) 1024 else 256;

pub fn next(native: *anyopaque) ?[*]const u8 {
    return if (builtin.os.tag == .macos and builtin.cpu.arch == .x86_64)
        abi.@"readdir$INODE64"(native)
    else
        abi.readdir(native);
}
