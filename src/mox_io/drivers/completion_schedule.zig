//! Fair collection from two completion sources without owning their events.

const c = @import("../core/protocol.zig");

const Schedule = @This();

worker_first: bool = true,

/// Sources expose harvestWorkers and harvestCompleted; both return at most
/// output.len events. Empty output leaves source state and priority unchanged.
pub fn harvest(self: *Schedule, sources: anytype, output: []c.Event) usize {
    if (output.len == 0) {
        return 0;
    }
    const worker_first = self.worker_first;
    self.worker_first = !worker_first;
    const count = if (worker_first)
        sources.harvestWorkers(output)
    else
        sources.harvestCompleted(output);
    if (count == output.len) {
        return count;
    }
    return count + if (worker_first)
        sources.harvestCompleted(output[count..])
    else
        sources.harvestWorkers(output[count..]);
}

const TestSources = struct {
    workers: []const c.Event = &.{},
    completed: []const c.Event = &.{},

    fn drain(events: *[]const c.Event, output: []c.Event) usize {
        const count = @min(events.len, output.len);
        @memcpy(output[0..count], events.*[0..count]);
        events.* = events.*[count..];
        return count;
    }

    pub fn harvestWorkers(self: *TestSources, output: []c.Event) usize {
        return drain(&self.workers, output);
    }

    pub fn harvestCompleted(self: *TestSources, output: []c.Event) usize {
        return drain(&self.completed, output);
    }
};

test "single output slots alternate continuously ready completion sources" {
    const testing = @import("std").testing;
    const worker: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .bytes = 7 };
    const completed: c.Event = .{ .id = .{ .index = 2, .generation = 1 }, .bytes = 9 };
    var sources: TestSources = .{
        .workers = &.{ worker, worker, worker, worker },
        .completed = &.{ completed, completed, completed, completed },
    };
    var schedule: Schedule = .{};
    var output: [4]c.Event = undefined;
    var counts: [4]usize = undefined;

    counts[0] = schedule.harvest(&sources, output[0..1]);
    counts[1] = schedule.harvest(&sources, output[1..2]);
    counts[2] = schedule.harvest(&sources, output[2..3]);
    counts[3] = schedule.harvest(&sources, output[3..4]);

    try testing.expectEqualSlices(usize, &.{ 1, 1, 1, 1 }, &counts);
    try testing.expectEqualDeep([_]c.Event{ worker, completed, worker, completed }, output);
}

test "an empty preferred source falls back to the other completion source" {
    const testing = @import("std").testing;
    const worker: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .bytes = 7 };
    const completed: c.Event = .{ .id = .{ .index = 2, .generation = 1 }, .bytes = 9 };
    var sources: TestSources = .{ .completed = &.{completed} };
    var schedule: Schedule = .{};
    var output: [2]c.Event = undefined;
    var counts: [2]usize = undefined;

    counts[0] = schedule.harvest(&sources, output[0..1]);
    sources.workers = &.{worker};
    counts[1] = schedule.harvest(&sources, output[1..2]);

    try testing.expectEqualSlices(usize, &.{ 1, 1 }, &counts);
    try testing.expectEqualDeep([_]c.Event{ completed, worker }, output);
}

test "nested completion groups make progress with one output slot" {
    const testing = @import("std").testing;
    const Sources = struct {
        workers: []const c.Event,
        group: TestSources,
        schedule: Schedule = .{},

        pub fn harvestWorkers(self: *@This(), output: []c.Event) usize {
            return TestSources.drain(&self.workers, output);
        }

        pub fn harvestCompleted(self: *@This(), output: []c.Event) usize {
            return self.schedule.harvest(&self.group, output);
        }
    };
    const worker: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .bytes = 7 };
    const native: c.Event = .{ .id = .{ .index = 2, .generation = 1 }, .bytes = 8 };
    const immediate: c.Event = .{ .id = .{ .index = 3, .generation = 1 }, .bytes = 9 };
    var sources: Sources = .{
        .workers = &.{ worker, worker, worker, worker },
        .group = .{
            .workers = &.{ native, native },
            .completed = &.{ immediate, immediate },
        },
    };
    var schedule: Schedule = .{};
    var output: [4]c.Event = undefined;
    var counts: [4]usize = undefined;

    counts[0] = schedule.harvest(&sources, output[0..1]);
    counts[1] = schedule.harvest(&sources, output[1..2]);
    counts[2] = schedule.harvest(&sources, output[2..3]);
    counts[3] = schedule.harvest(&sources, output[3..4]);

    try testing.expectEqualSlices(usize, &.{ 1, 1, 1, 1 }, &counts);
    try testing.expectEqualDeep([_]c.Event{ worker, native, worker, immediate }, output);
}

test "empty output preserves completion sources and the next priority" {
    const testing = @import("std").testing;
    const worker: c.Event = .{ .id = .{ .index = 1, .generation = 1 }, .bytes = 7 };
    const completed: c.Event = .{ .id = .{ .index = 2, .generation = 1 }, .bytes = 9 };
    var sources: TestSources = .{ .workers = &.{worker}, .completed = &.{completed} };
    var schedule: Schedule = .{};
    var output: [2]c.Event = undefined;

    try testing.expectEqual(@as(usize, 0), schedule.harvest(&sources, output[0..0]));
    try testing.expectEqualDeep(@as([]const c.Event, &.{worker}), sources.workers);
    try testing.expectEqualDeep(@as([]const c.Event, &.{completed}), sources.completed);
    try testing.expectEqualDeep(@as(Schedule, .{}), schedule);
    try testing.expectEqual(@as(usize, 1), schedule.harvest(&sources, output[0..1]));
    try testing.expectEqual(@as(usize, 1), schedule.harvest(&sources, output[1..2]));
    try testing.expectEqualDeep([_]c.Event{ worker, completed }, output);
}
