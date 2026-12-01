//! Unix pipe contracts over worker completions.

const std = @import("std");
const support = @import("support.zig");
const io = support.io;

test "writing to a closed Unix pipe reports BrokenPipe without losing the worker" {
    var pipe: io.Pipe = .{};
    try pipe.init();
    defer pipe.deinit() catch @panic("pipe cleanup failed");
    try pipe.reader.close();

    var transfer: io.Pipe.Transfer = .{ .end = &pipe.writer, .write_buffer = "data" };
    var loop: io.Loop = undefined;
    try support.init(&loop, .{
        .operations = 2,
        .resources = 1,
        .events = 2,
        .executor = .{ .threads = 1 },
    });
    defer support.deinit(&loop);

    const id = try transfer.submit(&loop, .{});
    const result = try support.one(&loop);
    try std.testing.expectEqualDeep(@as(?io.OpId, id), result.id);
    try std.testing.expect(transfer.complete(result));
    try std.testing.expectEqual(.failed, result.status);
    try std.testing.expectError(error.BrokenPipe, result.check());

    // The same worker must still be available for a subsequent job.
    const Work = struct {
        fn run(_: ?*anyopaque, _: usize) io.Error!usize {
            return 7;
        }
    };
    const next = try loop.work(.{ .context = null, .run = Work.run }, .{});
    const done = try support.one(&loop);
    try std.testing.expectEqualDeep(@as(?io.OpId, next), done.id);
    try done.requireBytes(7);
}
