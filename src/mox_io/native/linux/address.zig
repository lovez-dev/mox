//! Native socket address profile for this platform.

const codec = @import("../address_codec.zig");

pub const profile: codec.Profile = .{
    .family4 = 2,
    .family6 = 10,
    .bsd_length = false,
    .unix_capacity = 108,
};
pub const native_codec = codec.Codec(profile);
pub const encode = native_codec.encode;
pub const decodeSlice = native_codec.decodeSlice;
pub const decodePeerSlice = native_codec.decodePeerSlice;
pub const family4 = profile.family4;
pub const family6 = profile.family6;
pub const family_unix = profile.family_unix;
