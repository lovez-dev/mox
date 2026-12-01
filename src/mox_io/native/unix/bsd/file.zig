//! Native file opening for Darwin and FreeBSD.

const builtin = @import("builtin");
const abi = @import("../abi.zig");
const types = @import("../../../core/file_types.zig");
const Error = @import("../../../error.zig").Error;

const darwin = builtin.os.tag == .macos;

pub fn openFile(path: []const u8, options: types.OpenOptions, scratch: []u8) Error!usize {
    return openFileResult(path, options, scratch).unwrap();
}

pub fn openFileResult(
    path: []const u8,
    options: types.OpenOptions,
    scratch: []u8,
) @import("../../../error.zig").Outcome(usize) {
    options.validate() catch |err| return .{ .failure = .{ .kind = err } };
    if (path.len >= scratch.len) {
        return .{ .failure = .{ .kind = error.Capacity } };
    }
    for (path) |byte| {
        if (byte == 0) {
            return .{ .failure = .{ .kind = error.InvalidOptions } };
        }
    }
    @memcpy(scratch[0..path.len], path);
    scratch[path.len] = 0;
    const access: c_int = switch (options.access) {
        .read => 0,
        .write => 1,
        .read_write => 2,
    };

    const creation: c_int = switch (options.creation) {
        .open_existing => 0,
        .open_or_create => 0x200,
        .create_new => 0x200 | 0x800,
        .truncate_existing => 0x400,
        .create_always => 0x200 | 0x400,
    };

    const descriptor = while (true) {
        const value = abi.open(
            scratch[0..path.len :0].ptr,
            (if (darwin) @as(c_int, 0x1000000) else 0x100000) | access | creation,
            @as(c_uint, options.permissions),
        );
        if (value >= 0 or abi.__error().* != 4) {
            break value;
        }
    };
    if (descriptor < 0) {
        const code = abi.__error().*;
        return .{ .failure = @import("../../error_mapping.zig").classify(.{
            .domain = if (darwin) .darwin_errno else .freebsd_errno,
            .code = code,
        }) };
    }
    return .{ .value = @intCast(descriptor) };
}
