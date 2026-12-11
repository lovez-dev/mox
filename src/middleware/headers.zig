//! Request-allocated response header composition.

const std = @import("std");
const Header = @import("../response.zig").Header;

/// Header arrays use the request allocator and survive asynchronous transmission.
pub fn appendHeaders(
    gpa: std.mem.Allocator,
    existing: []const Header,
    extra: []const Header,
) ![]const Header {
    const headers = try gpa.alloc(Header, existing.len + extra.len);
    @memcpy(headers[0..existing.len], existing);
    @memcpy(headers[existing.len..], extra);
    return headers;
}
