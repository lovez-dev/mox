//! Pure, length-bounded conversion between endpoints and native address bytes.
//! The platform supplies family tags and the presence of a BSD length byte.

const std = @import("std");
const address = @import("../core/address.zig");

const Address = address.Address;
const Peer = address.Peer;
const Error = @import("../error.zig").Error;

pub const Profile = struct {
    family4: u16,
    family6: u16,
    family_unix: u16 = 1,
    bsd_length: bool = false,
    unix_capacity: usize,
};

pub fn Codec(comptime profile: Profile) type {
    return struct {
        pub const family4 = profile.family4;
        pub const family6 = profile.family6;
        pub const family_unix = profile.family_unix;

        fn header(storage: *[128]u8, length: u8, family: u16) void {
            if (profile.bsd_length) {
                storage[0] = length;
                storage[1] = @intCast(family);
            } else {
                const native: *align(1) u16 = @ptrCast(storage);
                native.* = family;
            }
        }

        pub fn encode(value: Address, storage: *[128]u8) Error!u32 {
            @memset(storage, 0);
            switch (value) {
                .ip => |endpoint| {
                    storage[2] = @truncate(endpoint.port >> 8);
                    storage[3] = @truncate(endpoint.port);
                    switch (endpoint.address) {
                        .ipv4 => |bytes| {
                            header(storage, 16, family4);
                            @memcpy(storage[4..8], &bytes);
                            return 16;
                        },
                        .ipv6 => |ip| {
                            header(storage, 28, family6);
                            @memcpy(storage[8..24], &ip.bytes);
                            const scope: *align(1) u32 = @ptrCast(&storage[24]);
                            scope.* = ip.scope_id;
                            return 28;
                        },
                    }
                },
                .unix_path => |pathname| {
                    if (pathname.length == 0 or pathname.length > address.UnixPath.capacity) {
                        return error.InvalidAddress;
                    }
                    const path = pathname.slice();
                    if (path.len + 1 > profile.unix_capacity or
                        std.mem.indexOfScalar(u8, path, 0) != null)
                    {
                        return error.InvalidAddress;
                    }
                    // Include the NUL terminator in the reported native length.
                    const length: u8 = @intCast(2 + path.len + 1);
                    header(storage, length, family_unix);
                    @memcpy(storage[2..][0..path.len], path);
                    return length;
                },
                .unix_unnamed => return error.InvalidAddress,
            }
        }

        fn bounded(input: []const u8) ?[]const u8 {
            if (input.len < 2) {
                return null;
            }
            if (profile.bsd_length and input[0] != 0) {
                if (input[0] < 2 or input[0] > input.len) {
                    return null;
                }
                return input[0..input[0]];
            }
            return input;
        }

        fn familyOf(storage: []const u8) u16 {
            if (profile.bsd_length) {
                return storage[1];
            }
            const family: *align(1) const u16 = @ptrCast(storage.ptr);
            return family.*;
        }

        pub fn decodeSlice(input: []const u8) ?Address {
            const storage = bounded(input) orelse return null;
            const family = familyOf(storage);
            if (family == family4) {
                if (storage.len < 16) {
                    return null;
                }
                return Address.ipv4(storage[4..8].*, @as(u16, storage[2]) * 256 + storage[3]);
            }
            if (family == family6) {
                if (storage.len < 28) {
                    return null;
                }
                const scope: *align(1) const u32 = @ptrCast(&storage[24]);
                return Address.ipv6Scoped(
                    storage[8..24].*,
                    @as(u16, storage[2]) * 256 + storage[3],
                    scope.*,
                );
            }
            if (family != family_unix) {
                return null;
            }
            const name = storage[2..];
            if (name.len == 0) {
                return .unix_unnamed;
            }
            if (name[0] == 0) {
                // Linux abstract names are not pathname endpoints. Do not silently
                // reinterpret one as an unnamed endpoint in a full-address query.
                for (name) |byte| {
                    if (byte != 0) {
                        return null;
                    }
                }
                return .unix_unnamed;
            }

            const length = std.mem.indexOfScalar(u8, name, 0) orelse name.len;
            if (length > address.UnixPath.capacity) {
                return null;
            }
            var pathname: address.UnixPath = .{ .length = @intCast(length) };
            @memcpy(pathname.bytes[0..length], name[0..length]);
            return .{ .unix_path = pathname };
        }

        pub fn decodePeerSlice(input: []const u8) ?Peer {
            const storage = bounded(input) orelse return null;
            if (familyOf(storage) == family_unix) {
                return .unix;
            }
            const endpoint = decodeSlice(storage) orelse return null;
            return endpoint.peer();
        }
    };
}
