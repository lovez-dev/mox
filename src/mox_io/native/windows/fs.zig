//! Win32 UTF-16 filesystem commands and FindFirstFile directory state.

const win_abi = @import("abi.zig");

const w = win_abi;
const Error = @import("../../error.zig").Error;
const checkPath = @import("../../core/path.zig").validateNative;

pub const domain: @import("../../error.zig").NativeDomain = .win32;
pub const DirectoryData = win_abi.FindData;

fn wide(path: [:0]const u8, buffer: []u16) Error![:0]u16 {
    try checkPath(path);
    return @import("../../core/path.zig").utf16(path, buffer);
}

pub fn run(self: anytype, native: usize) Error!usize {
    var first: [32768]u16 = undefined;
    var second: [32768]u16 = undefined;
    const code = switch (self.action) {
        .make_dir => |a| win_abi.CreateDirectoryW((try wide(a.path, &first)).ptr, null),
        .delete_file => |path| win_abi.DeleteFileW((try wide(path, &first)).ptr),
        .remove_dir => |path| win_abi.RemoveDirectoryW((try wide(path, &first)).ptr),
        .rename => |a| win_abi.MoveFileExW(
            (try wide(a.from, &first)).ptr,
            (try wide(a.to, &second)).ptr,
            1,
        ),
        .set_size => |size| blk: {
            const value: i64 = @intCast(size);
            break :blk win_abi.SetFileInformationByHandle(@ptrFromInt(native), 6, &value, 8);
        },
        .set_permissions => return error.BackendUnavailable,
        .open_dir => |a| {
            const path = try wide(a.path, &first);
            if (path.len + 3 >= first.len) {
                return error.Capacity;
            }
            first[path.len] = '\\';
            first[path.len + 1] = '*';
            first[path.len + 2] = 0;
            const handle = win_abi.FindFirstFileW(
                first[0 .. path.len + 2 :0].ptr,
                &a.directory.data,
            );
            if (handle == w.invalid_handle) {
                self.native_error = @bitCast(w.GetLastError());
                return error.NativeFailure;
            }
            a.directory.native = handle;
            a.directory.first = true;
            a.directory.ended = false;
            return 0;
        },
        .read_dir => |a| {
            if (a.directory.ended) {
                return 0;
            }
            while (true) {
                if (!a.directory.first and
                    win_abi.FindNextFileW(a.directory.native.?, &a.directory.data) == 0)
                {
                    if (w.GetLastError() != 18) {
                        self.native_error = @bitCast(w.GetLastError());
                        return error.NativeFailure;
                    }
                    a.directory.ended = true;
                    return 0;
                }
                a.directory.first = false;
                const data = &a.directory.data;
                var length: usize = 0;
                while (length < data.name.len and data.name[length] != 0) : (length += 1) {}
                if ((length == 1 and
                    data.name[0] == '.') or
                    (length == 2 and
                        data.name[0] == '.' and
                        data.name[1] == '.'))
                {
                    continue;
                }
                if (a.name.len > 0x7fffffff) {
                    return error.InvalidOptions;
                }
                const count = win_abi.WideCharToMultiByte(
                    65001,
                    0x80,
                    &data.name,
                    @intCast(length),
                    a.name.ptr,
                    @intCast(a.name.len),
                    null,
                    null,
                );
                if (count <= 0 or a.name.len == 0) {
                    a.directory.first = true;
                    return error.Capacity;
                }
                self.entry = .{
                    .name = a.name[0..@intCast(count)],
                    .kind = if (data.attributes & 0x400 != 0)
                        .other
                    else if (data.attributes & 0x10 != 0)
                        .directory
                    else
                        .file,
                };
                return 1;
            }
        },
        .close_dir => |dir| blk: {
            const result = win_abi.FindClose(dir.native.?);
            if (result != 0) {
                dir.native = null;
            }
            break :blk result;
        },
    };
    if (code == 0) {
        self.native_error = @bitCast(w.GetLastError());
        return error.NativeFailure;
    }
    return 0;
}
