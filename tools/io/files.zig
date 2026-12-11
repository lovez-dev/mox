//! File metadata and reads without following the final path component.

const std = @import("std");

pub fn stat(io: std.Io, dir: std.Io.Dir, name: []const u8) !std.Io.File.Stat {
    return dir.statFile(io, name, .{ .follow_symlinks = false });
}

pub fn openFile(io: std.Io, dir: std.Io.Dir, name: []const u8) !std.Io.File {
    const file = try dir.openFile(io, name, .{
        .follow_symlinks = false,
        .allow_directory = false,
    });
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) {
        return error.UnsupportedFileType;
    }
    return file;
}

test "metadata and reads use the provided I/O implementation" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "asset.txt", .data = "asset bytes" });

    const metadata = try stat(io, temp.dir, "asset.txt");
    try std.testing.expectEqual(.file, metadata.kind);
    try std.testing.expectEqual(11, metadata.size);

    const file = try openFile(io, temp.dir, "asset.txt");
    defer file.close(io);
    var buffer: [11]u8 = undefined;
    const length = try file.readPositionalAll(io, &buffer, 0);
    try std.testing.expectEqualStrings("asset bytes", buffer[0..length]);
}
