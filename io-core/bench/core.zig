const std = @import("std");
const mox = @import("mox");

const Timestamp = std.Io.Clock.Timestamp;
const iterations: usize = 250_000;
const repetitions: usize = 10;
const warmup_iterations: usize = 10_000;

pub fn main() !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const builtin = @import("builtin");

    std.debug.print(
        "# os={s},arch={s},optimize={s},iterations={d},repetitions={d},warmup={d}\n",
        .{
            @tagName(builtin.os.tag),
            @tagName(builtin.cpu.arch),
            @tagName(builtin.mode),
            iterations,
            repetitions,
            warmup_iterations,
        },
    );
    std.debug.print("workload,repetition,pairs,pairs_per_second,checksum\n", .{});

    try benchmarkBufferPool(io);
    try benchmarkDeadlineQueue(io);
}

fn benchmarkBufferPool(io: std.Io) !void {
    var pool = try mox.BufferPool.init(std.heap.page_allocator, .{
        .buffer_size = 64,
        .capacity = 1,
    });
    defer pool.deinit();

    var warmup_checksum: u64 = 0;
    try runBufferPool(&pool, warmup_iterations, &warmup_checksum);
    std.debug.print("# buffer_warmup_checksum={d}\n", .{warmup_checksum});

    for (0..repetitions) |repetition| {
        var checksum: u64 = 0;
        const start = Timestamp.now(io, .awake);
        try runBufferPool(&pool, iterations, &checksum);
        const finish = Timestamp.now(io, .awake);
        const rate = try pairsPerSecond(start, finish, iterations);
        std.debug.print("buffer_acquire_release,{d},{d},{d:.3},{d}\n", .{
            repetition + 1,
            iterations,
            rate,
            checksum,
        });
    }
}

fn runBufferPool(pool: *mox.BufferPool, count: usize, checksum: *u64) !void {
    for (0..count) |index| try benchmarkBufferPair(pool, index, checksum);
}

noinline fn benchmarkBufferPair(pool: *mox.BufferPool, index: usize, checksum: *u64) !void {
    const lease = try pool.acquire(64);
    lease.bytes[0] = @truncate(index);
    checksum.* +%= lease.bytes[0];
    try pool.release(lease);
    std.mem.doNotOptimizeAway(pool.slots[0]);
}

fn benchmarkDeadlineQueue(io: std.Io) !void {
    var queue = try mox.DeadlineQueue.init(std.heap.page_allocator, 1);
    defer queue.deinit();

    var warmup_checksum: u64 = 0;
    try runDeadlineQueue(&queue, warmup_iterations, &warmup_checksum);
    std.debug.print("# timer_warmup_checksum={d}\n", .{warmup_checksum});

    for (0..repetitions) |repetition| {
        var checksum: u64 = 0;
        const start = Timestamp.now(io, .awake);
        try runDeadlineQueue(&queue, iterations, &checksum);
        const finish = Timestamp.now(io, .awake);
        const rate = try pairsPerSecond(start, finish, iterations);
        std.debug.print("timer_schedule_cancel,{d},{d},{d:.3},{d}\n", .{
            repetition + 1,
            iterations,
            rate,
            checksum,
        });
    }
}

fn runDeadlineQueue(queue: *mox.DeadlineQueue, count: usize, checksum: *u64) !void {
    for (0..count) |index| try benchmarkTimerPair(queue, index, checksum);
}

noinline fn benchmarkTimerPair(queue: *mox.DeadlineQueue, index: usize, checksum: *u64) !void {
    const value: u64 = @intCast(index);
    const id = try queue.schedule(value, value);
    if (!queue.cancel(id)) return error.TimerCancellationFailed;
    checksum.* +%= id.generation;
    std.mem.doNotOptimizeAway(queue.slots[0]);
    std.mem.doNotOptimizeAway(queue.heap[0]);
}

fn pairsPerSecond(start: Timestamp, finish: Timestamp, count: usize) error{ClockDidNotAdvance}!f64 {
    const elapsed_ns = start.durationTo(finish).raw.nanoseconds;
    if (elapsed_ns <= 0) return error.ClockDidNotAdvance;

    const elapsed_seconds = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    return @as(f64, @floatFromInt(count)) / elapsed_seconds;
}
