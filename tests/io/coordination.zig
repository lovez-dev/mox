//! Public stream, group and dispatcher coordination over real Loop completions.

const std = @import("std");
const io = @import("mox_io");
const support = @import("support.zig");
const testing = std.testing;

const loop_options: io.Options = .{
    .backend = support.backend,
    .operations = 8,
    .resources = 1,
    .events = 4,
    .inbox = 4,
    .executor = .{ .threads = 2 },
};

test "stream and all group share consumed file transfers without advancing twice" {
    const initial = "prefix";
    const payload = "|next";
    const expected = initial ++ payload ++ payload;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    try directory.dir.writeFile(.{ .sub_path = "coordination.bin", .data = initial });
    const root = try directory.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(root);
    const path = try std.fs.path.join(testing.allocator, &.{ root, "coordination.bin" });
    defer testing.allocator.free(path);
    var read_buffer: [initial.len + 8]u8 = undefined;
    var persisted_buffer: [expected.len]u8 = undefined;
    var group_entries: [1]io.GroupEntry = undefined;
    var bindings: [2]io.Dispatcher.Entry = undefined;
    var loop: io.Loop = undefined;
    try support.init(&loop, loop_options);
    defer support.deinit(&loop);

    const file = try openFile(&loop, path);
    var stream = io.Stream.file(&loop, file.handle, 0);
    const read_id = try stream.readExact(&read_buffer, .{ .tag = 2 });
    var group = try io.Group.all(&loop, &group_entries, &.{read_id});
    var dispatcher = try io.Dispatcher.init(&loop, &bindings);
    defer dispatcher.deinit() catch @panic("dispatcher cleanup failed");
    const stream_subscription = try dispatcher.bind(&stream);
    defer dispatcher.unbind(stream_subscription) catch @panic("stream unbind failed");
    const group_subscription = try dispatcher.bind(&group);
    defer dispatcher.unbind(group_subscription) catch @panic("group unbind failed");

    const read = try support.one(&loop);
    try testing.expectEqualDeep(@as(?io.OpId, read_id), read.id);
    try testing.expect(read.kind == .read and read.status == .eof);
    try read.requireBytes(initial.len);
    try testing.expectError(error.UnexpectedEof, read.requireBytes(read_buffer.len));
    try testing.expectEqualStrings(initial, read_buffer[0..read.bytes]);

    // Synthetic mismatches exercise only the adapter, never Loop retirement.
    var wrong_generation = read;
    wrong_generation.id = .{ .index = read_id.index, .generation = read_id.generation ^ 1 };
    try testing.expect(!stream.complete(wrong_generation));
    try testing.expectEqual(@as(u64, 0), stream.cursor);
    try testing.expectError(error.DirectionBusy, stream.readExact(&read_buffer, .{}));
    var wrong_handle = read;
    wrong_handle.handle.index ^= 1;
    try testing.expect(!stream.complete(wrong_handle));
    try testing.expectEqual(@as(u64, 0), stream.cursor);
    try testing.expectError(error.DirectionBusy, stream.writeAll(payload, .{}));
    try dispatchTransfer(&dispatcher, &stream, &group, read, initial.len);

    // Reuse the stable, settled Group state while exercising write-direction reuse.
    for (0..2) |index| {
        const write_id = try stream.writeAll(payload, .{ .tag = 3 + index });
        group = try io.Group.all(&loop, &group_entries, &.{write_id});
        const written = try support.one(&loop);
        try testing.expectEqualDeep(@as(?io.OpId, write_id), written.id);
        try testing.expect(written.kind == .write and written.status == .ok);
        try written.requireBytes(payload.len);
        const cursor = initial.len + (index + 1) * payload.len;
        try dispatchTransfer(&dispatcher, &stream, &group, written, @intCast(cursor));
    }

    const next_id = try stream.readExact(&read_buffer, .{ .tag = 5 });
    group = try io.Group.all(&loop, &group_entries, &.{next_id});
    const eof = try support.one(&loop);
    try testing.expectEqualDeep(@as(?io.OpId, next_id), eof.id);
    try testing.expect(eof.kind == .read and eof.status == .eof);
    try eof.requireBytes(0);
    try dispatchTransfer(&dispatcher, &stream, &group, eof, expected.len);

    try file.close(.{ .mode = .drain, .tag = 6 });
    const closed = try support.one(&loop);
    try testing.expect(closed.kind == .close and closed.status == .ok);
    try testing.expectEqualDeep(file.handle, closed.handle);
    try closed.check();
    const persisted = try directory.dir.readFile("coordination.bin", &persisted_buffer);
    try testing.expectEqualStrings(expected, persisted);
}

test "race readiness keeps its canceled loser borrowed until settled" {
    var entries: [2]io.GroupEntry = undefined;
    var output: [2]io.Completion = undefined;
    var loop: io.Loop = undefined;
    try support.init(&loop, loop_options);
    defer support.deinit(&loop);

    const winner_id = try loop.sleepUntil(loop.now(), 11);
    const loser_id = try loop.sleepUntil(loop.now() + support.timeout_ns * 10, 12);
    var group = try io.Group.race(&loop, &entries, &.{ winner_id, loser_id });
    const winner = try support.one(&loop);
    try testing.expectEqualDeep(@as(?io.OpId, winner_id), winner.id);
    try testing.expect(winner.kind == .timer and winner.status == .ok);
    try testing.expect(group.complete(winner));
    try testing.expect(group.ready());
    try testing.expect(!group.settled());
    try group.check();
    try testing.expectEqual(@as(?usize, 0), group.winner);
    try testing.expect(entries[1].result == null);
    try testing.expectError(error.Busy, group.reset(.all));

    try group.cancelRemaining();
    const deadline = loop.now() + support.timeout_ns;
    while (!group.settled()) {
        if (loop.now() >= deadline) {
            return error.CompletionTimeout;
        }
        const count = try loop.poll(&output, .{ .until = deadline });
        for (output[0..count]) |completion| {
            try testing.expect(group.complete(completion));
        }
    }
    const loser = entries[1].result.?;
    try testing.expectEqualDeep(@as(?io.OpId, loser_id), loser.id);
    try testing.expect(loser.kind == .timer and loser.status == .canceled);
    try testing.expectError(error.Canceled, loser.check());
    try testing.expectEqualDeep(winner, entries[0].result.?);
    try testing.expect(group.ready());
    try group.check();
    try group.reset(.all);
    try testing.expectEqual(@as(usize, 0), group.count);
    try testing.expect(!group.ready());
    try testing.expect(!group.settled());
}

test "dispatcher poll preserves receiver failures and unmatched timers in input order" {
    const unmatched_tag = 23;
    var output: [3]io.Completion = undefined;
    var bindings: [2]io.Dispatcher.Entry = undefined;
    var failing: FailingReceiver = .{ .unmatched_tag = unmatched_tag };
    var observer: TimerObserver = .{ .unmatched_tag = unmatched_tag };
    var loop: io.Loop = undefined;
    try support.init(&loop, loop_options);
    defer support.deinit(&loop);
    var dispatcher = try io.Dispatcher.init(&loop, &bindings);
    defer dispatcher.deinit() catch @panic("dispatcher cleanup failed");
    const failing_subscription = try dispatcher.bind(&failing);
    defer dispatcher.unbind(failing_subscription) catch @panic("failing receiver unbind failed");
    const observer_subscription = try dispatcher.bind(&observer);
    defer dispatcher.unbind(observer_subscription) catch @panic("observer unbind failed");

    const first_id = try loop.sleepUntil(loop.now(), 21);
    const second_id = try loop.sleepUntil(loop.now(), 22);
    const unmatched_id = try loop.sleepUntil(loop.now(), unmatched_tag);
    // Queue without consuming so one public dispatcher poll sees the whole batch.
    try waitQueued(&loop, output.len);
    const batch = try dispatcher.poll(&output, .none);
    try testing.expectEqual(@as(usize, 3), batch.received);
    try testing.expectEqual(@as(usize, 0), batch.handled);
    try testing.expectEqual(@as(usize, 2), batch.failures);
    try testing.expectEqual(@as(usize, 3), batch.unhandled.len);
    try testing.expectError(error.NativeFailure, batch.check());
    try testing.expectEqual(@as(usize, 2), failing.calls);
    try testing.expectEqual(@as(usize, 3), observer.count);
    try testing.expectEqual(@as(usize, 2), observer.matched);

    var first_failed: ?io.Completion = null;
    var unmatched_count: usize = 0;
    for (batch.unhandled, observer.tags[0..observer.count]) |completion, tag| {
        try testing.expectEqual(tag, completion.tag);
        try testing.expect(completion.kind == .timer and completion.status == .ok);
        try completion.check();
        const expected_id = switch (tag) {
            21 => first_id,
            22 => second_id,
            unmatched_tag => unmatched_id,
            else => return error.UnexpectedCompletion,
        };
        try testing.expectEqualDeep(@as(?io.OpId, expected_id), completion.id);
        if (tag == unmatched_tag) {
            unmatched_count += 1;
        } else if (first_failed == null) {
            first_failed = completion;
        }
    }
    try testing.expectEqual(@as(usize, 1), unmatched_count);
    const failure = batch.first_failure.?;
    try testing.expectEqual(error.NativeFailure, failure.cause);
    try testing.expectEqualDeep(failing_subscription, failure.subscription);
    try testing.expectEqualDeep(first_failed.?, failure.completion);
}

test "dispatcher rejects duplicate state stale subscriptions and recursive dispatch" {
    var bindings: [1]io.Dispatcher.Entry = undefined;
    var loop: io.Loop = undefined;
    try support.init(&loop, loop_options);
    defer support.deinit(&loop);
    var dispatcher = try io.Dispatcher.init(&loop, &bindings);
    var initialized = true;
    defer {
        if (initialized) {
            dispatcher.deinit() catch @panic("dispatcher cleanup failed");
        }
    }
    var subscription: ?io.Dispatcher.Subscription = null;
    defer {
        if (subscription) |bound| {
            dispatcher.unbind(bound) catch @panic("recursive receiver unbind failed");
        }
    }
    var receiver: RecursiveReceiver = .{ .dispatcher = &dispatcher };
    const old = try dispatcher.bind(&receiver);
    subscription = old;
    try testing.expectError(error.Busy, dispatcher.bind(&receiver));
    try dispatcher.unbind(old);
    subscription = null;
    const current = try dispatcher.bind(&receiver);
    subscription = current;
    try testing.expectEqual(old.index, current.index);
    try testing.expect(old.generation != current.generation);
    try testing.expectError(error.InvalidState, dispatcher.unbind(old));

    const id = try loop.sleepUntil(loop.now(), 31);
    const completion = try support.one(&loop);
    try testing.expectEqualDeep(@as(?io.OpId, id), completion.id);
    try testing.expect(completion.kind == .timer and completion.status == .ok);
    try completion.check();
    const result = try dispatcher.dispatch(completion);
    try testing.expect(result.matched);
    try testing.expectEqual(@as(usize, 0), result.failures);
    try testing.expect(result.first_failure == null);
    try testing.expectEqual(@as(usize, 1), receiver.calls);
    try testing.expectEqual(@as(?io.Error, error.Busy), receiver.recursive_error);
    try testing.expect(!receiver.recursive_succeeded);

    try dispatcher.unbind(current);
    subscription = null;
    try dispatcher.deinit();
    initialized = false;
}

fn openFile(loop: *io.Loop, path: []const u8) !io.File {
    const id = try loop.openFileAsync(path, .{ .access = .read_write }, .{ .tag = 1 });
    const opened = try support.one(loop);
    try testing.expectEqualDeep(@as(?io.OpId, id), opened.id);
    try testing.expect(opened.kind == .open and opened.status == .ok);
    try opened.check();
    try testing.expect(opened.opened != null);
    return .{ .loop = loop, .handle = opened.opened.? };
}

fn dispatchTransfer(
    dispatcher: *io.Dispatcher,
    stream: *io.Stream,
    group: *io.Group,
    completion: io.Completion,
    expected_cursor: u64,
) !void {
    try testing.expect(!group.ready() and !group.settled());
    const previous_cursor = expected_cursor - @as(u64, @intCast(completion.bytes));
    try testing.expectEqual(previous_cursor, stream.cursor);
    const result = try dispatcher.dispatch(completion);
    try testing.expect(result.matched);
    try testing.expectEqual(@as(usize, 0), result.failures);
    try testing.expect(result.first_failure == null);
    try testing.expect(group.ready() and group.settled());
    try group.check();
    try testing.expectEqualDeep(completion, group.storage[0].result.?);
    try testing.expectEqual(expected_cursor, stream.cursor);
    try testing.expect(!stream.complete(completion));
    try testing.expectEqual(expected_cursor, stream.cursor);
}

fn waitQueued(loop: *io.Loop, count: usize) !void {
    const deadline = loop.now() + support.timeout_ns;
    while (loop.stats().completions_queued < count) {
        if (loop.now() >= deadline) {
            return error.CompletionTimeout;
        }
        _ = try loop.poll(&.{}, .{ .until = deadline });
    }
}

const FailingReceiver = struct {
    unmatched_tag: usize,
    calls: usize = 0,

    pub fn complete(self: *FailingReceiver, completion: io.Completion) io.Error!bool {
        if (completion.kind != .timer or completion.tag == self.unmatched_tag) {
            return false;
        }
        self.calls += 1;
        return error.NativeFailure;
    }
};

const TimerObserver = struct {
    unmatched_tag: usize,
    tags: [3]usize = undefined,
    count: usize = 0,
    matched: usize = 0,

    pub fn complete(self: *TimerObserver, completion: io.Completion) io.Error!bool {
        if (completion.kind != .timer) {
            return false;
        }
        if (self.count == self.tags.len) {
            return error.Capacity;
        }
        self.tags[self.count] = completion.tag;
        self.count += 1;
        if (completion.tag == self.unmatched_tag) {
            return false;
        }
        self.matched += 1;
        return true;
    }
};

const RecursiveReceiver = struct {
    dispatcher: *io.Dispatcher,
    calls: usize = 0,
    inside: bool = false,
    recursive_error: ?io.Error = null,
    recursive_succeeded: bool = false,

    pub fn complete(self: *RecursiveReceiver, completion: io.Completion) io.Error!bool {
        self.calls += 1;
        if (self.inside) {
            return true;
        }
        self.inside = true;
        defer self.inside = false;
        if (self.dispatcher.dispatch(completion)) |_| {
            self.recursive_succeeded = true;
        } else |err| {
            self.recursive_error = err;
        }
        return true;
    }
};
