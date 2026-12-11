//! Child lifecycle contracts exercised through the public mox_io API.

const builtin = @import("builtin");
const std = @import("std");
const support = @import("support.zig");

const io = support.io;
const testing = std.testing;

test "wait retires an externally reaped child without an exit status" {
    const domain: io.NativeDomain = switch (builtin.os.tag) {
        .linux => .linux_errno,
        .macos => .darwin_errno,
        .freebsd => .freebsd_errno,
        else => return error.SkipZigTest,
    };

    var child: io.process.Child = .{};
    var loop: io.Loop = undefined;
    try support.init(&loop, .{
        .operations = 1,
        .resources = 1,
        .events = 1,
        .executor = .{ .threads = 1 },
    });
    defer support.deinit(&loop);

    try child.spawn(.{ .argv = &.{ "/bin/sh", "-c", "exit 23" } });
    // Reap only this test's child, without changing SIGCHLD or signaling its old PID.
    try reapChild(@intCast(child.native), loop.now() + support.timeout_ns);

    const id = try child.wait(&loop, .{});
    const result = try support.one(&loop);
    const before_complete = child.deinit();
    const consumed = child.complete(result);

    try testing.expectEqual(id, result.id.?);
    try testing.expectEqual(.failed, result.status);
    try testing.expectError(error.NativeFailure, result.check());
    try testing.expectEqual(io.NativeError{
        .domain = domain,
        .code = @intFromEnum(std.posix.E.CHILD),
    }, result.failure.?.native.?);
    try testing.expectEqual(null, child.termination);
    try testing.expectError(error.Busy, before_complete);
    try testing.expect(consumed);
    try testing.expect(child.reaped);

    try testing.expectError(error.InvalidState, child.wait(&loop, .{}));
    try child.deinit();
}

fn reapChild(pid: std.posix.pid_t, deadline: u64) !void {
    var status: c_int = 0;
    while (io.now() < deadline) {
        const result = std.c.waitpid(pid, &status, std.posix.W.NOHANG);
        switch (std.posix.errno(result)) {
            .SUCCESS => if (result == pid) {
                return;
            },
            .INTR => continue,
            else => return error.ExternalReapFailed,
        }
        io.sync.Thread.yield();
    }
    return error.ChildExitTimeout;
}
