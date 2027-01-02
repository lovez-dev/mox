//! Buffered and incremental multipart/form-data decoding.
//! Buffered parts reference the input; streaming event slices last only through the callback.

const std = @import("std");

pub const Part = struct {
    /// Content-Disposition name parameter.
    name: []const u8 = "",

    /// Optional Content-Disposition filename parameter. Quoted-pair escapes remain
    /// encoded in this borrowed slice; no unescaping allocation is performed.
    filename: []const u8 = "",

    /// Optional Content-Type; an empty value implies text/plain.
    content_type: []const u8 = "",

    /// Raw part bytes referencing the input body.
    data: []const u8 = "",
};

pub const ParseError = error{
    MissingBoundary,
    InvalidBoundary,
    InvalidParameter,
    TruncatedBody,
    TooManyParts,
};

pub const max_parts = 32;
pub const max_stream_header = 16 * 1024;

pub const StreamEvent = union(enum) {
    part_begin: Part,
    part_data: []const u8,
    part_end,
    complete,
};

pub const StreamHandler = *const fn (?*anyopaque, StreamEvent) anyerror!void;

/// Each feed copies its input into pending storage before parsing. Bound chunk size
/// to limit peak and retained capacity. Event slices are valid only during the callback.
pub const StreamParser = struct {
    allocator: std.mem.Allocator,
    boundary: []u8,
    delimiter: []u8,
    pending: std.ArrayListUnmanaged(u8) = .empty,
    state: enum {
        first_boundary,
        headers,
        data,
        boundary_suffix,
        closing,
        done,
        failed,
    } = .first_boundary,
    parts: usize = 0,

    /// Copy boundary and create an empty decoder; its length must be 1..126 bytes.
    /// Keep allocator state valid until deinit, which must run once after every
    /// successful init. Failed initialization retains no allocation.
    pub fn init(
        allocator: std.mem.Allocator,
        boundary: []const u8,
    ) (ParseError || std.mem.Allocator.Error)!StreamParser {
        if (boundary.len == 0) {
            return error.MissingBoundary;
        }
        if (!validBoundary(boundary)) {
            return error.InvalidBoundary;
        }
        const owned_boundary = try allocator.dupe(u8, boundary);
        errdefer allocator.free(owned_boundary);
        const delimiter = try std.mem.concat(allocator, u8, &.{ "\r\n--", boundary });
        return .{ .allocator = allocator, .boundary = owned_boundary, .delimiter = delimiter };
    }

    /// Release all decoder-owned allocations, including after feed fails.
    /// No callback may be active; this invalidates the decoder.
    pub fn deinit(self: *StreamParser) void {
        self.pending.deinit(self.allocator);
        self.allocator.free(self.boundary);
        self.allocator.free(self.delimiter);
        self.* = undefined;
    }

    /// Consume a byte chunk, invoking handler synchronously on the calling thread.
    /// chunk is copied before callbacks and may be reused after return. Event slices
    /// borrow decoder storage and remain valid only during their handler invocation.
    /// Keep state valid for callbacks; handler must not re-enter or destroy this decoder.
    /// Set final for the last chunk; incomplete multipart data returns TruncatedBody.
    /// Parser and handler errors propagate without rolling back callbacks or consumed input.
    /// After any error or a successful final call, deinit the parser before creating a
    /// new one for another stream. Serialize all access to this parser.
    pub fn feed(
        self: *StreamParser,
        chunk: []const u8,
        final: bool,
        state: ?*anyopaque,
        handler: StreamHandler,
    ) !void {
        if (self.state == .failed or self.state == .done) {
            return error.TruncatedBody;
        }
        try self.pending.appendSlice(self.allocator, chunk);
        while (true) {
            switch (self.state) {
                .first_boundary => {
                    const first = try std.mem.concat(self.allocator, u8, &.{ "--", self.boundary });
                    defer self.allocator.free(first);
                    if (self.pending.items.len < first.len + 2) {
                        break;
                    }
                    if (!std.mem.startsWith(u8, self.pending.items, first)) {
                        return self.fail(error.TruncatedBody);
                    }
                    var used = first.len;
                    if (std.mem.startsWith(u8, self.pending.items[used..], "--")) {
                        used += 2;
                        self.consume(used);
                        self.state = .closing;
                        continue;
                    }
                    if (!std.mem.startsWith(u8, self.pending.items[used..], "\r\n")) {
                        return self.fail(error.TruncatedBody);
                    }
                    self.consume(used + 2);
                    self.state = .headers;
                },
                .headers => {
                    const terminator = "\r\n\r\n";
                    const pending = self.pending.items;
                    const end = std.mem.indexOf(u8, pending, terminator) orelse {
                        // The header limit excludes a partial terminator even if its
                        // first byte precedes the limit by one or two bytes.
                        if (pending.len > max_stream_header) {
                            var suffix = @min(pending.len, terminator.len - 1);
                            while (suffix > 0) : (suffix -= 1) {
                                if (std.mem.endsWith(u8, pending, terminator[0..suffix])) break;
                            }
                            if (pending.len - suffix > max_stream_header)
                                return self.fail(error.InvalidBoundary);
                        }
                        break;
                    };
                    if (end > max_stream_header) {
                        return self.fail(error.InvalidBoundary);
                    }
                    if (self.parts == max_parts) {
                        return self.fail(error.TooManyParts);
                    }
                    const part = parsePartHeaders(self.pending.items[0..end]) catch |err|
                        return self.fail(err);
                    self.parts += 1;
                    try handler(state, .{ .part_begin = part });
                    self.consume(end + terminator.len);
                    self.state = .data;
                },
                .data => {
                    if (findDelimiter(self.pending.items, self.delimiter, final)) |match| {
                        if (match.at > 0) {
                            try handler(state, .{ .part_data = self.pending.items[0..match.at] });
                        }
                        self.consume(match.at);
                        if (match.incomplete) break;
                        self.consume(self.delimiter.len);
                        try handler(state, .part_end);
                        self.state = .boundary_suffix;
                    } else {
                        const safe = self.pending.items.len -| (self.delimiter.len + 3);
                        if (safe > 0) {
                            try handler(state, .{ .part_data = self.pending.items[0..safe] });
                            self.consume(safe);
                        }
                        break;
                    }
                },
                .boundary_suffix => {
                    if (self.pending.items.len < 2) {
                        break;
                    }
                    if (std.mem.startsWith(u8, self.pending.items, "--")) {
                        self.consume(2);
                        self.state = .closing;
                    } else if (std.mem.startsWith(u8, self.pending.items, "\r\n")) {
                        self.consume(2);
                        self.state = .headers;
                    } else {
                        return self.fail(error.TruncatedBody);
                    }
                },
                .closing => {
                    if (self.pending.items.len == 0) {
                        if (!final) {
                            break;
                        }
                    } else if (self.pending.items[0] == '\r') {
                        if (self.pending.items.len < 2) {
                            break;
                        }
                        if (!std.mem.startsWith(u8, self.pending.items, "\r\n")) {
                            return self.fail(error.TruncatedBody);
                        }
                        self.consume(2);
                    }
                    if (self.pending.items.len != 0) {
                        return self.fail(error.TruncatedBody);
                    }
                    if (!final) {
                        break;
                    }
                    self.state = .done;
                    try handler(state, .complete);
                },
                .done => break,
                .failed => return error.TruncatedBody,
            }
        }
        if (final and self.state != .done) {
            return self.fail(error.TruncatedBody);
        }
    }

    fn consume(self: *StreamParser, n: usize) void {
        const remaining = self.pending.items.len - n;
        if (remaining > 0) {
            std.mem.copyForwards(u8, self.pending.items[0..remaining], self.pending.items[n..]);
        }
        self.pending.items.len = remaining;
    }

    fn fail(self: *StreamParser, err: ParseError) ParseError {
        self.state = .failed;
        return err;
    }
};

fn parsePartHeaders(headers: []const u8) ParseError!Part {
    var part = Part{};
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-disposition")) {
            part.name = (try extractParam(value, "name")) orelse "";
            part.filename = (try extractParam(value, "filename")) orelse "";
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            part.content_type = value;
        }
    }
    return part;
}

/// Extract a complete, case-insensitive boundary parameter without allocating.
/// Malformed or ambiguous parameters return null; the result borrows Content-Type.
pub fn extractBoundary(content_type: []const u8) ?[]const u8 {
    const boundary = (extractParam(content_type, "boundary") catch return null) orelse
        return null;
    return if (validBoundary(boundary)) boundary else null;
}

fn validBoundary(boundary: []const u8) bool {
    if (boundary.len == 0 or boundary.len > 126 or boundary[boundary.len - 1] == ' ') {
        return false;
    }
    for (boundary) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and
            std.mem.indexOfScalar(u8, "'()+_,-./:=? ", byte) == null)
        {
            return false;
        }
    }
    return true;
}

const DelimiterMatch = struct {
    at: usize,
    incomplete: bool = false,
};

/// Ignore prefix collisions inside payload bytes, including complete delimiters
/// with an invalid suffix. Retain undecidable suffixes until the next feed.
fn findDelimiter(bytes: []const u8, delimiter: []const u8, final: bool) ?DelimiterMatch {
    var offset: usize = 0;
    while (std.mem.indexOf(u8, bytes[offset..], delimiter)) |relative| {
        const at = offset + relative;
        const suffix = bytes[at + delimiter.len ..];
        if (suffix.len < 2) return .{ .at = at, .incomplete = !final };
        if (std.mem.startsWith(u8, suffix, "\r\n")) return .{ .at = at };
        if (std.mem.startsWith(u8, suffix, "--")) {
            if (suffix.len == 2 and final) return .{ .at = at };
            if (suffix.len < 4 and !final) return .{ .at = at, .incomplete = true };
            if (std.mem.startsWith(u8, suffix[2..], "\r\n")) return .{ .at = at };
        }
        offset = at + 1;
    }
    return null;
}

/// Write parsed parts into out and return their count.
/// Every returned slice remains valid only while body remains unchanged.
pub fn parse(
    body: []const u8,
    boundary: []const u8,
    out: []Part,
) ParseError!usize {
    if (boundary.len == 0) {
        return error.MissingBoundary;
    }
    if (!validBoundary(boundary)) return error.InvalidBoundary;
    var delim_buf: [130]u8 = undefined;
    @memcpy(delim_buf[0..4], "\r\n--");
    @memcpy(delim_buf[4 .. 4 + boundary.len], boundary);
    const delimiter = delim_buf[0 .. 4 + boundary.len];
    const first = delimiter[2..];
    // Preserve buffered preambles, but require a boundary at the start of a line.
    var pos = if (std.mem.startsWith(u8, body, first)) first.len else blk: {
        const match = findDelimiter(body, delimiter, true) orelse return error.TruncatedBody;
        break :blk match.at + delimiter.len;
    };
    var count: usize = 0;
    while (true) {
        const suffix = body[pos..];
        if (std.mem.eql(u8, suffix, "--") or std.mem.eql(u8, suffix, "--\r\n")) {
            return count;
        }
        if (!std.mem.startsWith(u8, suffix, "\r\n")) return error.TruncatedBody;
        pos += 2;
        const match = findDelimiter(body[pos..], delimiter, true) orelse
            return error.TruncatedBody;
        const part_raw = body[pos .. pos + match.at];
        const header_end = std.mem.indexOf(u8, part_raw, "\r\n\r\n") orelse
            return error.TruncatedBody;
        var part = try parsePartHeaders(part_raw[0..header_end]);
        part.data = part_raw[header_end + 4 ..];
        if (count >= out.len) return error.TooManyParts;
        out[count] = part;
        count += 1;
        pos += match.at + delimiter.len;
    }
}

test "parse rejects a body without a closing multipart delimiter" {
    const body = "--BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"field\"\r\n" ++
        "\r\n" ++
        "value\r\n" ++
        "--BOUND";
    var parts: [4]Part = undefined;
    try std.testing.expectError(error.TruncatedBody, parse(body, "BOUND", &parts));
}

test "parse requires a complete delimiter after each multipart part" {
    const body = "--BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"field\"\r\n" ++
        "\r\n" ++
        "value\r\n" ++
        "--BOUNDx";
    var parts: [4]Part = undefined;
    try std.testing.expectError(error.TruncatedBody, parse(body, "BOUND", &parts));
}

test "parse rejects data after the terminal multipart delimiter" {
    const body = "--BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"field\"\r\n" ++
        "\r\n" ++
        "value\r\n" ++
        "--BOUND--x";
    var parts: [4]Part = undefined;
    try std.testing.expectError(error.TruncatedBody, parse(body, "BOUND", &parts));
}

/// Parameter names are tokens, compared case-insensitively. Values borrow the
/// header; quoted-pair escapes remain encoded because this API does not allocate.
fn extractParam(header_val: []const u8, param: []const u8) ParseError!?[]const u8 {
    var cursor = std.mem.indexOfScalar(u8, header_val, ';') orelse return null;
    var found: ?[]const u8 = null;
    while (cursor < header_val.len) {
        cursor += 1;
        while (cursor < header_val.len and (header_val[cursor] == ' ' or
            header_val[cursor] == '\t')) : (cursor += 1)
        {}
        const name_start = cursor;
        while (cursor < header_val.len and isToken(header_val[cursor])) : (cursor += 1) {}
        const name = header_val[name_start..cursor];
        while (cursor < header_val.len and (header_val[cursor] == ' ' or
            header_val[cursor] == '\t')) : (cursor += 1)
        {}
        if (name.len == 0 or cursor == header_val.len or header_val[cursor] != '=') {
            return error.InvalidParameter;
        }
        cursor += 1;
        while (cursor < header_val.len and (header_val[cursor] == ' ' or
            header_val[cursor] == '\t')) : (cursor += 1)
        {}
        if (cursor == header_val.len) return error.InvalidParameter;
        var value: []const u8 = undefined;
        if (header_val[cursor] == '"') {
            cursor += 1;
            const start = cursor;
            while (cursor < header_val.len and header_val[cursor] != '"') : (cursor += 1) {
                if (header_val[cursor] == '\\') {
                    cursor += 1;
                    if (cursor == header_val.len) return error.InvalidParameter;
                }
                if (header_val[cursor] < 0x20 or header_val[cursor] == 0x7f) {
                    return error.InvalidParameter;
                }
            }
            if (cursor == header_val.len) return error.InvalidParameter;
            value = header_val[start..cursor];
            cursor += 1;
        } else {
            const start = cursor;
            while (cursor < header_val.len and isToken(header_val[cursor])) : (cursor += 1) {}
            if (start == cursor) return error.InvalidParameter;
            value = header_val[start..cursor];
        }
        while (cursor < header_val.len and (header_val[cursor] == ' ' or
            header_val[cursor] == '\t')) : (cursor += 1)
        {}
        if (cursor < header_val.len and header_val[cursor] != ';') {
            return error.InvalidParameter;
        }
        if (std.ascii.eqlIgnoreCase(name, param)) {
            if (found != null) return error.InvalidParameter;
            found = value;
        }
    }
    return found;
}

fn isToken(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or
        std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) != null;
}

test "multipart validates boundary limits and preserves buffered preambles" {
    const boundary: [127]u8 = @splat('x');
    var parts: [1]Part = undefined;
    try std.testing.expectError(error.InvalidBoundary, parse("", &boundary, &parts));
    try std.testing.expectError(
        error.InvalidBoundary,
        StreamParser.init(std.testing.allocator, &boundary),
    );
    var parser = try StreamParser.init(std.testing.allocator, boundary[0..126]);
    parser.deinit();
    const body = "preamble--BOUNDignored\r\n--BOUND\r\n" ++
        "Content-Disposition: form-data; name=field\r\n\r\n" ++
        "value\r\n--BOUND--\r\n";
    try std.testing.expectEqual(@as(usize, 1), try parse(body, "BOUND", &parts));
    try std.testing.expectEqualStrings("value", parts[0].data);
}

test "multipart parameters use complete tokens and validate quoted syntax" {
    try std.testing.expectEqualStrings(
        "BOUND",
        extractBoundary("multipart/form-data; Boundary = \"BOUND\"").?,
    );
    try std.testing.expect(extractBoundary("multipart/form-data; x-boundary=BOUND") == null);
    try std.testing.expect(extractBoundary("multipart/form-data; boundary=\"unterminated") == null);
    try std.testing.expect(
        extractBoundary("multipart/form-data; boundary=BOUND; boundary=OTHER") == null,
    );
    try std.testing.expect(
        extractBoundary("multipart/form-data; boundary=\"BOUND\"garbage") == null,
    );
    try std.testing.expectEqualStrings(
        "upload",
        (try extractParam("form-data; filename=\"avatar.png\"; NAME = \"upload\"", "name")).?,
    );
    try std.testing.expectEqualStrings(
        "a;b\\\"c.txt",
        (try extractParam("form-data; filename=\"a;b\\\"c.txt\"; name=upload", "filename")).?,
    );
    try std.testing.expectError(
        error.InvalidParameter,
        extractParam("form-data; name=\"bad", "name"),
    );
    try std.testing.expectError(
        error.InvalidParameter,
        extractParam("form-data; name=one; NAME=two", "name"),
    );
}

test "stream header limit excludes the terminator at every split" {
    const start = "--x\r\n";
    const headers = "Content-Disposition: form-data; name=item\r\nX-Pad: ";
    const padding = @as([max_stream_header - headers.len]u8, @splat('a'));
    const body = start ++ headers ++ padding ++ "\r\n\r\nvalue\r\n--x--\r\n";
    const end = start.len + max_stream_header;

    for (end - 1..end + 5) |split| {
        var parser = try StreamParser.init(std.testing.allocator, "x");
        defer parser.deinit();
        var collector: StreamCollector = .{
            .expected_part = .{ .name = "item", .filename = "" },
        };
        defer collector.bytes.deinit(std.testing.allocator);

        try parser.feed(body[0..split], false, &collector, StreamCollector.handle);
        try parser.feed(body[split..], true, &collector, StreamCollector.handle);
        try std.testing.expect(collector.completed);
        try std.testing.expectEqual(1, collector.part_count);
        try std.testing.expectEqualStrings("value", collector.bytes.items);
    }

    for ([_][]const u8{ "a", "a\r\n\r\n", "\r\nx" }) |tail| {
        var parser = try StreamParser.init(std.testing.allocator, "x");
        defer parser.deinit();
        var collector: StreamCollector = .{};
        try parser.feed(body[0..end], false, &collector, StreamCollector.handle);
        try std.testing.expectError(
            error.InvalidBoundary,
            parser.feed(tail, false, &collector, StreamCollector.handle),
        );
    }
}

test "buffered and streaming multipart preserve boundary-like payload at every split" {
    const data = "hello--BOUNDworld\r\n--BOUNDx\r\n--BOUND--x\r\n--BOUND-\r\ntail";
    const body = "--BOUND\r\n" ++
        "Content-Disposition: form-data; filename=\"avatar.png\"; NAME = \"upload\"\r\n\r\n" ++
        data ++ "\r\n--BOUND--\r\n";
    var parts: [2]Part = undefined;
    try std.testing.expectEqual(@as(usize, 1), try parse(body, "BOUND", &parts));
    try std.testing.expectEqualStrings("upload", parts[0].name);
    try std.testing.expectEqualStrings("avatar.png", parts[0].filename);
    try std.testing.expectEqualStrings(data, parts[0].data);

    for (0..body.len + 1) |split| {
        var parser = try StreamParser.init(std.testing.allocator, "BOUND");
        defer parser.deinit();
        var collector: StreamCollector = .{
            .expected_part = .{ .name = "upload", .filename = "avatar.png" },
        };
        defer collector.bytes.deinit(std.testing.allocator);
        try parser.feed(body[0..split], false, &collector, StreamCollector.handle);
        try parser.feed(body[split..], true, &collector, StreamCollector.handle);
        try std.testing.expect(collector.completed);
        try std.testing.expectEqual(@as(usize, 1), collector.part_count);
        try std.testing.expectEqualStrings(data, collector.bytes.items);
    }
}

test "buffered and streaming multipart reject malformed disposition parameters" {
    const body = "--BOUND\r\nContent-Disposition: form-data; name=\"broken\r\n\r\nvalue\r\n--BOUND--\r\n";
    var parts: [2]Part = undefined;
    try std.testing.expectError(error.InvalidParameter, parse(body, "BOUND", &parts));
    var parser = try StreamParser.init(std.testing.allocator, "BOUND");
    defer parser.deinit();
    var collector = StreamCollector{};
    defer collector.bytes.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.InvalidParameter,
        parser.feed(body, true, &collector, StreamCollector.handle),
    );
    try std.testing.expectEqual(@as(usize, 0), collector.part_count);
}

test "extractBoundary reads the boundary parameter" {
    const ct = "multipart/form-data; boundary=----WebKit123";
    try std.testing.expectEqualStrings("----WebKit123", extractBoundary(ct).?);
}

test "extractBoundary reads a quoted boundary" {
    const ct = "multipart/form-data; boundary=\"my boundary\"";
    try std.testing.expectEqualStrings("my boundary", extractBoundary(ct).?);
}

test "parse decodes two parts" {
    const boundary = "BOUND";
    const body =
        "--BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"field1\"\r\n" ++
        "\r\n" ++
        "hello world\r\n" ++
        "--BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"test.txt\"\r\n" ++
        "Content-Type: text/plain\r\n" ++
        "\r\n" ++
        "file content\r\n" ++
        "--BOUND--\r\n";
    var parts: [32]Part = undefined;
    const n = try parse(body, boundary, &parts);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("field1", parts[0].name);
    try std.testing.expectEqualStrings("hello world", parts[0].data);
    try std.testing.expectEqualStrings("file", parts[1].name);
    try std.testing.expectEqualStrings("test.txt", parts[1].filename);
    try std.testing.expectEqualStrings("text/plain", parts[1].content_type);
    try std.testing.expectEqualStrings("file content", parts[1].data);
}

test "parse rejects an empty boundary" {
    var parts: [4]Part = undefined;
    try std.testing.expectError(error.MissingBoundary, parse("body", "", &parts));
}

const StreamCollector = struct {
    const ExpectedPart = struct { name: []const u8, filename: []const u8 };
    expected_part: ?ExpectedPart = null,
    part_count: usize = 0,
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    completed: bool = false,

    fn handle(raw: ?*anyopaque, event: StreamEvent) !void {
        const self: *StreamCollector = @ptrCast(@alignCast(raw.?));
        switch (event) {
            .part_begin => |part| {
                const expected = self.expected_part orelse return error.UnexpectedPart;
                try std.testing.expectEqualStrings(expected.name, part.name);
                try std.testing.expectEqualStrings(expected.filename, part.filename);
                self.part_count += 1;
            },
            .part_data => |data| try self.bytes.appendSlice(std.testing.allocator, data),
            .part_end => {},
            .complete => self.completed = true,
        }
    }
};

test "stream parser rejects trailing data after an empty closing delimiter" {
    var parser = try StreamParser.init(std.testing.allocator, "BOUND");
    defer parser.deinit();
    var collector = StreamCollector{};
    defer collector.bytes.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.TruncatedBody,
        parser.feed(
            "--BOUND--x",
            true,
            &collector,
            StreamCollector.handle,
        ),
    );
}

test "stream parser handles boundaries split between chunks" {
    var parser = try StreamParser.init(std.testing.allocator, "BOUND");
    defer parser.deinit();
    var collector: StreamCollector = .{
        .expected_part = .{ .name = "upload", .filename = "a.txt" },
    };
    defer collector.bytes.deinit(std.testing.allocator);
    const body = "--BOUND\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\nhello multipart\r\n--BOUND--\r\n";
    for (body, 0..) |_, i| {
        try parser.feed(
            body[i .. i + 1],
            i + 1 == body.len,
            &collector,
            StreamCollector.handle,
        );
    }
    try std.testing.expect(collector.completed);
    try std.testing.expectEqual(@as(usize, 1), collector.part_count);
    try std.testing.expectEqualStrings("hello multipart", collector.bytes.items);
}
