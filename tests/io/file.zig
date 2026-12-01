//! Public file I/O integration tests for native backends and the memory filesystem.

const std = @import("std");
const io = @import("mox_io");
const support = @import("support.zig");

const testing = std.testing;
const loop_options: io.Options = .{
    .operations = 8,
    .resources = 1,
    .events = 4,
    .inbox = 4,
    .executor = .{ .threads = 2 },
};

const memory_fs_allocator: io.mem.Allocator = .{
    .context = null,
    .vtable = &.{ .allocate = allocateMemoryFs, .release = releaseMemoryFs },
};

test "file positioned transfers preserve payload and offsets after sync" {
    const initial = "head|old-data|tail";
    const payload = "new-data";
    const expected = "head|new-data|tail";
    const offset = "head|".len;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    try directory.dir.writeFile(.{ .sub_path = "positioned.bin", .data = initial });
    const path = try absolutePath(directory.dir, "positioned.bin");
    defer testing.allocator.free(path);
    var payload_buffer: [payload.len]u8 = undefined;
    var whole_buffer: [expected.len]u8 = undefined;
    var loop: io.Loop = undefined;
    try support.init(&loop, loop_options);
    defer support.deinit(&loop);

    const file = try openAsync(&loop, path, .{ .access = .read_write });
    const write_id = try file.writeAllAt(payload, offset, .{ .tag = 2 });
    const written = try support.one(&loop);
    try testing.expectEqualDeep(@as(?io.OpId, write_id), written.id);
    try testing.expect(written.kind == .write and written.status == .ok);
    try written.requireBytes(payload.len);

    // A sync barrier orders writes only when their completions have been consumed.
    const sync_id = try file.sync(.{ .tag = 3 });
    const synced = try support.one(&loop);
    try testing.expectEqualDeep(@as(?io.OpId, sync_id), synced.id);
    try testing.expect(synced.kind == .sync and synced.status == .ok);
    try synced.check();

    const stat_id = try file.stat(.{ .tag = 4 });
    const metadata = try support.one(&loop);
    try testing.expectEqualDeep(@as(?io.OpId, stat_id), metadata.id);
    try testing.expect(metadata.kind == .stat and metadata.status == .ok);
    try metadata.check();
    try testing.expect(metadata.file_info.kind == .file);
    try testing.expectEqual(@as(u64, expected.len), metadata.file_info.size);

    _ = try file.readExactAt(&payload_buffer, offset, .{ .tag = 5 });
    const positioned = try support.one(&loop);
    try positioned.requireBytes(payload.len);
    try testing.expectEqualStrings(payload, &payload_buffer);

    _ = try file.readExactAt(&whole_buffer, 0, .{ .tag = 6 });
    const whole = try support.one(&loop);
    try whole.requireBytes(expected.len);
    try testing.expectEqualStrings(expected, &whole_buffer);
}

test "file exact read past EOF preserves partial progress" {
    const prefix = "prefix:";
    const payload = "tail";
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    try directory.dir.writeFile(.{ .sub_path = "partial.bin", .data = prefix ++ payload });
    const path = try absolutePath(directory.dir, "partial.bin");
    defer testing.allocator.free(path);
    var buffer: [payload.len + 8]u8 = undefined;
    var loop: io.Loop = undefined;
    try support.init(&loop, loop_options);
    defer support.deinit(&loop);

    const file = try openAsync(&loop, path, .{});
    const read_id = try file.readExactAt(&buffer, prefix.len, .{ .tag = 2 });
    const result = try support.one(&loop);

    try testing.expectEqualDeep(@as(?io.OpId, read_id), result.id);
    try testing.expect(result.kind == .read and result.status == .eof);
    try result.check();
    try testing.expectEqual(payload.len, result.bytes);
    try testing.expectEqualStrings(payload, buffer[0..result.bytes]);
    try testing.expectError(error.UnexpectedEof, result.requireBytes(buffer.len));
}

test "file empty reads report EOF without progress" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const path = try absolutePath(directory.dir, "empty.bin");
    defer testing.allocator.free(path);
    var buffer: [16]u8 = undefined;
    var loop: io.Loop = undefined;
    try support.init(&loop, loop_options);
    defer support.deinit(&loop);

    const file = try openAsync(&loop, path, .{
        .access = .read_write,
        .creation = .create_new,
    });
    _ = try file.readAt(&buffer, 0, .{ .tag = 2 });
    const eof = try support.one(&loop);
    try testing.expect(eof.kind == .read and eof.status == .eof);
    try eof.requireBytes(0);

    _ = try file.readExactAt(&buffer, 7, .{ .tag = 3 });
    const exact = try support.one(&loop);
    try testing.expect(exact.kind == .read and exact.status == .eof);
    try testing.expectEqual(@as(usize, 0), exact.bytes);
    try exact.check();
    try testing.expectError(error.UnexpectedEof, exact.requireBytes(buffer.len));
}

test "file failed asynchronous open releases its resource slot" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const path = try absolutePath(directory.dir, "missing.bin");
    defer testing.allocator.free(path);
    var loop: io.Loop = undefined;
    try support.init(&loop, loop_options);
    defer support.deinit(&loop);

    const open_id = try loop.openFileAsync(path, .{}, .{ .tag = 1 });
    const failed = try support.one(&loop);
    try testing.expectEqualDeep(@as(?io.OpId, open_id), failed.id);
    try testing.expect(failed.kind == .open and failed.status == .failed);
    try testing.expect(failed.opened == null);
    try testing.expectError(error.NotFound, failed.check());
    try testing.expectEqual(@as(u32, 0), loop.stats().active_operations);
    try testing.expectEqual(@as(u32, 0), loop.stats().active_resources);
    try testing.expectEqual(@as(usize, 0), loop.stats().completions_queued);

    // With one resource slot, a successful retry also proves capacity was returned.
    const file = try openAsync(&loop, path, .{
        .access = .read_write,
        .creation = .create_new,
    });
    try testing.expectEqual(@as(u32, 1), loop.stats().active_resources);
    try file.close(.{ .mode = .drain, .tag = 2 });
    const closed = try support.one(&loop);
    try testing.expect(closed.kind == .close and closed.status == .ok);
    try testing.expectEqualDeep(file.handle, closed.handle);
    try closed.check();
    try testing.expectEqual(@as(u32, 0), loop.stats().active_resources);
}

test "file drain close completes an already submitted write" {
    const payload = "drain preserves this positioned write";
    const offset = 9;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const path = try absolutePath(directory.dir, "drain.bin");
    defer testing.allocator.free(path);
    var buffer: [offset + payload.len + 1]u8 = undefined;
    var results: [2]io.Completion = undefined;
    var loop: io.Loop = undefined;
    try support.init(&loop, loop_options);
    defer support.deinit(&loop);

    const file = try openAsync(&loop, path, .{
        .access = .read_write,
        .creation = .create_new,
    });
    const write_id = try file.writeAllAt(payload, offset, .{ .tag = 2 });
    // Close before polling: the admitted write must finish rather than be canceled.
    try file.close(.{ .mode = .drain, .tag = 3 });
    try support.gather(&loop, &results);

    const written = try completionWithTag(&results, 2);
    const closed = try completionWithTag(&results, 3);
    try testing.expectEqualDeep(@as(?io.OpId, write_id), written.id);
    try testing.expect(written.kind == .write and written.status == .ok);
    try written.requireBytes(payload.len);
    try testing.expect(closed.kind == .close and closed.status == .ok);
    try testing.expectEqualDeep(file.handle, closed.handle);
    try closed.check();
    try testing.expectEqual(@as(u32, 0), loop.stats().active_operations);
    try testing.expectEqual(@as(u32, 0), loop.stats().active_resources);

    const persisted = try directory.dir.readFile("drain.bin", &buffer);
    try testing.expectEqual(@as(usize, offset + payload.len), persisted.len);
    try testing.expectEqualStrings(payload, persisted[offset..]);
}

test "MemoryFs reserve reuses backing at the logical quota" {
    const payload = "data";
    var fs: io.fs.MemoryFs = undefined;
    try fs.init(memory_fs_allocator, .{ .max_data_bytes = payload.len });
    defer fs.deinit() catch @panic("MemoryFs deinit failed");
    const file = try fs.open("reserved.bin", .{ .access = .read_write, .creation = .create_new });
    defer file.close() catch @panic("MemoryFs close failed");
    try file.reserve(payload.len);
    try fs.writeFile("full.bin", payload);
    const before = try file.stat();
    try testing.expect(before.allocated_size >= payload.len);

    try file.reserve(payload.len);

    try testing.expectEqualDeep(before, try file.stat());
    try testing.expectEqual(payload.len, fs.stats().data_bytes);
}

test "MemoryFs reserve grows backing beyond the logical quota" {
    const payload = "data";
    const max_file_size = 256;
    var fs: io.fs.MemoryFs = undefined;
    try fs.init(memory_fs_allocator, .{
        .max_file_size = max_file_size,
        .max_data_bytes = payload.len,
    });
    defer fs.deinit() catch @panic("MemoryFs deinit failed");
    try fs.writeFile("data.bin", payload);
    const file = try fs.open("data.bin", .{ .access = .read_write });
    defer file.close() catch @panic("MemoryFs close failed");
    try file.seek(1);
    const before = try file.stat();
    const requested: usize = @intCast(before.allocated_size + 1);

    try file.reserve(requested);

    const reserved = try file.stat();
    try testing.expect(reserved.allocated_size >= requested);
    try testing.expectEqual(before.size, reserved.size);
    try testing.expectEqual(payload.len, fs.stats().data_bytes);
    var buffer: [payload.len]u8 = undefined;
    const suffix_len = try file.read(&buffer);
    try testing.expectEqualStrings(payload[1..], buffer[0..suffix_len]);

    try testing.expectError(error.FileTooLarge, file.reserve(max_file_size + 1));
    try testing.expectError(error.QuotaExceeded, file.write("!"));
    try testing.expectError(error.QuotaExceeded, file.truncate(payload.len + 1));
    try testing.expectError(error.QuotaExceeded, fs.writeFile("data.bin", payload ++ "!"));
    try testing.expectError(error.QuotaExceeded, fs.writeFile("new.bin", "!"));
    try testing.expectError(error.FileNotFound, fs.stat("new.bin"));
    try testing.expectEqualDeep(reserved, try file.stat());
    try testing.expectEqual(payload.len, fs.stats().data_bytes);
    try testing.expectEqualStrings(payload, try fs.readFile("data.bin", &buffer));
}

fn absolutePath(directory: std.fs.Dir, basename: []const u8) ![]u8 {
    const root = try directory.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(root);
    return std.fs.path.join(testing.allocator, &.{ root, basename });
}

fn openAsync(loop: *io.Loop, path: []const u8, options: io.fs.OpenOptions) !io.File {
    const id = try loop.openFileAsync(path, options, .{ .tag = 1 });
    const opened = try support.one(loop);
    try testing.expectEqualDeep(@as(?io.OpId, id), opened.id);
    try testing.expect(opened.kind == .open and opened.status == .ok);
    try opened.check();
    try testing.expect(opened.opened != null);
    return .{ .loop = loop, .handle = opened.opened.? };
}

fn completionWithTag(results: []const io.Completion, tag: usize) !io.Completion {
    for (results) |result| {
        if (result.tag == tag) {
            return result;
        }
    }
    return error.MissingCompletion;
}

fn allocateMemoryFs(
    _: ?*anyopaque,
    size: usize,
    alignment: usize,
) error{OutOfMemory}!io.mem.Allocation {
    const bytes = testing.allocator.rawAlloc(
        size,
        std.mem.Alignment.fromByteUnits(alignment),
        @returnAddress(),
    ) orelse return error.OutOfMemory;
    return .{ .bytes = bytes[0..size], .requested = size, .alignment = alignment };
}

fn releaseMemoryFs(_: ?*anyopaque, allocation: io.mem.Allocation) void {
    testing.allocator.rawFree(
        allocation.bytes,
        std.mem.Alignment.fromByteUnits(allocation.alignment),
        @returnAddress(),
    );
}
