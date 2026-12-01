//! Public lifecycle contracts shared by every explicitly selected backend.

const std = @import("std");
const io = @import("mox_io");
const support = @import("support.zig");
const testing = std.testing;
const second = std.time.ns_per_s;
const Flag = std.atomic.Value(bool);

fn expectEmpty(loop: *io.Loop) !void {
    const stats = loop.stats();
    try testing.expectEqual(@as(u32, 0), stats.active_operations);
    try testing.expectEqual(@as(u32, 0), stats.active_resources);
    try testing.expectEqual(@as(usize, 0), stats.completions_queued);
    try testing.expectEqual(@as(u32, 0), stats.timers_active);
}

fn waitFlag(flag: *const Flag, deadline: u64) !void {
    while (!flag.load(.acquire)) {
        if (io.now() >= deadline) {
            return error.HandshakeTimedOut;
        }
        io.sync.Thread.yield();
    }
}

fn joinBounded(thread: *io.sync.Thread, done: *const Flag) void {
    waitFlag(done, io.now() + 5 * second) catch {
        @panic("producer did not finish within five seconds");
    };
    thread.join();
}

fn waitQueued(loop: *io.Loop) !void {
    const deadline = io.now() + 5 * second;
    while (loop.stats().completions_queued == 0) {
        if (io.now() >= deadline) {
            return error.CompletionTimedOut;
        }
        _ = try loop.poll(&.{}, .{ .until = deadline });
    }
}

test "an already due timer delivers one successful completion" {
    var loop: io.Loop = undefined;
    var extra: [1]io.Completion = undefined;
    try support.init(&loop, .{ .operations = 1, .resources = 1 });
    defer support.deinit(&loop);

    const id = try loop.sleepUntil(io.now(), 11);
    const completion = try support.one(&loop);
    try testing.expectEqualDeep(id, completion.id.?);
    try testing.expectEqual(.timer, completion.kind);
    try testing.expectEqual(.ok, completion.status);
    try testing.expectEqual(@as(usize, 11), completion.tag);
    try completion.check();
    try testing.expectEqual(@as(usize, 0), try loop.poll(&extra, .none));
    try expectEmpty(&loop);
}

test "timer cancellation is terminal once and a consumed OpId stays stale" {
    var loop: io.Loop = undefined;
    var extra: [1]io.Completion = undefined;
    try support.init(&loop, .{ .operations = 1, .resources = 1 });
    defer support.deinit(&loop);

    const id = try loop.sleepUntil(io.now() + 60 * second, 21);
    try testing.expectEqual(.requested, try loop.cancel(id));
    try testing.expectEqual(.already_completed, try loop.cancel(id));
    const completion = try support.one(&loop);
    try testing.expectEqualDeep(id, completion.id.?);
    try testing.expectEqual(.timer, completion.kind);
    try testing.expectEqual(.canceled, completion.status);
    try testing.expectError(error.Canceled, completion.check());

    const replacement = try loop.sleepUntil(io.now(), 22);
    try testing.expect(!std.meta.eql(id, replacement));
    try testing.expectError(error.StaleOperation, loop.cancel(id));
    const next = try support.one(&loop);
    try testing.expectEqualDeep(replacement, next.id.?);
    try testing.expectEqual(.ok, next.status);
    try testing.expectEqual(@as(usize, 22), next.tag);
    try testing.expectEqual(@as(usize, 0), try loop.poll(&extra, .none));
    try expectEmpty(&loop);
}

test "operation capacity preserves admitted work until its completion is consumed" {
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 1, .resources = 1 });
    defer support.deinit(&loop);

    const id = try loop.sleepUntil(io.now(), 31);
    try testing.expectError(error.Capacity, loop.sleepUntil(io.now(), 32));
    _ = try loop.poll(&.{}, .none);
    try testing.expectEqual(@as(usize, 1), loop.stats().completions_queued);
    try testing.expectError(error.Capacity, loop.sleepUntil(io.now(), 33));
    const completion = try support.one(&loop);
    try testing.expectEqualDeep(id, completion.id.?);
    try testing.expectEqual(.ok, completion.status);
    try testing.expectEqual(@as(usize, 31), completion.tag);

    const replacement = try loop.sleepUntil(io.now(), 34);
    const next = try support.one(&loop);
    try testing.expectEqualDeep(replacement, next.id.?);
    try testing.expectEqual(.ok, next.status);
    try testing.expectEqual(@as(usize, 34), next.tag);
    try expectEmpty(&loop);
}

test "an empty poll output drives the loop without consuming a completion" {
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 1, .resources = 1 });
    defer support.deinit(&loop);

    const id = try loop.sleepUntil(io.now(), 41);
    try testing.expectEqual(@as(usize, 0), try loop.poll(&.{}, .none));
    try testing.expectEqual(@as(usize, 1), loop.stats().completions_queued);
    try testing.expectEqual(@as(u32, 1), loop.stats().active_operations);
    try testing.expectEqual(@as(usize, 0), try loop.poll(&.{}, .none));
    try testing.expectEqual(@as(usize, 1), loop.stats().completions_queued);

    const completion = try support.one(&loop);
    try testing.expectEqualDeep(id, completion.id.?);
    try testing.expectEqual(.ok, completion.status);
    try testing.expectEqual(@as(usize, 41), completion.tag);
    try expectEmpty(&loop);
}

test "a close completion retains resource capacity until consumed and invalidates its handle" {
    var loop: io.Loop = undefined;
    try support.init(&loop, .{ .operations = 1, .resources = 1 });
    defer support.deinit(&loop);

    const handle = try loop.openStream(.ipv4);
    try loop.close(handle, .{ .tag = 51 });
    try waitQueued(&loop);
    try testing.expectEqual(@as(u32, 1), loop.stats().active_resources);
    try testing.expectError(error.Capacity, loop.openStream(.ipv4));
    const completion = try support.one(&loop);
    try testing.expectEqual(.close, completion.kind);
    try testing.expectEqualDeep(handle, completion.handle);
    try testing.expectEqual(@as(usize, 51), completion.tag);
    try testing.expect(completion.id == null);
    try completion.check();
    try testing.expectEqual(@as(u32, 0), loop.stats().active_resources);

    const replacement = try loop.openStream(.ipv4);
    try testing.expect(!std.meta.eql(handle, replacement));
    try testing.expectError(error.StaleHandle, loop.close(handle, .{}));
    try loop.close(replacement, .{ .tag = 52 });
    const next = try support.one(&loop);
    try testing.expectEqual(.close, next.kind);
    try testing.expectEqualDeep(replacement, next.handle);
    try testing.expectEqual(@as(usize, 52), next.tag);
    try next.check();
    try expectEmpty(&loop);
}

test "shutdown rejects new work and posts while admitted results remain drainable" {
    var loop: io.Loop = undefined;
    var completions: [3]io.Completion = undefined;
    try support.init(&loop, .{ .operations = 2, .resources = 1, .inbox = 4 });
    defer support.deinit(&loop);

    const handle = try loop.openStream(.ipv4);
    const first = try loop.sleepUntil(io.now() + 60 * second, 61);
    const second_id = try loop.sleepUntil(io.now() + 60 * second, 62);
    try loop.shutdown();
    try testing.expectError(error.Closing, loop.sleepUntil(io.now(), 63));
    try testing.expectError(error.Closing, loop.openStream(.ipv4));
    try testing.expectError(error.Closing, loop.post(.stop));

    try support.gather(&loop, &completions);
    var saw_first = false;
    var saw_second = false;
    var saw_close = false;
    for (completions) |completion| {
        switch (completion.kind) {
            .timer => {
                try testing.expectEqual(.canceled, completion.status);
                if (std.meta.eql(first, completion.id.?)) {
                    try testing.expect(!saw_first);
                    saw_first = true;
                    try testing.expectEqual(@as(usize, 61), completion.tag);
                } else {
                    try testing.expectEqualDeep(second_id, completion.id.?);
                    try testing.expect(!saw_second);
                    saw_second = true;
                    try testing.expectEqual(@as(usize, 62), completion.tag);
                }
            },
            .close => {
                try testing.expect(!saw_close);
                saw_close = true;
                try testing.expectEqualDeep(handle, completion.handle);
                try completion.check();
            },
            else => return error.UnexpectedCompletion,
        }
    }
    try testing.expect(saw_first and saw_second and saw_close);
    try expectEmpty(&loop);
}

const WakeContext = struct {
    loop: *io.Loop,
    ready: Flag = Flag.init(false),
    armed: Flag = Flag.init(false),
    done: Flag = Flag.init(false),
    post_error: ?(io.Error || error{HandshakeTimedOut}) = null,
    task_error: ?io.Error = null,
    ran: bool = false,
    owner_id: u64 = 0,

    fn produce(raw: *anyopaque) void {
        const self: *WakeContext = @ptrCast(@alignCast(raw));
        defer self.done.store(true, .release);
        self.ready.store(true, .release);
        waitFlag(&self.armed, io.now() + 5 * second) catch |err| {
            self.post_error = err;
            return;
        };
        self.loop.post(.{ .task = .{ .context = self, .run = task } }) catch |err| {
            self.post_error = err;
        };
    }

    fn task(raw: ?*anyopaque, loop: *io.Loop) void {
        const self: *WakeContext = @ptrCast(@alignCast(raw.?));
        self.ran = true;
        self.owner_id = io.sync.Thread.currentId();
        _ = loop.sleepUntil(io.now(), 71) catch |err| {
            self.task_error = err;
            return;
        };
    }
};

test "a cross thread post makes an armed owner poll return before its wait deadline" {
    var loop: io.Loop = undefined;
    var context: WakeContext = .{ .loop = &loop };
    var producer: io.sync.Thread = .{};
    var output: [1]io.Completion = undefined;
    try support.init(&loop, .{ .operations = 1, .resources = 1, .inbox = 1 });
    defer support.deinit(&loop);
    try producer.start(WakeContext.produce, &context);
    defer {
        context.armed.store(true, .release);
        joinBounded(&producer, &context.done);
    }

    try waitFlag(&context.ready, io.now() + 5 * second);
    const started = io.now();
    const deadline = started + 5 * second;
    context.armed.store(true, .release);
    // Publication can race entry into the native wait; both paths must return promptly.
    // Check bounded poll progress and an owner-executed task, not just inbox counters.
    var count = try loop.poll(&output, .{ .until = deadline });
    try testing.expect(io.now() - started < 2 * second);
    try waitFlag(&context.done, deadline);
    if (context.post_error) |err| {
        return err;
    }
    if (count == 0) {
        count = try loop.poll(&output, .none);
    }
    try testing.expect(context.ran);
    try testing.expectEqual(io.sync.Thread.currentId(), context.owner_id);
    if (context.task_error) |err| {
        return err;
    }
    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqual(.timer, output[0].kind);
    try testing.expectEqual(.ok, output[0].status);
    try testing.expectEqual(@as(usize, 71), output[0].tag);
    try expectEmpty(&loop);
}

const WrongThreadContext = struct {
    loop: *io.Loop,
    done: Flag = Flag.init(false),
    result: ?io.Error = null,

    fn run(raw: *anyopaque) void {
        const self: *WrongThreadContext = @ptrCast(@alignCast(raw));
        defer self.done.store(true, .release);
        _ = self.loop.sleepUntil(io.now(), 81) catch |err| {
            self.result = err;
            return;
        };
    }
};

test "a non owner submission returns WrongThread without reserving an operation" {
    var loop: io.Loop = undefined;
    var context: WrongThreadContext = .{ .loop = &loop };
    var producer: io.sync.Thread = .{};
    try support.init(&loop, .{ .operations = 1, .resources = 1 });
    defer support.deinit(&loop);
    try producer.start(WrongThreadContext.run, &context);
    defer joinBounded(&producer, &context.done);

    try waitFlag(&context.done, io.now() + 5 * second);
    try testing.expectEqual(@as(?io.Error, error.WrongThread), context.result);
    try expectEmpty(&loop);
    const id = try loop.sleepUntil(io.now(), 82);
    const completion = try support.one(&loop);
    try testing.expectEqualDeep(id, completion.id.?);
    try testing.expectEqual(.ok, completion.status);
    try testing.expectEqual(@as(usize, 82), completion.tag);
    try expectEmpty(&loop);
}
