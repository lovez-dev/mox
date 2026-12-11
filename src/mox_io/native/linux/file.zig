//! Linux file primitives shared by synchronous opens and completion workers.

const s = @import("abi.zig");
const OpenOptions = @import("../../core/file_types.zig").OpenOptions;
const Error = @import("../../error.zig").Error;

/// Preserve negative kernel errno values for asynchronous completion reporting.
pub fn open(path: []const u8, options: OpenOptions, scratch: []u8) Error!isize {
    try options.validate();
    if (path.len >= scratch.len) {
        return error.Capacity;
    }
    for (path) |byte| {
        if (byte == 0) {
            return error.InvalidOptions;
        }
    }
    @memcpy(scratch[0..path.len], path);
    scratch[path.len] = 0;
    const access: usize = switch (options.access) {
        .read => 0,
        .write => 1,
        .read_write => 2,
    };

    const creation: usize = switch (options.creation) {
        .open_existing => 0,
        .open_or_create => s.o_creat,
        .create_new => s.o_creat | s.o_excl,
        .truncate_existing => s.o_trunc,
        .create_always => s.o_creat | s.o_trunc,
    };
    while (true) {
        const result = s.openat(
            s.at_fdcwd,
            scratch[0..path.len :0].ptr,
            s.o_cloexec | access | creation,
            options.permissions,
        );
        if (s.errno(result) != 4) {
            return result;
        }
    }
}

pub fn openFile(path: []const u8, options: OpenOptions, scratch: []u8) Error!usize {
    return openFileResult(path, options, scratch).unwrap();
}

pub fn openFileResult(
    path: []const u8,
    options: OpenOptions,
    scratch: []u8,
) @import("../../error.zig").Outcome(
    usize,
) {
    const descriptor = open(path, options, scratch) catch |err| return .{
        .failure = .{ .kind = err },
    };
    const code: i32 = @intCast(s.errno(descriptor));
    if (code != 0) {
        return .{ .failure = @import("../error_mapping.zig").classify(.{
            .domain = .linux_errno,
            .code = code,
        }) };
    }
    return .{ .value = @intCast(descriptor) };
}
