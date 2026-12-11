//! Caller-owned atomic request counters, duration buckets, and JSON snapshots.

const std = @import("std");
const context_types = @import("../context.zig");
const response_types = @import("../response.zig");
const config_types = @import("config.zig");

const Counter = std.atomic.Value(u64);
pub const duration_bounds_ms = [_]u64{ 1, 5, 10, 50, 100, 500, 1000, 5000 };

/// Caller-owned counters. Initialize with .{} and keep the instance at a stable
/// address until every server borrowing it has stopped. No allocation or deinit
/// is required. Servers may share an instance; all updates and reads are atomic.
/// Do not reset or copy an instance while any server or reader still uses it.
pub const Collector = struct {
    total_requests: Counter = .init(0),
    total_errors: Counter = .init(0),
    active_conns: Counter = .init(0),
    active_requests: Counter = .init(0),
    completed_requests: Counter = .init(0),
    aborted_requests: Counter = .init(0),
    duration_ms_sum: Counter = .init(0),
    response_classes: [5]Counter = .{ .init(0), .init(0), .init(0), .init(0), .init(0) },
    duration_buckets: [8]Counter = .{
        .init(0), .init(0), .init(0), .init(0),
        .init(0), .init(0), .init(0), .init(0),
    },

    /// Begin one request; pair exactly once with requestFinished.
    pub fn requestStarted(self: *Collector) u64 {
        _ = self.active_requests.fetchAdd(1, .monotonic);
        return self.total_requests.fetchAdd(1, .monotonic) +% 1;
    }

    /// Finish one started request. Event slices are borrowed only during this call.
    pub fn requestFinished(self: *Collector, event: config_types.RequestEvent) void {
        _ = self.active_requests.fetchSub(1, .monotonic);
        const ended = if (event.completed) &self.completed_requests else &self.aborted_requests;
        _ = ended.fetchAdd(1, .monotonic);
        if (event.status >= 100 and event.status < 600) {
            _ = self.response_classes[event.status / 100 - 1].fetchAdd(1, .monotonic);
        }
        _ = self.duration_ms_sum.fetchAdd(event.duration_ms, .monotonic);
        for (duration_bounds_ms, &self.duration_buckets) |bound, *counter| {
            if (event.duration_ms <= bound) {
                _ = counter.fetchAdd(1, .monotonic);
            }
        }
    }

    /// Record one handler failure independently of its final response status.
    pub fn requestFailed(self: *Collector) void {
        _ = self.total_errors.fetchAdd(1, .monotonic);
    }

    /// Register an accepted connection; pair exactly once with connectionClosed.
    pub fn connectionOpened(self: *Collector) void {
        _ = self.active_conns.fetchAdd(1, .monotonic);
    }

    /// Release one previously registered connection after its resources retire.
    pub fn connectionClosed(self: *Collector) void {
        _ = self.active_conns.fetchSub(1, .monotonic);
    }
};

/// Owned snapshot with no borrowed slices. Fields are read independently and
/// therefore do not form a transactional view during concurrent updates.
pub const Metrics = struct {
    total_requests: u64,
    total_errors: u64,
    active_conns: u64,
    active_requests: u64,
    completed_requests: u64,
    aborted_requests: u64,
    responses_1xx: u64,
    responses_2xx: u64,
    responses_3xx: u64,
    responses_4xx: u64,
    responses_5xx: u64,
    duration_ms_sum: u64,
    duration_bounds_ms: [8]u64,
    duration_buckets: [8]u64,
};

/// Read counters without allocation. The caller must keep collector alive during
/// this call; reading concurrently with server updates is supported.
pub fn getMetrics(collector: *const Collector) Metrics {
    var buckets: [8]u64 = undefined;
    for (&buckets, &collector.duration_buckets) |*out, *counter| {
        out.* = counter.load(.monotonic);
    }
    return .{
        .total_requests = collector.total_requests.load(.monotonic),
        .total_errors = collector.total_errors.load(.monotonic),
        .active_conns = collector.active_conns.load(.monotonic),
        .active_requests = collector.active_requests.load(.monotonic),
        .completed_requests = collector.completed_requests.load(.monotonic),
        .aborted_requests = collector.aborted_requests.load(.monotonic),
        .responses_1xx = collector.response_classes[0].load(.monotonic),
        .responses_2xx = collector.response_classes[1].load(.monotonic),
        .responses_3xx = collector.response_classes[2].load(.monotonic),
        .responses_4xx = collector.response_classes[3].load(.monotonic),
        .responses_5xx = collector.response_classes[4].load(.monotonic),
        .duration_ms_sum = collector.duration_ms_sum.load(.monotonic),
        .duration_bounds_ms = duration_bounds_ms,
        .duration_buckets = buckets,
    };
}

/// JSON endpoint for Config.metrics; its own request is included in active_requests.
/// Returns 503 when metrics are disabled. Output belongs to the request arena.
pub fn metricsHandler(ctx: *context_types.Context) std.mem.Allocator.Error!response_types.Response {
    const collector = ctx.metrics orelse return .{
        .status = .service_unavailable,
        .body = "metrics disabled\n",
    };
    const body = try std.json.Stringify.valueAlloc(ctx.gpa, getMetrics(collector), .{});
    return .{ .body = body, .content_type = "application/json" };
}

test "collectors isolate counters and account for interrupted requests" {
    var first: Collector = .{};
    var second: Collector = .{};
    first.connectionOpened();
    const request_id = first.requestStarted();
    first.requestFailed();
    const active = getMetrics(&first);
    try std.testing.expectEqual(@as(u64, 1), active.active_conns);
    try std.testing.expectEqual(@as(u64, 1), active.active_requests);
    try std.testing.expectEqual(@as(u64, 0), getMetrics(&second).total_requests);
    try std.testing.expectEqual(@as(u64, 1), second.requestStarted());
    first.requestFinished(.{
        .request_id = request_id,
        .method = "GET",
        .path = "/cancelled",
        .path_truncated = false,
        .status = 503,
        .duration_ms = 25,
        .completed = false,
        .error_name = "Interrupted",
    });
    first.connectionClosed();
    const done = getMetrics(&first);
    try std.testing.expectEqual(@as(u64, 0), done.active_conns);
    try std.testing.expectEqual(@as(u64, 0), done.active_requests);
    try std.testing.expectEqual(@as(u64, 1), done.total_errors);
    try std.testing.expectEqual(@as(u64, 1), done.aborted_requests);
    try std.testing.expectEqual(@as(u64, 1), done.responses_5xx);
    try std.testing.expectEqual(@as(u64, 25), done.duration_ms_sum);
    try std.testing.expectEqual(@as(u64, 0), done.duration_buckets[2]);
    try std.testing.expectEqual(@as(u64, 1), done.duration_buckets[3]);
    try std.testing.expectEqual(@as(u64, 1), getMetrics(&second).active_requests);
}

test "shared collector accounts for concurrent request lifecycles" {
    const Thread = @import("mox_io").sync.Thread;
    const worker = struct {
        fn run(raw: *anyopaque) void {
            const collector: *Collector = @ptrCast(@alignCast(raw));
            for (0..512) |_| {
                collector.requestFinished(.{
                    .request_id = collector.requestStarted(),
                    .method = "GET",
                    .path = "/plain",
                    .path_truncated = false,
                    .status = 200,
                    .duration_ms = 1,
                    .completed = true,
                    .error_name = null,
                });
            }
        }
    };
    var collector: Collector = .{};
    {
        var threads: [4]Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |*thread| {
            thread.join();
        };
        for (&threads) |*thread| {
            try thread.start(worker.run, &collector);
            started += 1;
        }
        _ = getMetrics(&collector);
    }
    const snapshot = getMetrics(&collector);
    try std.testing.expectEqual(@as(u64, 2048), snapshot.total_requests);
    try std.testing.expectEqual(snapshot.total_requests, snapshot.completed_requests);
    try std.testing.expectEqual(snapshot.total_requests, snapshot.responses_2xx);
    try std.testing.expectEqual(@as(u64, 0), snapshot.active_requests);
}

test "metrics endpoint uses its request collector and handles disabled metrics" {
    const request: @import("../http.zig").Request = .{
        .method = .GET,
        .target = "/metrics",
        .path = "/metrics",
        .version = "HTTP/1.1",
        .head = "",
        .body = "",
        .keep_alive = false,
    };
    var params: context_types.Params = .{};
    var ctx: context_types.Context = .{
        .gpa = std.testing.allocator,
        .request = &request,
        .params = &params,
    };
    const disabled = try metricsHandler(&ctx);
    try std.testing.expectEqual(std.http.Status.service_unavailable, disabled.status);

    var collector: Collector = .{};
    collector.requestFailed();
    ctx.metrics = &collector;
    const response = try metricsHandler(&ctx);
    defer std.testing.allocator.free(response.body);
    try std.testing.expectEqual(std.http.Status.ok, response.status);
    try std.testing.expectEqualStrings("application/json", response.content_type);
    const parsed = try std.json.parseFromSlice(
        Metrics,
        std.testing.allocator,
        response.body,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 1), parsed.value.total_errors);
    try std.testing.expectEqual(@as(u64, 0), parsed.value.total_requests);
}
