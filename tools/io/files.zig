//! File metadata and reads without following the final path component.

const std = @import("std");
const builtin = @import("builtin");

pub fn stat(dir: std.fs.Dir, name: []const u8) !std.fs.File.Stat {
    if (builtin.os.tag == .windows) {
        const file = try openWindows(dir, name, .any, std.os.windows.FILE_READ_ATTRIBUTES);
        defer file.close();
        return file.stat();
    }
    return .fromPosix(try std.posix.fstatat(dir.fd, name, std.posix.AT.SYMLINK_NOFOLLOW));
}

pub fn openFile(dir: std.fs.Dir, name: []const u8) !std.fs.File {
    const file: std.fs.File = if (builtin.os.tag == .windows)
        try openWindows(dir, name, .file_only, std.os.windows.GENERIC_READ)
    else
        .{ .handle = try std.posix.openat(
            dir.fd,
            name,
            .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true },
            0,
        ) };
    errdefer file.close();
    if ((try file.stat()).kind != .file) {
        return error.UnsupportedFileType;
    }
    return file;
}

fn openWindows(
    dir: std.fs.Dir,
    name: []const u8,
    filter: std.os.windows.OpenFileOptions.Filter,
    access: u32,
) !std.fs.File {
    const w = std.os.windows;
    const path = try w.sliceToPrefixedFileW(dir.fd, name);
    // Zig 0.14's OpenFile omits synchronous I/O when opening reparse points.
    // The packer reads synchronously, so request both flags on the same handle.
    const length = std.math.cast(u16, path.span().len * @sizeOf(u16)) orelse
        return error.NameTooLong;
    var nt_name: w.UNICODE_STRING = .{
        .Length = length,
        .MaximumLength = length,
        .Buffer = @constCast(path.span().ptr),
    };
    var attributes: w.OBJECT_ATTRIBUTES = .{
        .Length = @sizeOf(w.OBJECT_ATTRIBUTES),
        .RootDirectory = if (std.fs.path.isAbsoluteWindowsWTF16(path.span())) null else dir.fd,
        .Attributes = 0,
        .ObjectName = &nt_name,
        .SecurityDescriptor = null,
        .SecurityQualityOfService = null,
    };
    var handle: w.HANDLE = undefined;
    var status: w.IO_STATUS_BLOCK = undefined;
    const result = w.ntdll.NtCreateFile(
        &handle,
        w.SYNCHRONIZE | access,
        &attributes,
        &status,
        null,
        w.FILE_ATTRIBUTE_NORMAL,
        w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE,
        w.FILE_OPEN,
        w.FILE_SYNCHRONOUS_IO_NONALERT | w.FILE_OPEN_REPARSE_POINT | (if (filter == .file_only)
            w.FILE_NON_DIRECTORY_FILE
        else
            @as(u32, 0)),
        null,
        0,
    );
    return switch (result) {
        .SUCCESS => .{ .handle = handle },
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.FileNotFound,
        .ACCESS_DENIED, .SHARING_VIOLATION => error.AccessDenied,
        .FILE_IS_A_DIRECTORY => error.UnsupportedFileType,
        else => w.unexpectedStatus(result),
    };
}
