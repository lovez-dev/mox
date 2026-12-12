//! Verify assets produced by the real host-side generator, rather than a hand-built image.
const std = @import("std");
const mox_io = @import("mox_io");
const assets = @import("assets");

test "generated embedded assets preserve nested paths and exact file contents" {
    const fs = try mox_io.fs.EmbeddedFs.init(assets.image);
    const expected = "Hello from embedded assets.\n";

    try std.testing.expectEqualStrings(expected, try fs.readFile("nested/message.txt"));
    try std.testing.expectEqualStrings(expected, try fs.readFile("/nested/message.txt"));
    try std.testing.expectEqual(@as(usize, 1), fs.stats().files);
    try std.testing.expectEqual(@as(usize, 2), fs.stats().directories);
    try std.testing.expectEqual(@as(usize, expected.len), fs.stats().data_bytes);

    var root = try fs.iterate("/");
    const directory = root.next().?;
    try std.testing.expectEqualStrings("nested", directory.name);
    try std.testing.expectEqual(mox_io.fs.Kind.directory, directory.kind);
    try std.testing.expect(root.next() == null);

    var nested = try fs.iterate("nested");
    const entry = nested.next().?;
    try std.testing.expectEqualStrings("message.txt", entry.name);
    try std.testing.expectEqual(mox_io.fs.Kind.file, entry.kind);
    try std.testing.expect(nested.next() == null);
    try std.testing.expectEqual(@as(u64, expected.len), (try fs.stat("nested/message.txt")).size);
    try std.testing.expectError(error.FileNotFound, fs.readFile("message.txt"));
    try std.testing.expectError(error.IsDirectory, fs.readFile("nested"));
    try std.testing.expectError(error.ReadOnly, fs.open("nested/message.txt", .{ .access = .write }));
}

test "generated embedded files support partial reads and seeking" {
    const fs = try mox_io.fs.EmbeddedFs.init(assets.image);
    var file = try fs.open("nested/message.txt", .{});
    var buffer: [8]u8 = undefined;

    try std.testing.expectEqualStrings("Hello fr", buffer[0..file.read(&buffer)]);
    file.seek(20);
    try std.testing.expectEqualStrings("assets.\n", buffer[0..file.read(&buffer)]);
    try std.testing.expectEqual(@as(usize, 0), file.read(&buffer));
}
