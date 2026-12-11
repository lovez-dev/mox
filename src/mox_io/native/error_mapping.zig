//! Internal native-domain selection; public failures contain no driver fields.

const builtin = @import("builtin");
const errors = @import("../error.zig");

pub fn domain(code: i32) errors.NativeDomain {
    return switch (builtin.os.tag) {
        .windows => if (code >= 10000 and code < 12000) .winsock else .win32,
        .linux => .linux_errno,
        .macos => .darwin_errno,
        .freebsd => .freebsd_errno,
        else => unreachable,
    };
}

pub fn classify(native: errors.NativeError) errors.Failure {
    const kind = switch (native.domain) {
        .linux_errno => @import("linux/error.zig").classify(native.code),
        .darwin_errno, .freebsd_errno => @import("unix/bsd/error.zig").classify(native.code),
        .winsock => @import("windows/error.zig").winsock(native.code),
        .win32 => @import("windows/error.zig").win32(native.code),
        .resolver => error.NativeFailure,
    };
    return .{ .kind = kind, .native = native };
}

pub fn capture(
    code: i32,
    library_error: ?errors.Error,
    explicit_domain: ?errors.NativeDomain,
) errors.Failure {
    if (code == 0) {
        return .{ .kind = library_error orelse error.NativeFailure };
    }
    var result = classify(.{ .domain = explicit_domain orelse domain(code), .code = code });
    if (library_error) |kind| {
        if (kind != error.NativeFailure) {
            result.kind = kind;
        }
    }
    return result;
}
