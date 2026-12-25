//! Select the HTTP representation after stat, before scheduling any disk reads.
const std = @import("std");
const http = @import("../http.zig");
const syntax = @import("../http_syntax.zig");
const Response = @import("../response.zig").Response;
const FileInfo = @import("mox_io").types.FileInfo;

const Selection = struct { offset: u64 = 0, length: u64 };
const empty: Selection = .{ .length = 0 };

/// Header values and the returned response headers live in the request arena.
pub fn prepare(
    arena: std.mem.Allocator,
    request: *const http.Request,
    response: *Response,
    info: FileInfo,
) !Selection {
    const full: Selection = .{ .length = info.size };
    if (response.status != .ok or (request.method != .GET and request.method != .HEAD)) {
        return full;
    }

    // Preserve application validators. Metadata alone cannot prove byte identity,
    // even on filesystems with subsecond timestamps.
    const tag = header(response.headers, "etag") orelse try std.fmt.allocPrint(
        arena,
        "W/\"{x}-{x}-{x}\"",
        .{ info.size, @as(u64, @bitCast(info.modified.seconds)), info.modified.nanoseconds },
    );
    const modified = header(response.headers, "last-modified") orelse
        try formatDate(arena, info.modified.seconds);
    const ranges = header(response.headers, "accept-ranges") orelse "bytes";
    const fields = try arena.alloc(http.Header, response.headers.len + 4);
    var count: usize = 0;
    for (response.headers) |field| {
        if (equal(field.name, "etag") or equal(field.name, "last-modified") or
            equal(field.name, "accept-ranges") or equal(field.name, "content-range")) continue;
        fields[count] = field;
        count += 1;
    }
    fields[count] = .{ .name = "etag", .value = tag };
    fields[count + 1] = .{ .name = "last-modified", .value = modified };
    fields[count + 2] = .{ .name = "accept-ranges", .value = ranges };
    count += 3;
    response.headers = fields[0..count];

    const conditions = Conditions.read(request.head, tag);
    if (conditions.notModified(modified)) {
        response.status = .not_modified;
        return empty;
    }
    if (request.method != .GET or !equal(ranges, "bytes")) return full;
    const range = conditions.range orelse return full;
    if (conditions.if_range) |validator| {
        // RFC 9110 §13.1.5 requires a strong validator. We cannot certify that
        // a disk file changed at most once during its Last-Modified second.
        if (!isStrongTag(tag) or !std.mem.eql(u8, validator, tag)) return full;
    }

    const selected = parseRange(range, info.size) orelse return full;
    const content_range = if (selected.length == 0) blk: {
        response.status = .range_not_satisfiable;
        break :blk try std.fmt.allocPrint(arena, "bytes */{d}", .{info.size});
    } else blk: {
        response.status = .partial_content;
        break :blk try std.fmt.allocPrint(arena, "bytes {d}-{d}/{d}", .{
            selected.offset, selected.offset + selected.length - 1, info.size,
        });
    };
    fields[count] = .{ .name = "content-range", .value = content_range };
    response.headers = fields[0 .. count + 1];
    return selected;
}

const equal = std.ascii.eqlIgnoreCase;

fn header(fields: []const http.Header, name: []const u8) ?[]const u8 {
    for (fields) |field| {
        if (equal(field.name, name)) return field.value;
    }
    return null;
}

const Conditions = struct {
    none_match: ?bool = null,
    since: ?[]const u8 = null,
    range: ?[]const u8 = null,
    if_range: ?[]const u8 = null,

    fn read(head: []const u8, tag: []const u8) Conditions {
        var result: Conditions = .{};
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const field = syntax.field(line) orelse continue;
            // If-None-Match is a list. Repeated singleton fields or multiple
            // requested ranges disable that condition instead of picking one.
            if (equal(field.name, "if-none-match")) {
                result.none_match = (result.none_match orelse false) or matches(field.value, tag);
            } else if (equal(field.name, "if-modified-since")) {
                result.since = if (result.since == null) field.value else "";
            } else if (equal(field.name, "range")) {
                result.range = if (result.range == null) field.value else "";
            } else if (equal(field.name, "if-range")) {
                result.if_range = if (result.if_range == null) field.value else "";
            }
        }
        return result;
    }

    fn notModified(self: Conditions, modified: []const u8) bool {
        if (self.none_match) |matched| return matched;
        const since = parseDate(self.since orelse return false) orelse return false;
        return (parseDate(modified) orelse return false) <= since;
    }
};

fn opaqueTag(value: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, value, "W/")) value[2..] else value;
}

fn isStrongTag(value: []const u8) bool {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return false;
    for (value[1 .. value.len - 1]) |byte| {
        if (byte < 0x21 or byte == '"' or byte == 0x7f) return false;
    }
    return true;
}

fn matches(value: []const u8, tag: []const u8) bool {
    if (std.mem.eql(u8, value, "*")) return true;
    var rest = value;
    while (rest.len != 0) {
        // Commas inside a quoted entity tag are part of the opaque value.
        rest = opaqueTag(std.mem.trimStart(u8, rest, " \t,"));
        if (rest.len == 0 or rest[0] != '"') return false;
        const end = (std.mem.indexOfScalar(u8, rest[1..], '"') orelse return false) + 2;
        const candidate = rest[0..end];
        rest = std.mem.trimStart(u8, rest[end..], " \t");
        if (rest.len != 0 and rest[0] != ',') return false;
        if (std.mem.eql(u8, candidate, opaqueTag(tag))) return true;
    }
    return false;
}

// An enormous decimal still orders beyond every possible byte position.
fn position(value: []const u8) ?u64 {
    if (value.len == 0) return null;
    var number: u64 = 0;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
        number = number *| 10 +| (byte - '0');
    }
    return number;
}

/// Null ignores unsupported or malformed ranges. A valid but unsatisfiable
/// range selects zero bytes and is reported as 416, including on empty files.
fn parseRange(value: []const u8, size: u64) ?Selection {
    if (value.len < 6 or !equal(value[0..6], "bytes=")) return null;
    const spec = value[6..];
    const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return null;
    const last = spec[dash + 1 ..];
    if (dash == 0) {
        const length = @min(position(last) orelse return null, size);
        return .{ .offset = size - length, .length = length };
    }
    const start = position(spec[0..dash]) orelse return null;
    const end = if (last.len == 0) std.math.maxInt(u64) else position(last) orelse return null;
    if (end < start) return null;
    if (start >= size) return empty;
    return .{ .offset = start, .length = @min(end, size - 1) - start + 1 };
}

const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const months = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

fn formatDate(arena: std.mem.Allocator, seconds: i64) ![]const u8 {
    const epoch: std.time.epoch.EpochSeconds = .{
        .secs = @intCast(std.math.clamp(seconds, 0, 253402300799)),
    };
    const day = epoch.getEpochDay();
    const year = day.calculateYearDay();
    const month = year.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return std.fmt.allocPrint(arena, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        weekdays[(day.day + 4) % 7],
        @as(u8, month.day_index) + 1,
        months[month.month.numeric() - 1],
        year.year,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
    });
}

fn daysBeforeYear(year: u16) i64 {
    const y: u32 = year - 1;
    return 365 * y + y / 4 - y / 100 + y / 400;
}

/// Parse the fixed IMF-fixdate representation emitted by formatDate.
fn parseDate(value: []const u8) ?i64 {
    if (value.len != 29 or !std.mem.eql(u8, value[3..5], ", ") or
        value[7] != ' ' or value[11] != ' ' or value[16] != ' ' or
        value[19] != ':' or value[22] != ':' or !std.mem.eql(u8, value[25..], " GMT"))
        return null;

    const day = syntax.decimal(value[5..7]) orelse return null;
    const year: u16 = @intCast(syntax.decimal(value[12..16]) orelse return null);
    const hour = syntax.decimal(value[17..19]) orelse return null;
    const minute = syntax.decimal(value[20..22]) orelse return null;
    const second = syntax.decimal(value[23..25]) orelse return null;
    if (year < 1970 or day == 0 or hour > 23 or minute > 59 or second > 59) return null;

    var days = daysBeforeYear(year) - daysBeforeYear(1970);
    for (months, 1..) |name, number| {
        const length = std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(number)));
        if (std.mem.eql(u8, value[8..11], name)) {
            if (day > length) return null;
            days += @intCast(day - 1);
            const weekday = weekdays[@intCast(@mod(days + 4, 7))];
            if (!std.mem.eql(u8, value[0..3], weekday)) return null;
            return days * 86400 + @as(i64, @intCast(hour * 3600 + minute * 60 + second));
        }
        days += length;
    }
    return null;
}

test "file ranges require an exact strong If-Range match and preserve application headers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const headers = [_]http.Header{
        .{ .name = "ETag", .value = "\"release,1\"" },
        .{ .name = "cache-control", .value = "private" },
    };
    const cases = [_]struct { validator: []const u8, status: std.http.Status }{
        .{ .validator = "\"release,1\"", .status = .partial_content },
        .{ .validator = "W/\"release,1\"", .status = .ok },
        .{ .validator = "\"release,2\"", .status = .ok },
        .{ .validator = "Thu, 01 Jan 1970 00:00:00 GMT", .status = .ok },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const wire = try std.fmt.bufPrint(
            &buffer,
            "GET / HTTP/1.1\r\nHost: x\r\nRange: Bytes=3-5\r\nIf-Range: {s}\r\n\r\n",
            .{case.validator},
        );
        const request = http.parse(wire).request;
        var response: Response = .{ .headers = &headers };
        const selected = try prepare(arena.allocator(), &request, &response, .{ .size = 10 });
        try std.testing.expectEqual(case.status, response.status);
        try std.testing.expectEqualStrings("private", header(response.headers, "cache-control").?);
        try std.testing.expectEqualStrings("\"release,1\"", header(response.headers, "etag").?);
        if (case.status == .partial_content) {
            try std.testing.expectEqual(Selection{ .offset = 3, .length = 3 }, selected);
            const content_range = header(response.headers, "content-range").?;
            try std.testing.expectEqualStrings("bytes 3-5/10", content_range);
        } else {
            try std.testing.expectEqual(Selection{ .length = 10 }, selected);
            try std.testing.expect(header(response.headers, "content-range") == null);
        }
    }
}

test "file validators do not replace error responses or alter non-GET downloads" {
    const wire = "POST / HTTP/1.1\r\nHost: x\r\nIf-None-Match: *\r\nRange: bytes=1-2\r\n\r\n";
    var request = http.parse(wire).request;
    var response: Response = .{};
    const full: Selection = .{ .length = 8 };
    const info: FileInfo = .{ .size = 8 };
    const arena = std.testing.failing_allocator;
    try std.testing.expectEqual(full, try prepare(arena, &request, &response, info));
    try std.testing.expectEqual(.ok, response.status);

    request.method = .GET;
    response.status = .not_found;
    try std.testing.expectEqual(full, try prepare(arena, &request, &response, info));
    try std.testing.expectEqual(.not_found, response.status);
}

test "single byte ranges handle decimal overflow and reject non-decimal positions" {
    const maximum = std.math.maxInt(u64);
    const tail = parseRange("bytes=18446744073709551614-18446744073709551616", maximum).?;
    try std.testing.expectEqual(Selection{ .offset = maximum - 1, .length = 1 }, tail);
    try std.testing.expectEqual(empty, parseRange("bytes=18446744073709551616-", maximum).?);
    const whole = parseRange("bytes=-18446744073709551616", 7).?;
    try std.testing.expectEqual(Selection{ .length = 7 }, whole);
    for ([_][]const u8{ "bytes=+1-2", "bytes=1-2_3", "bytes=1--4", "bytes=-" }) |value| {
        try std.testing.expect(parseRange(value, 8) == null);
    }
}
