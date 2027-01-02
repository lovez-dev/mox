//! Exercise the generated directory image through both public modules.

const std = @import("std");
const iobolt = @import("iobolt");
const mox = @import("mox");
const assets = @import("assets");

fn next(loop: *iobolt.Loop, deadline: u64) !iobolt.Completion {
    var output: [1]iobolt.Completion = undefined;
    const wait: iobolt.Wait = .{ .until = deadline };
    while (loop.now() < deadline) {
        const batch = try loop.poll(&output, wait);
        if (batch.len != 0) return batch[0];
    }
    return error.TestTimedOut;
}

test "a standalone consumer can write, sync, read and close a file through the shared loop" {
    const expect = std.testing.expect;
    const expectError = std.testing.expectError;
    const allocator = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try temp.dir.realPath(std.testing.io, &buffer);
    const path = try std.fs.path.join(allocator, &.{ buffer[0..len], "item" });
    defer allocator.free(path);

    var loop: mox.io.Loop = undefined;
    const options: iobolt.Loop.Options = .{
        .resources = 1,
        .operations = 1,
        .executor = .{ .threads = 1 },
        .path_capacity = @intCast(path.len),
    };
    try loop.init(allocator, options);
    defer loop.deinit() catch unreachable;
    try expectError(error.DeadlineOverflow, loop.deadlineAfter(std.math.maxInt(u64)));
    const deadline = try loop.deadlineAfter(10 * std.time.ns_per_s);
    const opts: iobolt.SubmitOptions = .{ .tag = 42, .deadline = deadline };
    const long = try std.mem.concat(allocator, u8, &.{ path, "x" });
    defer allocator.free(long);
    try expectError(error.InvalidOptions, loop.openFile(long, .{}, opts));
    try expectError(error.InvalidOptions, loop.openFile("a\x00b", .{}, opts));
    const open: iobolt.fs.OpenOptions = .{ .access = .read_write, .creation = .create_new };
    const id: iobolt.OpId = try loop.openFile(path, open, opts);
    const opened = try next(&loop, deadline);
    try opened.check();
    const file: iobolt.Handle = (try opened.acquired());
    try expect(opened.id.?.eql(id));
    try expectError(error.StaleOperation, loop.cancel(id));
    try expectError(error.Busy, loop.deinit());

    const bytes = "Mox";
    _ = try loop.writeAt(file, bytes, 2, opts);
    const write = try next(&loop, deadline);
    try write.requireBytes(bytes.len);
    try expect(write.kind() == iobolt.Kind.write and write.tag == 42);
    _ = try loop.sync(file, opts);
    const synced = try next(&loop, deadline);
    try synced.check();
    try expect(synced.kind() == .sync);
    _ = try loop.stat(file, opts);
    const stat = try next(&loop, deadline);
    try stat.check();
    try expect((try stat.fileInfo()).size == 5);
    var read: [3]u8 = undefined;
    _ = try loop.readAt(file, &read, 2, opts);
    try (try next(&loop, deadline)).requireBytes(read.len);
    try std.testing.expectEqualStrings(bytes, &read);
    try loop.close(file, .{ .mode = .drain, .tag = 7 });
    const closed = try next(&loop, deadline);
    try closed.check();
    try expect(closed.kind() == .close and closed.id == null and closed.tag == 7);
    try expectError(error.StaleHandle, loop.stat(file, opts));

    _ = try loop.openFile(path, .{}, opts);
    const reopened = try next(&loop, deadline);
    try reopened.check();
    const reader = try reopened.acquired();
    try expectError(error.PermissionDenied, loop.writeAt(reader, bytes, 0, opts));
    try expectError(error.InvalidOptions, loop.readAt(reader, &read, std.math.maxInt(u64), opts));
    try loop.close(reader, .{});
    try (try next(&loop, deadline)).check();
}

test "shared workers release borrowed memory files after completion and cancellation" {
    const pages = iobolt.mem.page_allocator.allocator();
    var fs: iobolt.fs.MemoryFs = undefined;
    try fs.init(pages, .{ .nodes = 2, .open_files = 1, .max_data_bytes = 8 });
    defer fs.deinit() catch unreachable;
    const Writer = struct {
        fn run(context: ?*anyopaque, _: usize) iobolt.Error!usize {
            const files: *iobolt.fs.MemoryFs = @ptrCast(@alignCast(context.?));
            files.writeFile("item", "value") catch return error.NativeFailure;
            return "value".len;
        }
    };
    var executor: mox.io.Executor = undefined;
    try executor.init(pages, .{ .jobs = 2, .clients = 1, .threads = 1 });
    defer executor.deinit() catch unreachable;
    {
        var loop: iobolt.Loop = undefined;
        try loop.init(std.testing.allocator, .{
            .executor = .{ .shared = &executor },
            .resources = 1,
            .operations = 1,
        });
        defer loop.deinit() catch unreachable;
        try std.testing.expectError(error.Busy, executor.deinit());
        const deadline = try loop.deadlineAfter(10 * std.time.ns_per_s);
        const work: iobolt.Work = .{ .context = &fs, .run = Writer.run };
        const id = try loop.work(work, .{ .deadline = deadline });
        // Cancellation can race the write. Access fs only after the result arrives.
        const canceled: iobolt.CancelResult = try loop.cancel(id);
        try std.testing.expectEqual(.requested, canceled);
        const result = try next(&loop, deadline);
        try std.testing.expectError(error.Canceled, result.check());
        try std.testing.expect(result.id.?.eql(id));
        const retry = try loop.work(work, .{ .deadline = deadline });
        try std.testing.expect(!retry.eql(id));
        try (try next(&loop, deadline)).requireBytes(5);
    }
    try std.testing.expectEqual(0, executor.stats().clients);
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqualStrings("value", try fs.readFile("item", &buffer));
}

test "framework and standalone I/O imports share transport and filesystem types" {
    const image = try iobolt.fs.EmbeddedFs.init(assets.image);
    const address = iobolt.Address.loopback(0);
    const config: mox.server.Config = .{
        .gpa = std.testing.allocator,
        .address = address,
        .assets = &image,
        .routes = &.{},
    };
    const native: std.Io.net.IpAddress = try config.address.toNative();
    try std.testing.expectEqualDeep(address, mox.io.Address.fromNative(native));
    try std.testing.expectEqualStrings(
        "Hello from embedded assets.\n",
        try config.assets.?.readFile("nested/message.txt"),
    );
}

test "generated embedded assets preserve nested paths and exact file contents" {
    const fs = try iobolt.fs.EmbeddedFs.init(assets.image);
    const expected = "Hello from embedded assets.\n";

    try std.testing.expectEqualStrings(expected, try fs.readFile("nested/message.txt"));
    try std.testing.expectEqualStrings(expected, try fs.readFile("/nested/message.txt"));
    try std.testing.expectEqual(@as(usize, 1), fs.stats().files);
    try std.testing.expectEqual(@as(usize, 2), fs.stats().directories);
    try std.testing.expectEqual(@as(usize, expected.len), fs.stats().data_bytes);

    var root = try fs.iterate("/");
    const directory = root.next().?;
    try std.testing.expectEqualStrings("nested", directory.name);
    try std.testing.expectEqual(iobolt.fs.Kind.directory, directory.kind);
    try std.testing.expect(root.next() == null);

    var nested = try fs.iterate("nested");
    const entry = nested.next().?;
    try std.testing.expectEqualStrings("message.txt", entry.name);
    try std.testing.expectEqual(iobolt.fs.Kind.file, entry.kind);
    try std.testing.expect(nested.next() == null);
    try std.testing.expectEqual(@as(u64, expected.len), (try fs.stat("nested/message.txt")).size);
    try std.testing.expectError(error.FileNotFound, fs.readFile("message.txt"));
    try std.testing.expectError(error.IsDirectory, fs.readFile("nested"));
    try std.testing.expectError(
        error.ReadOnly,
        fs.open("nested/message.txt", .{ .access = .write }),
    );
}

test "generated embedded files support partial reads and seeking" {
    const fs = try iobolt.fs.EmbeddedFs.init(assets.image);
    var file = try fs.open("nested/message.txt", .{});
    var buffer: [8]u8 = undefined;

    try std.testing.expectEqualStrings("Hello fr", buffer[0..file.read(&buffer)]);
    file.seek(20);
    try std.testing.expectEqualStrings("assets.\n", buffer[0..file.read(&buffer)]);
    try std.testing.expectEqual(@as(usize, 0), file.read(&buffer));
}
