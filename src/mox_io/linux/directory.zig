//! Linux libc dirent64 record layout.

const abi = @import("../unix/abi.zig");

pub const name_offset = 19;
pub const kind_offset = 18;
pub const name_capacity = 256;
pub const next = abi.readdir;
