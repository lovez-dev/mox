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
        const native = std.net.Address.parseIp(text, 0) catch return error.InvalidAddress;
        if (native.any.family == std.posix.AF.INET) {
            return .{ .ipv4 = @bitCast(native.in.sa.addr) };
        }
        return .{ .ipv6 = .{ .bytes = native.in6.sa.addr, .scope_id = native.in6.sa.scope_id } };
    }

    pub fn family(self: IpAddress) FamilyTag {
        return switch (self) {
            .ipv4 => .ipv4,
            .ipv6 => .ipv6,
        };
    }

    pub fn format(
        self: IpAddress,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        if (fmt.len != 0) {
            std.fmt.invalidFmtError(fmt, self);
        }
        _ = options;
        switch (self) {
            .ipv4 => |bytes| try writer.print(
                "{d}.{d}.{d}.{d}",
                .{ bytes[0], bytes[1], bytes[2], bytes[3] },
            ),
            .ipv6 => |value| {
                // The standard formatter compresses IPv6, but omits the scope.
                // Its bounded endpoint representation fits in 64 stack bytes.
                var buffer: [64]u8 = undefined;
                const native = std.net.Address.initIp6(value.bytes, 0, 0, 0);
                const endpoint = std.fmt.bufPrint(&buffer, "{}", .{native}) catch unreachable;
                const end = std.mem.indexOfScalar(u8, endpoint, ']') orelse unreachable;
                try writer.writeAll(endpoint[1..end]);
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

    pub fn format(
        self: IpEndpoint,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        if (fmt.len != 0) {
            std.fmt.invalidFmtError(fmt, self);
        }
        _ = options;
        switch (self.address) {
            .ipv4 => try writer.print("{}:{d}", .{ self.address, self.port }),
            .ipv6 => try writer.print("[{}]:{d}", .{ self.address, self.port }),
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
        if (path.len == 0 or path.len > capacity or std.mem.indexOfScalar(u8, path, 0) != null) {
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

    pub fn format(
        self: Address,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        if (fmt.len != 0) {
            std.fmt.invalidFmtError(fmt, self);
        }
        _ = options;
        switch (self) {
            .ip => |endpoint| try writer.print("{}", .{endpoint}),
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

    pub fn format(
        self: Peer,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        if (fmt.len != 0) {
            std.fmt.invalidFmtError(fmt, self);
        }
        _ = options;
        switch (self) {
            .ip => |endpoint| try writer.print("{}", .{endpoint}),
            .unix => try writer.writeAll("unix"),
            .unknown => try writer.writeAll("unknown"),
        }
    }
};
