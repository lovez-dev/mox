//! Request-scoped observations with bounded, callback-scoped paths.

const std = @import("std");
const log_writer = @import("../log_writer.zig");
const diagnostics = @import("../diagnostics.zig");
const config_types = @import("config.zig");
const metrics = @import("metrics.zig");

pub const Observation = struct {
    active: bool = false,
    id: u64 = 0,
    started_ms: u64 = 0,
    method: []const u8 = "",
    path: [256]u8 = undefined,
    path_len: usize = 0,
    path_truncated: bool = false,
    status: u16 = 0,
    error_name: ?[]const u8 = null,
    collector: ?*metrics.Collector = null,

    pub fn start(self: *Observation, now: u64, collector: ?*metrics.Collector) void {
        if (self.active) {
            return;
        }
        self.* = .{
            .active = true,
            .id = if (collector) |counters| counters.requestStarted() else 0,
            .started_ms = now,
            .collector = collector,
        };
    }

    pub fn identify(self: *Observation, method: std.http.Method, path: []const u8) void {
        if (!self.active) return;
        self.method = @tagName(method);
        self.path_len = @min(path.len, self.path.len);
        @memcpy(self.path[0..self.path_len], path[0..self.path_len]);
        self.path_truncated = path.len > self.path.len;
    }

    pub fn finish(self: *Observation, now: u64, completed: bool) ?config_types.RequestEvent {
        if (!self.active) {
            return null;
        }
        self.active = false;
        const event: config_types.RequestEvent = .{
            .request_id = self.id,
            .method = self.method,
            .path = self.path[0..self.path_len],
            .path_truncated = self.path_truncated,
            .status = self.status,
            .duration_ms = now -| self.started_ms,
            .completed = completed,
            .error_name = self.error_name orelse if (completed) null else "Interrupted",
        };
        if (self.collector) |collector| {
            collector.requestFinished(event);
        }
        return event;
    }
};

/// Optional Config.on_request_complete sink. JSON escaping prevents log injection.
/// No headers, query strings, or bodies are logged. stdout output is synchronous.
pub fn jsonAccessLog(event: config_types.RequestEvent) void {
    var buffer: [4097]u8 = undefined;
    var output = std.Io.Writer.fixed(buffer[0..4096]);
    writeAccessLog(&output, event) catch |err| {
        diagnostics.emit(.{ .event = .http_log_failed, .error_name = @errorName(err) });
        return;
    };
    log_writer.writeLine(&buffer, output.end) catch |err| {
        diagnostics.emit(.{ .event = .http_log_failed, .error_name = @errorName(err) });
    };
}

fn writeAccessLog(writer: *std.Io.Writer, event: config_types.RequestEvent) !void {
    var time: [24]u8 = undefined;
    try log_writer.json(.{
        .time = diagnostics.formatTime(&time, @import("iobolt").time.wallTimeMs()),
        .msg = if (event.completed) "HTTP request completed" else "HTTP request interrupted",
        .@"error" = if (event.error_name) |name| .{ .code = name, .message = name } else null,
        .level = if (!event.completed or event.error_name != null or event.status >= 500)
            "error"
        else
            "info",
        .event = "http_request",
        .request_id = event.request_id,
        .method = event.method,
        .path = event.path,
        .path_truncated = event.path_truncated,
        .status = event.status,
        .duration_ms = event.duration_ms,
        .completed = event.completed,
        .error_name = event.error_name,
    }, .{ .emit_null_optional_fields = true }, writer);
}

test "inactive observations do not identify requests or emit events" {
    var obs: Observation = .{ .path = @splat('x') };
    obs.identify(.POST, "/disabled");
    try std.testing.expectEqualStrings("", obs.method);
    try std.testing.expectEqual(@as(usize, 0), obs.path_len);
    try std.testing.expectEqual(@as(u8, 'x'), obs.path[0]);
    try std.testing.expectEqual(null, obs.finish(100, true));
    try std.testing.expectEqual(null, obs.finish(101, false));

    // Deadline-only observations remain active even without a metrics collector.
    obs.start(102, null);
    obs.identify(.GET, "/enabled");
    const event = obs.finish(103, true).?;
    try std.testing.expectEqualStrings("GET", event.method);
    try std.testing.expectEqualStrings("/enabled", event.path);
    try std.testing.expectEqual(@as(u64, 1), event.duration_ms);
}

test "observation owns path and finishes once" {
    var collector: metrics.Collector = .{};
    const before = metrics.getMetrics(&collector);
    var obs: Observation = .{};
    obs.start(10, &collector);
    var path: [300]u8 = @splat('x');
    obs.identify(.POST, &path);
    path[0] = 'y';
    obs.status = 503;
    const event = obs.finish(35, true).?;
    try std.testing.expectEqual(@as(u64, 25), event.duration_ms);
    try std.testing.expect(event.path_truncated);
    try std.testing.expectEqual(@as(u8, 'x'), event.path[0]);
    try std.testing.expectEqual(null, obs.finish(40, false));
    obs.start(40, &collector);
    const interrupted = obs.finish(50, false).?;
    try std.testing.expectEqualStrings("Interrupted", interrupted.error_name.?);
    const after = metrics.getMetrics(&collector);
    try std.testing.expectEqual(before.active_requests, after.active_requests);
    try std.testing.expectEqual(before.completed_requests + 1, after.completed_requests);
    try std.testing.expectEqual(before.aborted_requests + 1, after.aborted_requests);
    try std.testing.expectEqual(before.responses_5xx + 1, after.responses_5xx);
    try std.testing.expectEqual(before.duration_ms_sum + 35, after.duration_ms_sum);
}

test "metrics can be disabled without suppressing lifecycle events" {
    var collector: metrics.Collector = .{};
    const before = metrics.getMetrics(&collector);
    var obs: Observation = .{};
    obs.start(100, null);
    obs.identify(.GET, "/plain");
    obs.status = 200;
    const event = obs.finish(101, true).?;
    try std.testing.expectEqual(@as(u64, 0), event.request_id);
    try std.testing.expectEqualStrings("/plain", event.path);
    const after = metrics.getMetrics(&collector);
    try std.testing.expectEqual(before.total_requests, after.total_requests);
    try std.testing.expectEqual(before.completed_requests, after.completed_requests);
}

test "access logs include structured metadata and preserve escaped request fields" {
    const event: config_types.RequestEvent = .{
        .request_id = 42,
        .method = "GET",
        .path = "/quoted\"\n",
        .path_truncated = false,
        .status = 200,
        .duration_ms = 7,
        .completed = true,
        .error_name = null,
    };
    var buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try writeAccessLog(&output, event);

    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        output.buffered(),
        .{},
    );
    defer parsed.deinit();
    const fields = parsed.value.object;
    try std.testing.expect(fields.get("time").?.string.len == 24);
    try std.testing.expectEqualStrings("info", fields.get("level").?.string);
    try std.testing.expectEqualStrings("http_request", fields.get("event").?.string);
    try std.testing.expectEqual(@as(i64, 42), fields.get("request_id").?.integer);
    try std.testing.expectEqualStrings(event.path, fields.get("path").?.string);
    try std.testing.expectEqual(@as(i64, 200), fields.get("status").?.integer);
    try std.testing.expectEqual(@as(i64, 7), fields.get("duration_ms").?.integer);
    try std.testing.expect(fields.get("completed").?.bool);
    try std.testing.expect(fields.get("error_name").? == .null);
}

test "access log failures carry severity and short writers return an error" {
    const event: config_types.RequestEvent = .{
        .request_id = 43,
        .method = "POST",
        .path = "/failed",
        .path_truncated = false,
        .status = 503,
        .duration_ms = 11,
        .completed = false,
        .error_name = "Interrupted",
    };
    var buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try writeAccessLog(&output, event);

    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        output.buffered(),
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("error", parsed.value.object.get("level").?.string);
    try std.testing.expectEqualStrings(
        "Interrupted",
        parsed.value.object.get("error_name").?.string,
    );

    var short_buffer: [8]u8 = undefined;
    var short_output = std.Io.Writer.fixed(&short_buffer);
    try std.testing.expectError(error.NoSpaceLeft, writeAccessLog(&short_output, event));
}
