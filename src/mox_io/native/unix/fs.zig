//! Unix filesystem commands and owned libc directory streams.

const builtin = @import("builtin");
const posix_abi = @import("abi.zig");
const Error = @import("../../error.zig").Error;
const checkPath = @import("../../core/path.zig").validateNative;

const directory_abi = if (builtin.os.tag == .linux) @import("../linux/directory.zig") else @import(
    "bsd/directory.zig",
);
pub const domain = @import("pipe.zig").domain;

pub const DirectoryData = void;

fn errno() *c_int {
    return if (builtin.os.tag == .linux) posix_abi.__errno_location() else posix_abi.__error();
}

pub fn run(self: anytype, native: usize) Error!usize {
    const code = switch (self.action) {
        .make_dir => |a| blk: {
            try checkPath(a.path);
            break :blk posix_abi.mkdir(a.path.ptr, a.permissions);
        },
        .delete_file => |path| blk: {
            try checkPath(path);
            break :blk posix_abi.unlink(path.ptr);
        },
        .remove_dir => |path| blk: {
            try checkPath(path);
            break :blk posix_abi.rmdir(path.ptr);
        },
        .rename => |a| blk: {
            try checkPath(a.from);
            try checkPath(a.to);
            break :blk posix_abi.rename(a.from.ptr, a.to.ptr);
        },
        .set_size => |size| posix_abi.ftruncate(@intCast(native), @intCast(size)),
        .set_permissions => |mode| posix_abi.fchmod(@intCast(native), mode),
        .open_dir => |a| {
            try checkPath(a.path);
            a.directory.native = posix_abi.opendir(a.path.ptr) orelse {
                self.native_error = errno().*;
                return error.NativeFailure;
            };
            a.directory.ended = false;
            a.directory.current = null;
            return 0;
        },
        .read_dir => |a| {
            if (a.directory.ended) {
                return 0;
            }
            while (true) {
                errno().* = 0;
                const next = a.directory.current orelse directory_abi.next(a.directory.native.?);
                const raw = next orelse {
                    self.native_error = errno().*;
                    if (self.native_error != 0) {
                        return error.NativeFailure;
                    }
                    a.directory.ended = true;
                    return 0;
                };
                a.directory.current = raw;
                const offset: usize = directory_abi.name_offset;
                const kind_offset: usize = directory_abi.kind_offset;
                var length: usize = 0;
                const maximum: usize = directory_abi.name_capacity;
                while (length < maximum and raw[offset + length] != 0) : (length += 1) {}
                if (length == maximum) {
                    return error.Capacity;
                }
                if (dot(raw[offset..][0..length])) {
                    a.directory.current = null;
                    continue;
                }
                if (length > a.name.len) {
                    return error.Capacity;
                }
                @memcpy(a.name[0..length], raw[offset..][0..length]);
                self.entry = .{
                    .name = a.name[0..length],
                    .kind = switch (raw[kind_offset]) {
                        4 => .directory,
                        8 => .file,
                        else => .other,
                    },
                };
                a.directory.current = null;
                return 1;
            }
        },
        .close_dir => |dir| blk: {
            const result = posix_abi.closedir(dir.native.?);
            // closedir consumes the directory stream; never reuse its pointer.
            dir.native = null;
            break :blk result;
        },
    };
    if (code != 0) {
        self.native_error = errno().*;
        return error.NativeFailure;
    }
    return 0;
}

fn dot(name: []const u8) bool {
    return (name.len == 1 and name[0] == '.') or
        (name.len == 2 and name[0] == '.' and
            name[1] == '.');
}
