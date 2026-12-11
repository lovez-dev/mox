//! Allocation-free IP addresses, socket endpoints and compact peer summaries.

const std = @import("std");
const Error = @import("../error.zig").Error;

const FamilyTag = enum { ipv4, ipv6, unix };
pub const Family = FamilyTag;

pub const IpAddress = union(enum) {
    ipv4: [4]u8,
    ipv6: struct { bytes: [16]u8, scope_id: u32 = 0 },

    /// Parse a numeric address, including a numeric IPv6 scope. No DNS lookup occurs.
    pub fn parse(text: []const u8) Error!IpAddress {
        // Numeric scope IDs need no interface-name lookup or I/O context.
        const scope_at = std.mem.findScalar(u8, text, '%');
        const host = if (scope_at) |index| text[0..index] else text;
        const native = std.Io.net.IpAddress.parse(host, 0) catch return error.InvalidAddress;
        return switch (native) {
            .ip4 => |value| if (scope_at != null)
                error.InvalidAddress
            else
                .{ .ipv4 = value.bytes },
            .ip6 => |value| .{ .ipv6 = .{
                .bytes = value.bytes,
                .scope_id = if (scope_at) |index| scope: {
                    const digits = text[index + 1 ..];
                    if (digits.len == 0) return error.InvalidAddress;
                    for (digits) |digit| {
                        if (digit < '0' or digit > '9') return error.InvalidAddress;
                    }
                    break :scope std.fmt.parseInt(u32, digits, 10) catch
                        return error.InvalidAddress;
                } else 0,
            } },
        };
    }

    pub fn family(self: IpAddress) FamilyTag {
        return switch (self) {
            .ipv4 => .ipv4,
            .ipv6 => .ipv6,
        };
    }

    pub fn format(self: IpAddress, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .ipv4 => |bytes| try writer.print(
                "{d}.{d}.{d}.{d}",
                .{ bytes[0], bytes[1], bytes[2], bytes[3] },
            ),
            .ipv6 => |value| {
                const native: std.Io.net.Ip6Address.Unresolved = .{
                    .bytes = value.bytes,
                    .interface_name = null,
                };
                try native.format(writer);
                if (value.scope_id != 0) {
                    try writer.print("%{d}", .{value.scope_id});
                }
            },
        }
    }
};

pub const IpEndpoint = struct {
    address: IpAddress,
    port: u16,

    pub fn format(self: IpEndpoint, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.address) {
            .ipv4 => try writer.print("{f}:{d}", .{ self.address, self.port }),
            .ipv6 => try writer.print("[{f}]:{d}", .{ self.address, self.port }),
        }
    }
};

/// A portable pathname, copied at construction. Native socket files belong to the
/// application: closing a socket never removes its pathname or parent directory.
pub const UnixPath = struct {
    pub const capacity = 103;
    bytes: [capacity]u8 = @splat(0),
    length: u8 = 0,

    pub fn init(path: []const u8) Error!UnixPath {
        if (path.len == 0 or path.len > capacity or std.mem.findScalar(u8, path, 0) != null) {
            return error.InvalidAddress;
        }
        var self: UnixPath = .{ .length = @intCast(path.len) };
        @memcpy(self.bytes[0..path.len], path);
        return self;
    }

    /// Borrowed from this value; keep the receiver at a valid address while used.
    pub fn slice(self: *const UnixPath) []const u8 {
        return self.bytes[0..self.length];
    }
};

pub const Address = union(enum) {
    ip: IpEndpoint,
    unix_path: UnixPath,
    unix_unnamed,

    pub const Family = FamilyTag;
    pub const path_capacity = UnixPath.capacity;

    pub fn ipv4(bytes: [4]u8, port_number: u16) Address {
        return .{ .ip = .{
            .address = .{ .ipv4 = bytes },
            .port = port_number,
        } };
    }

    pub fn ipv6(bytes: [16]u8, port_number: u16) Address {
        return ipv6Scoped(bytes, port_number, 0);
    }

    pub fn ipv6Scoped(bytes: [16]u8, port_number: u16, scope_id: u32) Address {
        return .{ .ip = .{
            .address = .{ .ipv6 = .{ .bytes = bytes, .scope_id = scope_id } },
            .port = port_number,
        } };
    }

    pub fn loopback(port_number: u16) Address {
        return ipv4(.{ 127, 0, 0, 1 }, port_number);
    }

    pub fn any(port_number: u16) Address {
        return ipv4(@splat(0), port_number);
    }

    pub fn loopback6(port_number: u16) Address {
        var bytes: [16]u8 = @splat(0);
        bytes[15] = 1;
        return ipv6(bytes, port_number);
    }

    pub fn any6(port_number: u16) Address {
        return ipv6(@splat(0), port_number);
    }

    /// Parse a numeric IP endpoint; hostnames belong to Resolve, not Address.
    pub fn parse(host: []const u8, port_number: u16) Error!Address {
        return .{ .ip = .{ .address = try IpAddress.parse(host), .port = port_number } };
    }

    pub fn unix(pathname: []const u8) Error!Address {
        return .{ .unix_path = try UnixPath.init(pathname) };
    }

    pub fn family(self: Address) FamilyTag {
        return switch (self) {
            .ip => |endpoint| endpoint.address.family(),
            .unix_path, .unix_unnamed => .unix,
        };
    }

    pub fn port(self: Address) ?u16 {
        return switch (self) {
            .ip => |endpoint| endpoint.port,
            .unix_path, .unix_unnamed => null,
        };
    }

    /// Null distinguishes IP and unnamed Unix endpoints from a pathname.
    /// A returned path borrows this Address, not a temporary value copy.
    pub fn path(self: *const Address) ?[]const u8 {
        return switch (self.*) {
            .unix_path => |*pathname| pathname.slice(),
            .ip, .unix_unnamed => null,
        };
    }

    pub fn peer(self: Address) Peer {
        return switch (self) {
            .ip => |endpoint| .{ .ip = endpoint },
            .unix_path, .unix_unnamed => .unix,
        };
    }

    pub fn format(self: Address, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .ip => |endpoint| try writer.print("{f}", .{endpoint}),
            .unix_path => |pathname| try writer.print("unix:{s}", .{pathname.slice()}),
            .unix_unnamed => try writer.writeAll("unix:(unnamed)"),
        }
    }
};

/// IP peers retain the full scope and port. Unix peers are summaries; query the
/// connected socket's peerAddress when the complete endpoint is needed.
/// Omitting a Unix pathname avoids embedding its fixed-capacity storage in every
/// completion. Full Unix identity requires an explicit socket query instead.
pub const Peer = union(enum) {
    unknown,
    ip: IpEndpoint,
    unix,

    pub fn family(self: Peer) ?FamilyTag {
        return switch (self) {
            .unknown => null,
            .ip => |endpoint| endpoint.address.family(),
            .unix => .unix,
        };
    }

    pub fn port(self: Peer) ?u16 {
        return switch (self) {
            .ip => |endpoint| endpoint.port,
            .unknown, .unix => null,
        };
    }

    pub fn format(self: Peer, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .ip => |endpoint| try writer.print("{f}", .{endpoint}),
            .unix => try writer.writeAll("unix"),
            .unknown => try writer.writeAll("unknown"),
        }
    }
};

test "numeric addresses preserve IPv6 scopes and format without resolution" {
    const testing = std.testing;
    const scoped = try Address.parse("fe80::1234%4294967295", 8080);
    try testing.expectEqual(@as(u32, 4294967295), scoped.ip.address.ipv6.scope_id);
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "[fe80::1234%4294967295]:8080",
        try std.fmt.bufPrint(&buffer, "{f}", .{scoped}),
    );
    try testing.expectEqualStrings(
        "127.0.0.1:80",
        try std.fmt.bufPrint(&buffer, "{f}", .{try Address.parse("127.0.0.1", 80)}),
    );
    try testing.expectEqualStrings(
        "::ffff:192.0.2.1",
        try std.fmt.bufPrint(&buffer, "{f}", .{try IpAddress.parse("::ffff:192.0.2.1")}),
    );
    try testing.expectEqualStrings(
        "[::1]:0",
        try std.fmt.bufPrint(&buffer, "{f}", .{Address.loopback6(0).peer()}),
    );
    try testing.expectEqualStrings(
        "unix:socket",
        try std.fmt.bufPrint(&buffer, "{f}", .{try Address.unix("socket")}),
    );
}

test "numeric address parsing rejects hostnames and invalid scopes" {
    const invalid = [_][]const u8{
        "",
        "localhost",
        "256.1.2.3",
        "127.0.0.1%1",
        "fe80::1%",
        "fe80::1%eth0",
        "fe80::1%-1",
        "fe80::1%+1",
        "fe80::1%4294967296",
        "fe80::1%1%2",
        "[::1]",
        "1:2:3:4:5:6:7:8:9",
    };
    for (invalid) |input| {
        try std.testing.expectError(error.InvalidAddress, IpAddress.parse(input));
    }
}
