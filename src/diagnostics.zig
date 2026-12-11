//! Bounded structured diagnostics for runtime and logging failures.

const std = @import("std");
const io = @import("mox_io");

pub const Phase = enum { running, cleanup };

pub const Event = struct {
    event: enum { io_poll_failed, tcp_nodelay_failed, http_log_failed, diagnostic_log_failed },
    error_name: []const u8,
    level: enum { warn, err } = .err,
    native: ?io.NativeError = null,
    phase: ?Phase = null,
    attempt: ?u32 = null,
    retry_delay_ms: ?u32 = null,
};

/// Borrow event slices only during invocation; callbacks may run concurrently across loops.
pub const Sink = *const fn (Event) void;

pub fn notify(sink: ?Sink, event: Event) void {
    if (sink) |callback| {
        callback(event);
    }
}

/// Optional synchronous stdout sink; event slices are borrowed only during this call.
/// Output failures cannot be reported through the same failing sink.
pub fn emit(event: Event) void {
    var buffer: [4096]u8 = undefined;
    var output = std.io.fixedBufferStream(&buffer);
    write(output.writer(), event) catch |err| {
        output.reset();
        write(output.writer(), .{
            .event = .diagnostic_log_failed,
            .error_name = @errorName(err),
        }) catch return;
    };
    writeLine(output.getWritten()) catch return;
}

/// Write one complete JSON line to stdout. Callers decide how to report sink failures.
pub fn writeLine(record: []const u8) !void {
    var buffer: [4097]u8 = undefined;
    if (record.len >= buffer.len) {
        return error.NoSpaceLeft;
    }
    @memcpy(buffer[0..record.len], record);
    buffer[record.len] = '\n';
    try std.io.getStdOut().writeAll(buffer[0 .. record.len + 1]);
}

/// Format UTC time into caller storage, clamping clock values outside 1970..9999.
pub fn formatTime(buffer: *[24]u8, milliseconds: i64) []const u8 {
    const value: u64 = @intCast(std.math.clamp(milliseconds, 0, 253402300799999));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = value / 1000 };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = epoch.getDaySeconds();
    return std.fmt.bufPrint(
        buffer,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z",
        .{
            year_day.year,
            month_day.month.numeric(),
            @as(u8, month_day.day_index) + 1,
            day.getHoursIntoDay(),
            day.getMinutesIntoHour(),
            day.getSecondsIntoMinute(),
            value % 1000,
        },
    ) catch unreachable; // The clamped year and fixed-width fields occupy exactly 24 bytes.
}

fn write(writer: anytype, event: Event) !void {
    const error_name = event.error_name[0..@min(event.error_name.len, 128)];
    var time: [24]u8 = undefined;
    try std.json.stringify(.{
        .time = formatTime(&time, std.time.milliTimestamp()),
        .level = if (event.level == .err) "error" else "warn",
        .event = @tagName(event.event),
        .msg = switch (event.event) {
            .io_poll_failed => "I/O polling failed",
            .tcp_nodelay_failed => "TCP_NODELAY could not be enabled",
            .http_log_failed => "HTTP log output failed",
            .diagnostic_log_failed => "Diagnostic log output failed",
        },
        .@"error" = .{ .code = error_name, .message = error_name },
        .error_name = error_name,
        .error_truncated = event.error_name.len > error_name.len,
        .native_domain = if (event.native) |native| @tagName(native.domain) else null,
        .native_code = if (event.native) |native| native.code else null,
        .phase = if (event.phase) |phase| @tagName(phase) else null,
        .attempt = event.attempt,
        .retry_delay_ms = event.retry_delay_ms,
    }, .{}, writer);
}

test "diagnostics retain native details and escape error text" {
    var buffer: [2048]u8 = undefined;
    var output = std.io.fixedBufferStream(&buffer);
    try write(output.writer(), .{
        .event = .io_poll_failed,
        .error_name = "native \"failure\"\n",
        .native = .{ .domain = .linux_errno, .code = 5 },
        .phase = .cleanup,
        .attempt = 2,
        .retry_delay_ms = 2,
    });

    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        output.getWritten(),
        .{},
    );
    defer parsed.deinit();
    const fields = parsed.value.object;
    try std.testing.expectEqual(@as(usize, 24), fields.get("time").?.string.len);
    try std.testing.expectEqualStrings("I/O polling failed", fields.get("msg").?.string);
    try std.testing.expectEqualStrings(
        "native \"failure\"\n",
        fields.get("error").?.object.get("code").?.string,
    );
    try std.testing.expectEqualStrings("error", fields.get("level").?.string);
    try std.testing.expectEqualStrings("io_poll_failed", fields.get("event").?.string);
    try std.testing.expectEqualStrings("native \"failure\"\n", fields.get("error_name").?.string);
    try std.testing.expectEqualStrings("linux_errno", fields.get("native_domain").?.string);
    try std.testing.expectEqual(@as(i64, 5), fields.get("native_code").?.integer);
    try std.testing.expectEqualStrings("cleanup", fields.get("phase").?.string);
    try std.testing.expectEqual(@as(i64, 2), fields.get("attempt").?.integer);
    try std.testing.expectEqual(@as(i64, 2), fields.get("retry_delay_ms").?.integer);
}

test "diagnostics bound worst-case escaped error text and report short writers" {
    const error_name: [256]u8 = @splat(0);
    var buffer: [4096]u8 = undefined;
    var output = std.io.fixedBufferStream(&buffer);
    const event: Event = .{
        .event = .tcp_nodelay_failed,
        .level = .warn,
        .error_name = &error_name,
    };
    try write(output.writer(), event);

    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        output.getWritten(),
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("warn", parsed.value.object.get("level").?.string);
    try std.testing.expectEqual(
        @as(usize, 128),
        parsed.value.object.get("error_name").?.string.len,
    );
    try std.testing.expect(parsed.value.object.get("error_truncated").?.bool);

    var short_buffer: [8]u8 = undefined;
    var short_output = std.io.fixedBufferStream(&short_buffer);
    try std.testing.expectError(error.NoSpaceLeft, write(short_output.writer(), event));
}

test "UTC log timestamps handle epoch, leap day and clock bounds" {
    var buffer: [24]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", formatTime(&buffer, 0));
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", formatTime(&buffer, -1));
    try std.testing.expectEqualStrings(
        "2000-02-29T00:00:00.123Z",
        formatTime(&buffer, 951782400123),
    );
    try std.testing.expectEqualStrings(
        "9999-12-31T23:59:59.999Z",
        formatTime(&buffer, std.math.maxInt(i64)),
    );
}
