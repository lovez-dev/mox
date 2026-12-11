//! Standalone regression tests for the helpers shared by the HTTP I/O adapter.
//! Run with `zig test src/mox_io/helpers_test.zig -lc`.

const std = @import("std");
const testing = std.testing;
const MemoryFs = @import("api/fs/MemoryFs.zig");
const EmbeddedFs = @import("api/fs/EmbeddedFs.zig");
const Image = @import("api/fs/Image.zig");
const Executor = @import("runtime/Executor.zig");
const protocol = @import("core/protocol.zig");
const values = @import("core/values.zig");
const sync = @import("native/sync.zig");
const system = @import("native/system.zig");
const pages = @import("mem/page_allocator.zig");

test {
    _ = @import("core/address.zig");
}

test "page allocator and native system helpers work without a network runtime" {
    const allocator = pages.allocator();
    const allocation = try allocator.allocate(5000, 64);
    defer allocator.release(allocation);
    @memset(allocation.bytes, 0x5a);
    try testing.expectEqual(@as(usize, 0), @intFromPtr(allocation.bytes.ptr) % 64);
    try testing.expect(allocation.bytes.len >= 5000);
    const before = system.now();
    try testing.expect(system.now() >= before);
    try testing.expectEqual(system.threadId(), sync.Thread.currentId());
    try testing.expect(try system.native.cpuCount() > 0);
    system.writeStdout("");
    system.writeStderr("");
}

test "memory filesystem preserves open unlinked files and frees its allocations" {
    var fs: MemoryFs = undefined;
    try fs.init(pages.allocator(), .{ .nodes = 8, .open_files = 2, .max_data_bytes = 16 });
    defer fs.deinit() catch @panic("memory filesystem cleanup failed");
    try fs.makePath("assets/css");
    try fs.writeFile("assets/css/site.css", "hello");
    const file = try fs.open("assets/css/site.css", .{ .access = .read_write });
    try fs.deleteFile("assets/css/site.css");
    try testing.expectError(error.FileNotFound, fs.stat("assets/css/site.css"));
    try testing.expectError(error.Busy, fs.deinit());
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("hello", buffer[0..try file.read(&buffer)]);
    try file.close();
    try testing.expectEqual(@as(usize, 0), fs.stats().data_bytes);
    try testing.expectEqual(@as(usize, 0), fs.stats().unlinked_files);
    try fs.deinit();
    try testing.expectEqual(@as(usize, 0), fs.stats().memory.live_reserved_bytes);
}

test "native UTF-16 paths preserve supplementary scalars and reject invalid input" {
    const path = @import("core/path.zig");
    var units: [8]u16 = undefined;
    const encoded = try path.utf16("a\u{1f600}", &units);
    try testing.expectEqualSlices(u16, &.{ 'a', 0xd83d, 0xde00 }, encoded);
    try testing.expectEqual(@as(u16, 0), encoded.ptr[encoded.len]);
    try testing.expectError(error.Capacity, path.utf16("a\u{1f600}", units[0..3]));
    try testing.expectError(error.InvalidOptions, path.utf16("a\x00b", &units));
    try testing.expectError(error.InvalidOptions, path.utf16("\xed\xa0\x80", &units));
    try testing.expectError(error.InvalidPath, path.virtual.canonical("assets/../secret"));
    try testing.expectError(error.InvalidPath, path.virtual.canonical("assets/\xff"));
}

test "embedded image validates and serves immutable static file contents" {
    const name = "index.html";
    const data = "<h1>Hello</h1>";
    var bytes: [Image.header_size + Image.entry_size + name.len + data.len]u8 = @splat(0);
    @memcpy(bytes[0..8], Image.magic);
    Image.write(u32, bytes[8..12], Image.version);
    Image.write(u32, bytes[12..16], Image.entry_size);
    Image.write(u64, bytes[16..24], 1);
    Image.write(u64, bytes[24..32], name.len);
    Image.write(u64, bytes[32..40], data.len);
    const record = bytes[Image.header_size..][0..Image.entry_size];
    Image.write(u32, record[8..12], name.len);
    Image.write(u64, record[24..32], data.len);
    Image.write(u64, record[32..40], Image.root_parent);
    @memcpy(bytes[Image.header_size + Image.entry_size ..][0..name.len], name);
    @memcpy(bytes[Image.header_size + Image.entry_size + name.len ..], data);

    const fs = try EmbeddedFs.init(&bytes);
    try testing.expectEqualStrings(data, try fs.readFile("/index.html"));
    try testing.expectError(error.ReadOnly, fs.open("index.html", .{ .access = .write }));
    var iterator = try fs.iterate("/");
    try testing.expectEqualStrings(name, iterator.next().?.name);
    try testing.expect(iterator.next() == null);
    var file = try fs.open(name, .{});
    var output: [32]u8 = undefined;
    try testing.expectEqualStrings(data, output[0..file.read(&output)]);
    try testing.expectEqual(@as(usize, 0), file.read(&output));

    Image.write(u64, record[24..32], data.len + 1);
    try testing.expectError(error.InvalidImage, EmbeddedFs.init(&bytes));
}

const Notification = struct {
    mutex: sync.Mutex = .{},
    condition: sync.Condition = .{},
    ready: bool = false,

    fn wake(context: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.mutex.lock();
        self.ready = true;
        self.condition.signal();
        self.mutex.unlock();
    }

    fn wait(self: *@This()) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.ready) self.condition.wait(&self.mutex);
    }
};

fn perform(_: *protocol.Request, _: []u8) protocol.Event {
    unreachable;
}

fn work(context: ?*anyopaque, _: usize) @import("error.zig").Error!usize {
    const count: *usize = @ptrCast(@alignCast(context.?));
    count.* += 1;
    return 42;
}

test "blocking executor retires callbacks before releasing client storage" {
    var notification: Notification = .{};
    try notification.mutex.init();
    defer notification.mutex.deinit();
    try notification.condition.init();
    defer notification.condition.deinit();
    var executor: Executor = undefined;
    try executor.init(pages.allocator(), .{ .jobs = 2, .clients = 1, .threads = 1 });
    defer executor.deinit() catch @panic("executor cleanup failed");
    var client = try executor.attach(2, 4096, perform, &notification, Notification.wake);
    var calls: usize = 0;
    var request: protocol.Request = .{
        .id = .{ .index = 0, .generation = 1 },
        .handle = values.invalid_handle,
        .native = values.invalid_native,
        .kind = .work,
        .options = .{},
        .work = .{ .context = &calls, .run = work },
    };
    try client.submit(&request);
    try testing.expectError(error.Busy, executor.deinit());
    notification.wait();
    var results: [1]protocol.Event = undefined;
    try testing.expectEqual(@as(usize, 1), client.poll(&results));
    try testing.expectEqual(@as(usize, 1), calls);
    try testing.expectEqual(@as(usize, 42), results[0].bytes);
    try testing.expectEqual(values.Status.ok, results[0].status);
    try testing.expectEqualDeep(request.id, results[0].id);
    client.deinit();
}
