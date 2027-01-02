//! HTTP/1.1 request parsing, body framing, and response serialization.
//! Parsed slices reference the input buffer; chunked decoding uses the caller allocator.

const std = @import("std");
const syntax = @import("http_syntax.zig");

const isToken = syntax.isToken;
const validValue = syntax.validValue;
const field = syntax.field;
const validHost = syntax.validHost;
const decimal = syntax.decimal;
const chunkSize = syntax.chunkSize;

/// Upper limit for the request header (request line + headers). If a client exceeds this before
/// terminating the headers, treat the input as malformed.
pub const max_head = 64 * 1024;

/// Extra response headers. Both name and value are borrowed slices; the caller owns their lifetime.
pub const Header = syntax.Field;

pub const ParseResult = union(enum) {
    /// Not enough bytes yet; read more and retry.
    incomplete,

    /// Parsed head and any available body bytes. Slices borrow the input buffer.
    /// Check `body_complete` before consuming a body.
    request: Request,

    /// These bytes cannot be an HTTP/1.x request.
    malformed,

    /// Content-Length exceeds the caller-provided limit.
    body_too_large,

    /// Expectations are not negotiated; reject before waiting for a body.
    expectation_failed,
};

pub const Request = struct {
    method: std.http.Method,

    /// Request target kept verbatim, including the query string.
    target: []const u8,

    /// Path portion of the target with the query string removed; routing uses this.
    path: []const u8,
    version: []const u8,

    /// Raw header block without the trailing blank line; `header()` reads from here.
    head: []const u8,
    body: []const u8,
    keep_alive: bool,

    /// Whether the request body uses Transfer-Encoding: chunked on the wire.
    chunked: bool = false,

    /// Declared Content-Length. Streaming consumers receive the body in segments.
    body_expected: usize = 0,

    /// True when the entire body is available. Chunked bodies require separate decoding.
    body_complete: bool = true,

    /// Bytes this request occupies in the input buffer (headers + blank line + body).
    /// For HTTP pipelining: where to resume parsing after this request.
    consumed: usize = 0,

    /// Case-insensitive lookup of the first match; the trimmed value borrows `head`.
    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.head, "\r\n");
        _ = lines.next(); // skip the request line
        while (lines.next()) |line| {
            if (line.len == 0) {
                continue;
            }
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) {
                continue;
            }
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
        return null;
    }
};

/// Move request-head borrows from the receive buffer to caller-owned storage.
/// `request` must come from parsing `input`. Pass an exact copy of the prefix of
/// `input` through the terminating blank line as `stable_head`. The slice checks
/// are assertions, not validation of arbitrary requests or buffers.
///
/// No allocation occurs. Keep `stable_head` valid and unchanged while using the
/// returned request; `input` need not be retained after return if the copy has
/// independent storage. The body is reset for separate parsing, and `consumed`
/// is the number of head bytes, including the terminator.
pub fn rebaseHead(request: Request, input: []const u8, stable_head: []const u8) Request {
    std.debug.assert(request.head.ptr == input.ptr);
    std.debug.assert(stable_head.len == request.head.len + 4);
    var stable = request;
    stable.target = rebaseSlice(request.target, input, stable_head);
    stable.path = rebaseSlice(request.path, input, stable_head);
    stable.version = rebaseSlice(request.version, input, stable_head);
    stable.head = rebaseSlice(request.head, input, stable_head);
    stable.body = "";
    stable.body_complete = !request.chunked and request.body_expected == 0;
    stable.consumed = stable_head.len;
    return stable;
}

fn rebaseSlice(slice: []const u8, input: []const u8, stable: []const u8) []const u8 {
    const start = @intFromPtr(input.ptr);
    const address = @intFromPtr(slice.ptr);
    std.debug.assert(address >= start);
    const offset = address - start;
    std.debug.assert(offset <= input.len and slice.len <= input.len - offset);
    std.debug.assert(offset <= stable.len and slice.len <= stable.len - offset);
    return stable[offset..][0..slice.len];
}

/// Parse one request without allocation or a body size limit.
/// For chunked requests this parses only the head; decode the body separately.
pub fn parse(buf: []const u8) ParseResult {
    return parseWithLimit(buf, std.math.maxInt(usize));
}

/// Validate framing before dispatch. Reject oversized declared bodies before reading them.
/// The limit is in bytes and zero is literal. Chunked bodies use `decodeChunked`.
pub fn parseWithLimit(buf: []const u8, max_body_size: usize) ParseResult {
    return parseInternal(buf, max_body_size, false);
}

/// Parse a request head even if its Content-Length body has not fully arrived.
/// For Content-Length, `body` borrows the available prefix and `body_expected` is the full size.
/// For chunked input, `consumed` stops at the first chunk-size line.
pub fn parseHeadWithLimit(buf: []const u8, max_body_size: usize) ParseResult {
    return parseInternal(buf, max_body_size, true);
}

/// Incremental request-head parsing over append-only input. The buffer may move, but
/// preceding bytes must remain unchanged. Returned slices borrow the current input.
pub const HeadParser = struct {
    search_pos: usize = 0,

    /// Reset before parsing another message or discarding/changing the input prefix,
    /// including when abandoning an incomplete head. No input memory is retained.
    pub fn reset(self: *HeadParser) void {
        self.* = .{};
    }

    /// Matches `parseHeadWithLimit`; after `.incomplete`, append bytes and retry with
    /// the same body limit. Reset after any terminal result before starting a new head.
    pub fn parse(self: *HeadParser, buf: []const u8, max_body_size: usize) ParseResult {
        const search_end = @min(buf.len, max_head);
        if (self.search_pos > search_end) {
            return .malformed;
        }
        const head_end = std.mem.indexOfPos(
            u8,
            buf[0..search_end],
            self.search_pos,
            "\r\n\r\n",
        ) orelse {
            // Only a terminator overlapping the final three bytes can still complete.
            self.search_pos = search_end -| 3;
            return if (buf.len >= max_head) .malformed else .incomplete;
        };
        return parseCompleteHead(buf, max_body_size, true, head_end);
    }
};

test "incremental heads preserve stateless results across moved and repeated prefixes" {
    const cases = [_]struct { wire: []const u8, limit: usize }{
        .{ .wire = "POST /submit?q=x HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nab", .limit = 4 },
        .{ .wire = "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nNEXT", .limit = 0 },
        .{ .wire = "GET / HTTP/1.0\r\n\r\nGET /next", .limit = 0 },
        .{ .wire = "GET / HTTP/1.1\r\nX: missing-host\r\n\r\n", .limit = 0 },
        .{ .wire = "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\n", .limit = 4 },
        .{ .wire = "POST / HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\n\r\n", .limit = 0 },
    };
    var parser: HeadParser = .{};
    var buffers: [2][256]u8 = undefined;
    for (cases) |case| {
        const head_len = std.mem.indexOf(u8, case.wire, "\r\n\r\n").? + 4;
        for (0..head_len) |n| {
            const input = buffers[n % buffers.len][0..n];
            @memcpy(input, case.wire[0..n]);
            try std.testing.expect(parser.parse(input, case.limit) == .incomplete);
            try std.testing.expect(parser.parse(input, case.limit) == .incomplete);
        }
        const input = buffers[0][0..case.wire.len];
        @memcpy(input, case.wire);
        try std.testing.expectEqualDeep(
            parseHeadWithLimit(case.wire, case.limit),
            parser.parse(input, case.limit),
        );
        parser.reset();
    }

    try std.testing.expect(parser.parse("GET /abandoned HTTP/1.1\r\nHost: old", 0) == .incomplete);
    parser.reset();
    const next = "GET / HTTP/1.0\r\n\r\n";
    try std.testing.expectEqualDeep(parseHeadWithLimit(next, 0), parser.parse(next, 0));
}

test "incremental heads enforce the limit through a split terminator" {
    const buffer = try std.testing.allocator.alloc(u8, max_head + 1);
    defer std.testing.allocator.free(buffer);
    @memset(buffer, 'x');
    const prefix = "GET / HTTP/1.1\r\nHost: x\r\nX: ";
    @memcpy(buffer[0..prefix.len], prefix);
    @memcpy(buffer[max_head - 4 .. max_head], "\r\n\r\n");

    var parser: HeadParser = .{};
    for (0..max_head) |n| {
        try std.testing.expect(parser.parse(buffer[0..n], 0) == .incomplete);
    }
    const result = parser.parse(buffer, 0);
    try std.testing.expect(result == .request);
    try std.testing.expectEqual(max_head, result.request.consumed);
    try std.testing.expectEqualDeep(parseHeadWithLimit(buffer, 0), result);

    parser.reset();
    buffer[max_head - 4] = 'x';
    @memcpy(buffer[max_head - 3 ..][0..4], "\r\n\r\n");
    try std.testing.expect(parser.parse(buffer[0 .. max_head - 1], 0) == .incomplete);
    try std.testing.expect(parser.parse(buffer, 0) == .malformed);

    parser.reset();
    @memset(buffer[max_head - 3 ..], 'x');
    try std.testing.expect(parser.parse(buffer[0 .. max_head - 1], 0) == .incomplete);
    try std.testing.expect(parser.parse(buffer[0..max_head], 0) == .malformed);
}

test "rebase parsed request head to stable storage without retaining body bytes" {
    const wire = "POST /users/42?q=full HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\ndata";
    const parsed = parseHeadWithLimit(wire, 16);
    try std.testing.expect(parsed == .request);
    try std.testing.expect(parsed.request.body_complete);

    const head_len = parsed.request.head.len + 4;
    const stable_head = try std.testing.allocator.dupe(u8, wire[0..head_len]);
    defer std.testing.allocator.free(stable_head);

    const stable = rebaseHead(parsed.request, wire, stable_head);
    try std.testing.expectEqualStrings("/users/42?q=full", stable.target);
    try std.testing.expectEqualStrings("/users/42", stable.path);
    try std.testing.expectEqualStrings("HTTP/1.1", stable.version);
    try std.testing.expectEqualStrings(
        "POST /users/42?q=full HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4",
        stable.head,
    );
    try std.testing.expectEqualStrings("", stable.body);
    try std.testing.expect(!stable.body_complete);
    try std.testing.expectEqual(head_len, stable.consumed);
    const target_offset = @intFromPtr(stable.target.ptr) - @intFromPtr(stable_head.ptr);
    try std.testing.expect(target_offset < stable_head.len);
}

test "parsing and rebasing leave an unparsed chunked body incomplete" {
    const head = "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n";
    const wire = head ++ "0\r\n\r\n";
    const parsed = parseHeadWithLimit(wire, 16);
    try std.testing.expect(parsed == .request);
    try std.testing.expect(!parsed.request.body_complete);
    try std.testing.expectEqual(head.len, parsed.request.consumed);
    const stable = rebaseHead(parsed.request, wire, head);

    try std.testing.expect(stable.chunked);
    try std.testing.expect(!stable.body_complete);
    try std.testing.expectEqual(head.len, stable.consumed);
}

fn parseInternal(buf: []const u8, max_body_size: usize, allow_partial_body: bool) ParseResult {
    const head_end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse {
        return if (buf.len >= max_head) .malformed else .incomplete;
    };

    return parseCompleteHead(buf, max_body_size, allow_partial_body, head_end);
}

fn parseCompleteHead(
    buf: []const u8,
    max_body_size: usize,
    allow_partial_body: bool,
    head_end: usize,
) ParseResult {
    const body_start = head_end + 4;
    if (body_start > max_head) {
        return .malformed;
    }
    const head = buf[0..head_end];
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const request_line = lines.next() orelse return .malformed;
    var parts = std.mem.splitScalar(u8, request_line, ' ');
    const method_str = parts.next() orelse return .malformed;
    const target = parts.next() orelse return .malformed;
    const version = parts.next() orelse return .malformed;
    if (parts.next() != null) {
        return .malformed;
    }
    const is_http_1_1 = std.mem.eql(u8, version, "HTTP/1.1");
    if (!is_http_1_1 and !std.mem.eql(u8, version, "HTTP/1.0")) {
        return .malformed;
    }
    const method = std.meta.stringToEnum(std.http.Method, method_str) orelse return .malformed;
    // This origin server accepts origin-form and OPTIONS *. Proxy/CONNECT targets are unsupported.
    if (target.len == 0 or
        (target[0] != '/' and !(method == .OPTIONS and std.mem.eql(u8, target, "*"))))
    {
        return .malformed;
    }
    for (target) |c| {
        if (c <= 0x20 or c >= 0x7f or c == '#') {
            return .malformed;
        }
    }
    var content_length: ?usize = null;
    var chunked = false;
    var host_seen = false;
    var expectation = false;
    var connection_close = false;
    var connection_keep_alive = false;
    while (lines.next()) |line| {
        const h = field(line) orelse return .malformed;
        if (std.ascii.eqlIgnoreCase(h.name, "content-length")) {
            if (content_length != null) {
                return .malformed;
            }
            content_length = decimal(h.value) orelse return .malformed;
        } else if (std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) {
            if (chunked or !is_http_1_1 or !std.ascii.eqlIgnoreCase(h.value, "chunked")) {
                return .malformed;
            }
            chunked = true;
        } else if (std.ascii.eqlIgnoreCase(h.name, "host")) {
            if (host_seen or !validHost(h.value)) {
                return .malformed;
            }
            host_seen = true;
        } else if (std.ascii.eqlIgnoreCase(h.name, "expect")) {
            expectation = true;
        } else if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
            var tokens = std.mem.splitScalar(u8, h.value, ',');
            while (tokens.next()) |item| {
                const token = std.mem.trim(u8, item, " \t");
                if (!isToken(token)) {
                    return .malformed;
                }
                if (std.ascii.eqlIgnoreCase(token, "close")) {
                    connection_close = true;
                }
                if (std.ascii.eqlIgnoreCase(token, "keep-alive")) {
                    connection_keep_alive = true;
                }
                if (std.ascii.eqlIgnoreCase(token, "content-length") or
                    std.ascii.eqlIgnoreCase(token, "transfer-encoding") or
                    std.ascii.eqlIgnoreCase(token, "host"))
                {
                    return .malformed;
                }
            }
        }
    }
    if (is_http_1_1 and !host_seen) {
        return .malformed;
    }
    // Never choose between two competing message boundaries, even for a zero length body.
    if (chunked and content_length != null) {
        return .malformed;
    }
    if (expectation) {
        return .expectation_failed;
    }
    const length = content_length orelse 0;
    if (length > max_body_size) {
        return .body_too_large;
    }
    const available = buf.len - body_start;
    if (length > available and !allow_partial_body) {
        return .incomplete;
    }
    const keep_alive = !connection_close and (connection_keep_alive or is_http_1_1);
    const path = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[0..q] else target;
    return .{ .request = .{
        .method = method,
        .target = target,
        .path = path,
        .version = version,
        .head = head,
        .body = buf[body_start..][0..@min(length, available)],
        .keep_alive = keep_alive,
        .chunked = chunked,
        .body_expected = length,
        .body_complete = !chunked and length <= available,
        .consumed = body_start + @min(length, available),
    } };
}

/// Result of decoding a chunked request body.
pub const ChunkedResult = union(enum) {
    /// Not enough bytes; call `recv` again and retry (no allocation).
    incomplete,

    /// Decoding complete. `body` is allocated with the caller-provided allocator and must be
    /// freed by the caller; `consumed` is the number of `input` bytes used by this request
    /// (including the trailing trailer and blank line).
    done: struct { body: []u8, consumed: usize },

    /// Malformed input (invalid hex chunk length, missing CRLF, missing final 0 chunk, etc.).
    malformed,

    /// Decoded length exceeds `max_body_size`.
    body_too_large,
};

/// Maximum bytes in a chunk-size or trailer line, excluding its terminating CRLF.
pub const max_chunk_line = 8 * 1024;

/// Cumulative chunk-size/extension/trailer/CRLF overhead, independent of payload size.
pub const max_chunk_metadata = 64 * 1024;

/// Incremental, allocation-free decoder for streaming consumers. Feed only unconsumed
/// wire bytes. Payload slices borrow the current input until the next receive/compaction;
/// metadata is validated and discarded with fixed, body-independent storage.
/// An error terminates the message: close the connection rather than retrying the input.
pub const ChunkedStreamDecoder = struct {
    const Phase = enum { size, data, data_cr, data_lf, trailers, done };
    pub const Error = error{ MalformedChunkedBody, BodyTooLarge };
    pub const Step = struct {
        consumed: usize,
        data: []const u8 = "",
        done: bool = false,
    };

    phase: Phase = .size,
    line: [max_chunk_line]u8 = undefined,
    line_len: usize = 0,
    line_cr: bool = false,
    remaining: usize = 0,
    total: usize = 0,
    metadata: usize = 0,

    /// Begin a new body after the previous consumer has retired. Only the parser
    /// state is reset: every line read is bounded by line_len and overwritten
    /// before becoming visible, so clearing the 8 KiB scratch buffer is unnecessary.
    pub fn reset(self: *ChunkedStreamDecoder) void {
        self.phase = .size;
        self.line_len = 0;
        self.line_cr = false;
        self.remaining = 0;
        self.total = 0;
        self.metadata = 0;
    }

    fn account(self: *ChunkedStreamDecoder) Error!void {
        if (self.metadata == max_chunk_metadata) return error.MalformedChunkedBody;
        self.metadata += 1;
    }

    /// Returns after one available payload segment or after exhausting metadata.
    /// `done` is true only after the final trailer terminator has validated. Bytes
    /// after `consumed` belong to the next message and must remain untouched.
    /// Keep the same body limit across calls; zero permits only an empty body.
    pub fn next(self: *ChunkedStreamDecoder, input: []const u8, limit: usize) Error!Step {
        var pos: usize = 0;
        while (pos < input.len) {
            switch (self.phase) {
                .size, .trailers => {
                    const byte = input[pos];
                    pos += 1;
                    try self.account();
                    if (self.line_cr) {
                        if (byte != '\n') return error.MalformedChunkedBody;
                        self.line_cr = false;
                        const line = self.line[0..self.line_len];
                        if (self.phase == .size) {
                            const size = chunkSize(line) orelse return error.MalformedChunkedBody;
                            if (self.total > limit or size > limit - self.total) {
                                return error.BodyTooLarge;
                            }
                            self.total += size;
                            self.remaining = size;
                            self.phase = if (size == 0) .trailers else .data;
                        } else if (line.len == 0) {
                            self.phase = .done;
                        } else {
                            const header = field(line) orelse return error.MalformedChunkedBody;
                            if (syntax.forbiddenTrailer(header.name, .request)) {
                                return error.MalformedChunkedBody;
                            }
                        }
                        self.line_len = 0;
                    } else if (byte == '\r') {
                        self.line_cr = true;
                    } else {
                        if (byte == '\n' or self.line_len == max_chunk_line) {
                            return error.MalformedChunkedBody;
                        }
                        self.line[self.line_len] = byte;
                        self.line_len += 1;
                    }
                },
                .data => {
                    const length = @min(self.remaining, input.len - pos);
                    self.remaining -= length;
                    if (self.remaining == 0) self.phase = .data_cr;
                    return .{ .consumed = pos + length, .data = input[pos..][0..length] };
                },
                .data_cr, .data_lf => {
                    const expected: u8 = if (self.phase == .data_cr) '\r' else '\n';
                    if (input[pos] != expected) return error.MalformedChunkedBody;
                    try self.account();
                    pos += 1;
                    self.phase = if (self.phase == .data_cr) .data_lf else .size;
                },
                .done => break,
            }
        }
        return .{ .consumed = pos, .done = self.phase == .done };
    }
};

/// Append-only input may move on reallocation, but must retain preceding bytes.
/// Completed chunks and partial metadata lines retain their scan position across recv calls.
/// No input memory is owned here.
pub const ChunkedDecoder = struct {
    const Phase = enum { size, data, trailers, done };

    phase: Phase = .size,
    pos: usize = 0,
    line_search_pos: usize = 0,
    pending: usize = 0,
    total: usize = 0,
    metadata: usize = 0,

    fn account(self: *ChunkedDecoder, amount: usize) bool {
        if (amount > max_chunk_metadata - self.metadata) {
            return false;
        }
        self.metadata += amount;
        return true;
    }

    /// Decode one chunked body (RFC 9112 §7.1), starting at the first chunk-size line.
    /// `max_body_size` is a byte limit, including when zero; extensions and trailers
    /// are validated but discarded.
    ///
    /// After `.incomplete`, retry with the same limit and the same bytes plus any
    /// new bytes. Allocation occurs only after the complete body has been validated.
    /// On `error.OutOfMemory`, retry with the same input and limit; no allocation is
    /// retained. After any other terminal result, start the next body with `.{}`.
    /// The caller owns the `.done` body and frees it with `gpa`.
    pub fn decode(
        self: *ChunkedDecoder,
        gpa: std.mem.Allocator,
        input: []const u8,
        max_body_size: usize,
    ) std.mem.Allocator.Error!ChunkedResult {
        if (self.pos > input.len or self.line_search_pos > input.len or
            self.total > max_body_size)
        {
            return .malformed;
        }
        while (true) {
            switch (self.phase) {
                .size, .trailers => {
                    const pending_line = input[self.pos..];
                    const search_end = @min(input.len, self.pos +| (max_chunk_line + 2));
                    const end = std.mem.indexOfPos(
                        u8,
                        input[0..search_end],
                        self.line_search_pos,
                        "\r\n",
                    ) orelse {
                        // A trailing CR may be the first byte of a split terminator.
                        const has_partial_crlf = std.mem.endsWith(u8, pending_line, "\r");
                        const content_bytes = pending_line.len - @intFromBool(has_partial_crlf);
                        if (content_bytes > max_chunk_line or
                            content_bytes + 2 > max_chunk_metadata - self.metadata)
                        {
                            return .malformed;
                        }
                        // Retain only a trailing CR as a possible split terminator.
                        self.line_search_pos = input.len - @intFromBool(has_partial_crlf);
                        return .incomplete;
                    };

                    const line = input[self.pos..end];
                    if (line.len > max_chunk_line or !self.account(line.len + 2)) {
                        return .malformed;
                    }
                    self.pos = end + 2;
                    self.line_search_pos = self.pos;
                    if (self.phase == .trailers) {
                        if (line.len == 0) {
                            self.phase = .done;
                        } else {
                            const h = field(line) orelse return .malformed;
                            if (syntax.forbiddenTrailer(h.name, .request)) {
                                return .malformed;
                            }
                        }
                    } else {
                        const size = chunkSize(line) orelse return .malformed;
                        if (size > max_body_size - self.total) {
                            return .body_too_large;
                        }
                        self.pending = size;
                        self.phase = if (size == 0) .trailers else .data;
                    }
                },
                .data => {
                    const available = input.len - self.pos;
                    if (self.pending > available or available - self.pending < 2) {
                        return .incomplete;
                    }
                    const end = self.pos + self.pending;
                    if (!std.mem.eql(u8, input[end..][0..2], "\r\n")) {
                        return .malformed;
                    }
                    if (!self.account(2)) {
                        return .malformed;
                    }
                    self.total += self.pending;
                    self.pos = end + 2;
                    self.line_search_pos = self.pos;
                    self.phase = .size;
                },
                .done => {
                    const body = try gpa.alloc(u8, self.total);
                    var read: usize = 0;
                    var written: usize = 0;
                    while (true) {
                        const end = std.mem.indexOfPos(u8, input, read, "\r\n").?;
                        const size = chunkSize(input[read..end]).?;
                        read = end + 2;
                        if (size == 0) {
                            break;
                        }
                        @memcpy(body[written..][0..size], input[read..][0..size]);
                        written += size;
                        read += size + 2;
                    }
                    return .{ .done = .{ .body = body, .consumed = self.pos } };
                },
            }
        }
    }
};

/// Decode from the first chunk-size line without retaining parsing state.
/// See `ChunkedDecoder.decode` for the byte limit, results and allocation contract.
pub fn decodeChunked(
    gpa: std.mem.Allocator,
    input: []const u8,
    max_body_size: usize,
) std.mem.Allocator.Error!ChunkedResult {
    var decoder: ChunkedDecoder = .{};
    return decoder.decode(gpa, input, max_body_size);
}

pub const Response = struct {
    status: std.http.Status = .ok,
    body: []const u8 = "",
    content_type: []const u8 = "text/plain; charset=utf-8",

    /// Extra response headers, written after the fixed headers.
    headers: []const Header = &.{},
    chunked: bool = false,
    body_length: ?u64 = null,
};

fn reason(status: std.http.Status) []const u8 {
    return switch (status) {
        .ok => "OK",
        .created => "Created",
        .no_content => "No Content",
        .partial_content => "Partial Content",
        .moved_permanently => "Moved Permanently",
        .found => "Found",
        .see_other => "See Other",
        .not_modified => "Not Modified",
        .temporary_redirect => "Temporary Redirect",
        .bad_request => "Bad Request",
        .unauthorized => "Unauthorized",
        .forbidden => "Forbidden",
        .not_found => "Not Found",
        .method_not_allowed => "Method Not Allowed",
        .conflict => "Conflict",
        .payload_too_large => "Payload Too Large",
        .range_not_satisfiable => "Range Not Satisfiable",
        .expectation_failed => "Expectation Failed",
        .internal_server_error => "Internal Server Error",
        .not_implemented => "Not Implemented",
        .service_unavailable => "Service Unavailable",
        .too_many_requests => "Too Many Requests",
        .bad_gateway => "Bad Gateway",
        .http_version_not_supported => "HTTP Version Not Supported",
        .gateway_timeout => "Gateway Timeout",
        else => "Unknown",
    };
}

pub fn bodyAllowed(status: std.http.Status) bool {
    return @backingInt(status) >= 200 and status != .no_content and status != .reset_content and
        status != .not_modified;
}

fn appendBytes(buf: []u8, pos: *usize, bytes: []const u8) error{NoSpaceLeft}!void {
    if (bytes.len > buf.len - pos.*) {
        return error.NoSpaceLeft;
    }
    @memcpy(buf[pos.*..][0..bytes.len], bytes);
    pos.* += bytes.len;
}

fn appendUnsigned(buf: []u8, pos: *usize, value: u64) error{NoSpaceLeft}!void {
    var digits: [20]u8 = undefined;
    var start = digits.len;
    var remaining = value;
    while (true) {
        start -= 1;
        digits[start] = '0' + @as(u8, @intCast(remaining % 10));
        remaining /= 10;
        if (remaining == 0) {
            break;
        }
    }
    try appendBytes(buf, pos, digits[start..]);
}

// Generate known prefixes from the existing phrases so wire text has a single source.
fn statusPrefix(status: std.http.Status) ?[]const u8 {
    inline for (comptime std.meta.tags(std.http.Status)) |known| {
        if (comptime !std.mem.eql(u8, reason(known), "Unknown")) {
            if (status == known) {
                return comptime std.fmt.comptimePrint(
                    "HTTP/1.1 {d} {s}\r\ncontent-type: ",
                    .{ @backingInt(known), reason(known) },
                );
            }
        }
    }
    return null;
}

/// Serialize `resp` into `buf`, returning the written slice.
/// - `error.NoSpaceLeft`: the response does not fit in `buf`.
/// - `error.InvalidHeader`: illegal field syntax, control characters, or reserved framing fields.
///
/// `head_only` is for HEAD requests: `content-length` still carries the real body length
/// (RFC 9110 section 9.3.2 requires HEAD headers to match the same GET), but no body bytes.
pub fn serialize(
    resp: Response,
    keep_alive: bool,
    head_only: bool,
    buf: []u8,
) error{ NoSpaceLeft, InvalidHeader }![]const u8 {
    if (!validValue(resp.content_type)) {
        return error.InvalidHeader;
    }
    for (resp.headers) |h| {
        if (!isToken(h.name) or !validValue(h.value)) {
            return error.InvalidHeader;
        }
        // Framing belongs to the runtime: conflicting headers can desynchronize clients.
        if (std.ascii.eqlIgnoreCase(h.name, "content-length") or
            std.ascii.eqlIgnoreCase(h.name, "transfer-encoding") or
            std.ascii.eqlIgnoreCase(h.name, "connection"))
        {
            return error.InvalidHeader;
        }
    }
    var pos: usize = 0;
    if (statusPrefix(resp.status)) |prefix| {
        try appendBytes(buf, &pos, prefix);
    } else {
        try appendBytes(buf, &pos, "HTTP/1.1 ");
        try appendUnsigned(buf, &pos, @backingInt(resp.status));
        try appendBytes(buf, &pos, " Unknown\r\ncontent-type: ");
    }
    try appendBytes(buf, &pos, resp.content_type);
    try appendBytes(buf, &pos, "\r\n");
    // 205 has no payload; an explicit zero length keeps persistent connections framed.
    if (resp.status == .reset_content) {
        try appendBytes(buf, &pos, "content-length: 0\r\n");
    } else if (bodyAllowed(resp.status)) {
        if (resp.chunked) {
            try appendBytes(buf, &pos, "transfer-encoding: chunked\r\n");
        } else {
            try appendBytes(buf, &pos, "content-length: ");
            try appendUnsigned(buf, &pos, resp.body_length orelse resp.body.len);
            try appendBytes(buf, &pos, "\r\n");
        }
    }
    try appendBytes(
        buf,
        &pos,
        if (keep_alive) "connection: keep-alive\r\n" else "connection: close\r\n",
    );
    // Write extra response headers (already checked for CRLF above)
    for (resp.headers) |h| {
        try appendBytes(buf, &pos, h.name);
        try appendBytes(buf, &pos, ": ");
        try appendBytes(buf, &pos, h.value);
        try appendBytes(buf, &pos, "\r\n");
    }
    // Blank line + body (HEAD writes only the blank line, no body bytes)
    if (buf.len - pos < 2) {
        return error.NoSpaceLeft;
    }
    if (!head_only and bodyAllowed(resp.status) and resp.body.len > buf.len - pos - 2) {
        return error.NoSpaceLeft;
    }
    buf[pos] = '\r';
    buf[pos + 1] = '\n';
    pos += 2;
    if (!head_only and bodyAllowed(resp.status)) {
        @memcpy(buf[pos .. pos + resp.body.len], resp.body);
        pos += resp.body.len;
    }
    return buf[0..pos];
}

test "status prefixes preserve complete wire bytes and every output capacity boundary" {
    const statuses = std.meta.tags(std.http.Status).* ++ [_]std.http.Status{
        @fromBackingInt(@intCast(0)),
        @fromBackingInt(@intCast(99)),
        @fromBackingInt(@intCast(299)),
        @fromBackingInt(@intCast(999)),
        @fromBackingInt(@intCast(1023)),
    };
    var expected_buffer: [256]u8 = undefined;
    var output: [256]u8 = undefined;
    for (statuses) |status| {
        for ([_]bool{ false, true }) |head_only| {
            for ([_]bool{ false, true }) |keep_alive| {
                const framing: []const u8 = if (status == .reset_content)
                    "content-length: 0\r\n"
                else if (bodyAllowed(status))
                    "content-length: 2\r\n"
                else
                    "";
                const expected = try std.fmt.bufPrint(
                    &expected_buffer,
                    "HTTP/1.1 {d} {s}\r\ncontent-type: text/plain; charset=utf-8\r\n{s}" ++
                        "connection: {s}\r\nx-test: value\r\n\r\n{s}",
                    .{
                        @backingInt(status),
                        reason(status),
                        framing,
                        if (keep_alive) "keep-alive" else "close",
                        if (!head_only and bodyAllowed(status)) "hi" else "",
                    },
                );
                const response: Response = .{
                    .status = status,
                    .body = "hi",
                    .headers = &.{.{ .name = "x-test", .value = "value" }},
                };
                const actual = try serialize(
                    response,
                    keep_alive,
                    head_only,
                    output[0..expected.len],
                );
                try std.testing.expectEqualStrings(expected, actual);

                for (0..expected.len) |capacity| {
                    @memset(&output, 0xa5);
                    try std.testing.expectError(
                        error.NoSpaceLeft,
                        serialize(response, keep_alive, head_only, output[0..capacity]),
                    );
                    try std.testing.expectEqual(@as(u8, 0xa5), output[capacity]);
                }
            }
        }
    }
}

test "invalid response headers take precedence over capacity without modifying output" {
    const responses = [_]Response{
        .{ .content_type = "text/plain\r\n" },
        .{ .headers = &.{.{ .name = "bad name", .value = "value" }} },
        .{ .headers = &.{.{ .name = "x-test", .value = "bad\x7fvalue" }} },
        .{ .headers = &.{.{ .name = "Content-Length", .value = "0" }} },
        .{ .headers = &.{.{ .name = "Transfer-Encoding", .value = "chunked" }} },
        .{ .headers = &.{.{ .name = "Connection", .value = "close" }} },
    };
    var output: [128]u8 = undefined;
    for (responses) |response| {
        for ([_]std.http.Status{ .ok, @fromBackingInt(@intCast(299)) }) |status| {
            var invalid = response;
            invalid.status = status;
            for (0..output.len + 1) |capacity| {
                @memset(&output, 0xa5);
                try std.testing.expectError(
                    error.InvalidHeader,
                    serialize(invalid, false, false, output[0..capacity]),
                );
                for (output) |byte| {
                    try std.testing.expectEqual(@as(u8, 0xa5), byte);
                }
            }
        }
    }
}

test "parses a complete GET request" {
    const raw = "GET /users/42?x=1 HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const result = parse(raw);
    try std.testing.expect(result == .request);
    const req = result.request;
    try std.testing.expectEqual(std.http.Method.GET, req.method);
    try std.testing.expectEqualStrings("/users/42?x=1", req.target);
    try std.testing.expectEqualStrings("/users/42", req.path);
    try std.testing.expectEqualStrings("HTTP/1.1", req.version);
    try std.testing.expect(req.keep_alive);
    try std.testing.expectEqualStrings("localhost", req.header("host").?);
    try std.testing.expectEqualStrings("localhost", req.header("HOST").?);
    try std.testing.expectEqualStrings("", req.body);
}
test "an incomplete head asks for more" {
    try std.testing.expect(parse("GET / HTTP/1.1\r\nHost: x\r\n") == .incomplete);
    try std.testing.expect(parse("GET / HT") == .incomplete);
}
test "a request with a body waits for the body, then surfaces it" {
    const head = "POST /submit HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\n";
    try std.testing.expect(parse(head ++ "hel") == .incomplete);
    const done = parse(head ++ "hello");
    try std.testing.expect(done == .request);
    try std.testing.expectEqual(std.http.Method.POST, done.request.method);
    try std.testing.expectEqualStrings("hello", done.request.body);
}
test "connection: close disables keep-alive even on HTTP/1.1" {
    const raw = "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
    try std.testing.expect(!parse(raw).request.keep_alive);
}
test "malformed request lines are rejected" {
    try std.testing.expect(parse("NOTAMETHOD / HTTP/1.1\r\n\r\n") == .malformed);
    try std.testing.expect(parse("GET / SPAM/1.1\r\n\r\n") == .malformed);
    try std.testing.expect(parse("GET /\r\n\r\n") == .malformed);
}
test "serializes a response with headers and body" {
    var buf: [256]u8 = undefined;
    const text = try serialize(
        .{ .body = "hi" },
        true,
        false,
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, text, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "content-length: 2\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "connection: keep-alive\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "\r\n\r\nhi"));
}

test "serialize writes the full unsigned content length" {
    var buf: [256]u8 = undefined;
    const text = try serialize(
        .{ .body_length = std.math.maxInt(u64) },
        true,
        true,
        &buf,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, text, "content-length: 18446744073709551615\r\n") != null,
    );
}

test "reset content suppresses payload and frames persistent connections" {
    var buffer: [256]u8 = undefined;
    const response = try serialize(
        .{
            .status = .reset_content,
            .body = "discard",
            .body_length = 99,
            .chunked = true,
        },
        true,
        false,
        &buffer,
    );
    try std.testing.expect(!bodyAllowed(.reset_content));
    try std.testing.expect(std.mem.indexOf(u8, response, "content-length: 0\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "transfer-encoding") == null);
    try std.testing.expect(std.mem.endsWith(u8, response, "\r\n\r\n"));
}

test "serializes standard gateway status phrases" {
    var buf: [256]u8 = undefined;
    const bad_gateway = try serialize(
        .{ .status = .bad_gateway },
        false,
        false,
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, bad_gateway, "HTTP/1.1 502 Bad Gateway\r\n"));
    const timeout = try serialize(
        .{ .status = .gateway_timeout },
        false,
        false,
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, timeout, "HTTP/1.1 504 Gateway Timeout\r\n"));
}
test "a not-found response says so" {
    var buf: [256]u8 = undefined;
    const text = try serialize(
        .{ .status = .not_found, .body = "nope" },
        false,
        false,
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, text, "HTTP/1.1 404 Not Found\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "connection: close\r\n") != null);
}
test "chunked transfer-encoding is detected" {
    const raw = "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n";
    const result = parse(raw);
    try std.testing.expect(result == .request);
    try std.testing.expect(result.request.chunked);
}
test "duplicate content-length is malformed" {
    const raw = "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello";
    try std.testing.expect(parse(raw) == .malformed);
}
test "parseWithLimit returns body_too_large when content-length exceeds limit" {
    const raw = "POST /submit HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n";
    try std.testing.expect(parseWithLimit(raw, 100) == .body_too_large);
    try std.testing.expect(parseWithLimit(raw, 2000) == .incomplete);
}
test "serialize writes extra response headers" {
    var buf: [512]u8 = undefined;
    const hdrs = [_]Header{
        .{ .name = "x-request-id", .value = "abc" },
        .{ .name = "cache-control", .value = "no-cache" },
    };

    const text = try serialize(
        .{ .body = "ok", .headers = &hdrs },
        false,
        false,
        &buf,
    );
    try std.testing.expect(std.mem.indexOf(u8, text, "x-request-id: abc\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "cache-control: no-cache\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "\r\n\r\nok"));
}

test "serialize rejects response header CRLF injection" {
    var buf: [512]u8 = undefined;

    const evil = "abc\r\nX-Injected: pwned\r\n\r\nHTTP/1.1 200 OK";
    const cases = [_]Response{
        .{
            .body = "ok",
            .headers = &.{.{ .name = "x-user", .value = evil }},
        },
        .{
            .body = "ok",
            .headers = &.{.{ .name = "x-user\r\nX-Injected: 1", .value = "v" }},
        },
        .{
            .body = "ok",
            .headers = &.{.{ .name = "x-user", .value = "a\nb" }},
        },
        .{ .body = "ok", .content_type = "text/plain\r\nX-Injected: 1" },
    };
    for (cases) |r| {
        try std.testing.expectError(error.InvalidHeader, serialize(
            r,
            false,
            false,
            &buf,
        ));
    }

    // Positive case: CRLF inside the body is legal (not a header) and must not be rejected.
    const ok_text = try serialize(
        .{ .body = "line1\r\nline2\n" },
        false,
        false,
        &buf,
    );
    try std.testing.expect(std.mem.endsWith(u8, ok_text, "\r\n\r\nline1\r\nline2\n"));
}

// HEAD semantics (RFC 9110 section 9.3.2): headers match the same GET (including the real
// content-length), but no body bytes are written. If `head_only` is ignored, the last assertion
test "serialize head_only preserves content-length without a body" {
    var buf: [256]u8 = undefined;
    const resp = Response{ .body = "hello world" };

    const get_text = try serialize(
        resp,
        true,
        false,
        &buf,
    );
    try std.testing.expect(std.mem.endsWith(u8, get_text, "\r\n\r\nhello world"));

    const head_text = try serialize(
        resp,
        true,
        true,
        &buf,
    );
    // content-length must be the real body length (11), not 0.
    try std.testing.expect(std.mem.indexOf(u8, head_text, "content-length: 11\r\n") != null);
    // Ends with a blank line; not a single body byte is written.
    try std.testing.expect(std.mem.endsWith(u8, head_text, "\r\n\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, head_text, "hello") == null);
    // Header part is identical to GET (only the body is missing).
    try std.testing.expect(std.mem.startsWith(u8, get_text, head_text));
}

test "decodeChunked decodes a basic body" {
    const gpa = std.testing.allocator;
    // "Wiki" + "pedia" + " in\r\n\r\nchunks."
    const raw = "4\r\nWiki\r\n5\r\npedia\r\nE\r\n in\r\n\r\nchunks.\r\n0\r\n\r\n";
    const r = try decodeChunked(gpa, raw, 1024 * 1024);
    try std.testing.expect(r == .done);
    defer gpa.free(r.done.body);
    try std.testing.expectEqualStrings("Wikipedia in\r\n\r\nchunks.", r.done.body);
    try std.testing.expectEqual(raw.len, r.done.consumed);
}

test "decodeChunked skips chunk extensions and trailers" {
    const gpa = std.testing.allocator;
    // Chunk length with extension parameters and a trailing trailer header
    const raw = "5;name=value\r\nhello\r\n0\r\nX-Checksum: abc\r\n\r\n";
    const r = try decodeChunked(gpa, raw, 1024);
    try std.testing.expect(r == .done);
    defer gpa.free(r.done.body);
    try std.testing.expectEqualStrings("hello", r.done.body);
    try std.testing.expectEqual(raw.len, r.done.consumed);
}

test "decodeChunked handles an empty body" {
    const gpa = std.testing.allocator;
    const raw = "0\r\n\r\n";
    const r = try decodeChunked(gpa, raw, 1024);
    try std.testing.expect(r == .done);
    defer gpa.free(r.done.body);
    try std.testing.expectEqual(@as(usize, 0), r.done.body.len);
    try std.testing.expectEqual(@as(usize, 5), r.done.consumed);
}

test "decodeChunked accepts mixed-case hexadecimal" {
    const gpa = std.testing.allocator;
    // a = 10 bytes; uppercase A must also be accepted
    const raw = "A\r\n0123456789\r\n0\r\n\r\n";
    const r = try decodeChunked(gpa, raw, 1024);
    try std.testing.expect(r == .done);
    defer gpa.free(r.done.body);
    try std.testing.expectEqualStrings("0123456789", r.done.body);
}

test "decodeChunked returns incomplete without allocating" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const gpa = failing.allocator();
    const prefixes = [_][]const u8{ "5", "5\r\nhel", "5\r\nhello", "0\r\n" };

    for (prefixes) |prefix| {
        try std.testing.expect((try decodeChunked(gpa, prefix, 1024)) == .incomplete);
    }
}

test "decodeChunked rejects malformed input" {
    const gpa = std.testing.allocator;
    // Non-hexadecimal chunk length
    const invalid_size = try decodeChunked(gpa, "zz\r\nhello\r\n0\r\n\r\n", 1024);
    try std.testing.expect(invalid_size == .malformed);

    const missing_separator = try decodeChunked(gpa, "5\r\nhelloXX0\r\n\r\n", 1024);
    try std.testing.expect(missing_separator == .malformed);
}

test "decodeChunked enforces its body limit" {
    const gpa = std.testing.allocator;
    // Two 10-byte chunks with a limit of 15, so the second chunk exceeds the limit
    const raw = "A\r\n0123456789\r\nA\r\n0123456789\r\n0\r\n\r\n";
    try std.testing.expect((try decodeChunked(gpa, raw, 15)) == .body_too_large);
    // Limit is just enough
    const ok = try decodeChunked(gpa, raw, 20);
    try std.testing.expect(ok == .done);
    defer gpa.free(ok.done.body);
    try std.testing.expectEqual(@as(usize, 20), ok.done.body.len);
}

test "chunk decoding distinguishes allocation failure from the body limit" {
    const wire = "5\r\nhello\r\n0\r\n\r\n";
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const gpa = failing.allocator();
    try std.testing.expect((try decodeChunked(gpa, wire, 4)) == .body_too_large);
    try std.testing.expectError(error.OutOfMemory, decodeChunked(gpa, wire, 5));

    var decoder: ChunkedDecoder = .{};
    try std.testing.expectError(error.OutOfMemory, decoder.decode(gpa, wire, 5));
    const result = try decoder.decode(std.testing.allocator, wire, 5);
    try std.testing.expect(result == .done);
    defer std.testing.allocator.free(result.done.body);

    try std.testing.expectEqualStrings("hello", result.done.body);
    try std.testing.expectEqual(wire.len, result.done.consumed);
}

test "decodeChunked returns an allocation the caller can free" {
    const gpa = std.testing.allocator;
    // Freeing the returned slice requires its length to match the allocation.
    const raw = "3\r\nabc\r\n3\r\ndef\r\n0\r\n\r\n";
    const r = try decodeChunked(gpa, raw, 1024);
    try std.testing.expect(r == .done);
    try std.testing.expectEqualStrings("abcdef", r.done.body);
    gpa.free(r.done.body); // a length mismatch panics here
}

test "request framing rejects ambiguity and invalid syntax" {
    const heads = [_][]const u8{
        "Content-Length: 0\r\nTransfer-Encoding: chunked\r\n",
        "Transfer-Encoding: chunked\r\nContent-Length: 0\r\n",
        "Transfer-Encoding: gzip\r\n",
        "Transfer-Encoding: gzip, chunked\r\n",
        "Transfer-Encoding: chunked, chunked\r\n",
        "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n",
        "Content-Length: 1\r\nContent-Length: 1\r\n",
        "Content-Length: 1, 1\r\n",
        "Content-Length: +1\r\n",
        "Content-Length: -1\r\n",
        "Content-Length: 1_0\r\n",
        "Content-Length: 0x10\r\n",
        "Content-Length: 18446744073709551616\r\n",
        "Content-Length : 0\r\n",
        " Transfer-Encoding: chunked\r\n",
        "X : a\r\n",
        ": a\r\n",
        "X(a): b\r\n",
        "X: a\x00b\r\n",
        "X: a\nb\r\n",
        "X: a\rb\r\n",
        "X: a\x7fb\r\n",
        "X: first\r\n second\r\n",
        "Host: second\r\n",
        "Connection: content-length\r\n",
        "Connection: host\r\n",
        "Connection: close,,keep-alive\r\n",
    };
    var buffer: [1024]u8 = undefined;
    for (heads) |head| {
        const request = try std.fmt.bufPrint(
            &buffer,
            "POST / HTTP/1.1\r\nHost: x\r\n{s}\r\n",
            .{head},
        );
        try std.testing.expect(parse(request) == .malformed);
    }

    const requests = [_][]const u8{
        "GET / HTTP/1.1\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: \r\n\r\n",
        "GET / HTTP/1.1\r\nHost: x,y\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: x y\r\n\r\n",
        "GET / HTTP/2.0\r\nHost: x\r\n\r\n",
        "GET / HTTP/1.10\r\nHost: x\r\n\r\n",
        "GET  HTTP/1.1\r\nHost: x\r\n\r\n",
        "GET /bad#fragment HTTP/1.1\r\nHost: x\r\n\r\n",
        "GET /bad\tpath HTTP/1.1\r\nHost: x\r\n\r\n",
        "GET http://x/ HTTP/1.1\r\nHost: x\r\n\r\n",
        "GET / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n",
    };
    for (requests) |request| {
        try std.testing.expect(parse(request) == .malformed);
    }
}

test "request boundary and connection token lists are exact" {
    const wire = "POST /a HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\nConnection: keep-alive, CLOSE\r\n\r\nabc";
    const pipeline = wire ++ "GET /b HTTP/1.1\r\nHost: x\r\n\r\n";
    for (0..wire.len) |n| {
        try std.testing.expect(parse(wire[0..n]) == .incomplete);
    }
    const request = parse(pipeline).request;
    try std.testing.expectEqual(wire.len, request.consumed);
    try std.testing.expectEqualStrings("abc", request.body);
    try std.testing.expect(!request.keep_alive);
    try std.testing.expectEqualStrings("/b", parse(pipeline[request.consumed..]).request.path);
    const huge = "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 18446744073709551615\r\n\r\n";
    if (@bitSizeOf(usize) == 64) {
        try std.testing.expect(parse(huge) == .incomplete);
    }
    try std.testing.expect(parseWithLimit(huge, 1) == .body_too_large or @bitSizeOf(usize) != 64);
    try std.testing.expect(parse("OPTIONS * HTTP/1.1\r\nHost: x\r\n\r\n") == .request);
    try std.testing.expect(parse("GET / HTTP/1.0\r\n\r\n") == .request);
    try std.testing.expect(
        parse(
            "POST / HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 9\r\n\r\n",
        ) == .expectation_failed,
    );
}

test "completed and partial request heads obey the same limit" {
    const buffer = try std.testing.allocator.alloc(u8, max_head + 1);
    defer std.testing.allocator.free(buffer);
    @memset(buffer, 'x');
    const prefix = "GET / HTTP/1.1\r\nHost: x\r\nX: ";
    @memcpy(buffer[0..prefix.len], prefix);
    @memcpy(buffer[max_head - 4 .. max_head], "\r\n\r\n");
    try std.testing.expect(parse(buffer[0..max_head]) == .request);
    @memset(buffer[max_head - 4 ..], 'x');
    @memcpy(buffer[max_head - 3 ..][0..4], "\r\n\r\n");
    try std.testing.expect(parse(buffer) == .malformed);
    @memset(buffer[max_head - 3 ..], 'x');
    try std.testing.expect(parse(buffer) == .malformed);
}

test "chunk syntax and trailers reject alternate message boundaries" {
    const cases = [_][]const u8{
        "+1\r\na\r\n0\r\n\r\n",           " 1\r\na\r\n0\r\n\r\n",
        "1 \r\na\r\n0\r\n\r\n",           "0x1\r\na\r\n0\r\n\r\n",
        "1_0\r\n",                        "1;\r\na\r\n0\r\n\r\n",
        "1;name=\r\na\r\n0\r\n\r\n",      "1;name=\"unterminated\r\na\r\n0\r\n\r\n",
        "0\r\nContent-Length: 1\r\n\r\n", "0\r\nTransfer-Encoding: chunked\r\n\r\n",
        "0\r\nHost: other\r\n\r\n",       "0\r\nAuthorization: secret\r\n\r\n",
        "0\r\nBroken trailer\r\n\r\n",    "0\r\nX : a\r\n\r\n",
        "0\r\n X: a\r\n\r\n",
    };
    for (cases) |wire| {
        const result = try decodeChunked(std.testing.allocator, wire, 1024);
        try std.testing.expect(result == .malformed);
    }

    if (@bitSizeOf(usize) == 64) {
        const large_chunk = "ffffffffffffffff\r\n";
        const bounded = try decodeChunked(std.testing.allocator, large_chunk, 1024);
        try std.testing.expect(bounded == .body_too_large);

        const unbounded = try decodeChunked(
            std.testing.allocator,
            large_chunk,
            std.math.maxInt(usize),
        );
        try std.testing.expect(unbounded == .incomplete);
    }
}

test "incremental chunk boundaries preserve trailers and pipelined tail" {
    const wire = "1 ; x=\"a;\\\"b\";flag\r\na\r\n2\r\nbc\r\n0\r\nX-Checksum: ok\r\n\r\n";
    var decoder: ChunkedDecoder = .{};
    for (0..wire.len) |n| {
        const result = try decoder.decode(std.testing.allocator, wire[0..n], 3);
        try std.testing.expect(result == .incomplete);
    }
    const result = try decoder.decode(std.testing.allocator, wire ++ "GET /next", 3);
    try std.testing.expect(result == .done);
    defer std.testing.allocator.free(result.done.body);
    try std.testing.expectEqualStrings("abc", result.done.body);
    try std.testing.expectEqual(wire.len, result.done.consumed);
}

test "chunk and trailer lines at the width limit accept split CRLF" {
    const allocator = std.testing.allocator;
    const size_prefix = "1;label=";
    const size_line = size_prefix ++ @as([max_chunk_line - size_prefix.len]u8, @splat('a'));
    const trailer_prefix = "X-Checksum: ";
    const trailer_line = trailer_prefix ++
        @as([max_chunk_line - trailer_prefix.len]u8, @splat('b'));
    const body = size_line ++ "\r\nx\r\n0\r\n";
    const wire = body ++ trailer_line ++ "\r\n\r\n";

    var decoder: ChunkedDecoder = .{};
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    for (0..wire.len) |n| {
        const partial = try decoder.decode(failing.allocator(), wire[0..n], 1);
        try std.testing.expect(partial == .incomplete);
    }
    try std.testing.expectError(error.OutOfMemory, decoder.decode(failing.allocator(), wire, 1));

    const result = try decoder.decode(allocator, wire, 1);
    try std.testing.expect(result == .done);
    defer allocator.free(result.done.body);

    try std.testing.expectEqualStrings("x", result.done.body);
    try std.testing.expectEqual(wire.len, result.done.consumed);
}

test "fragmented chunk lines reject content beyond their width limit" {
    const size_prefix = "1;label=";
    const size_line = size_prefix ++
        @as([max_chunk_line + 1 - size_prefix.len]u8, @splat('a'));
    const trailer_prefix = "0\r\nX: ";
    const trailer_line = trailer_prefix ++
        @as([max_chunk_line + 1 - 3]u8, @splat('a'));
    for ([_][]const u8{ size_line, trailer_line }) |wire| {
        var decoder: ChunkedDecoder = .{};
        for (0..wire.len) |n| {
            const partial = try decoder.decode(std.testing.allocator, wire[0..n], 1);
            try std.testing.expect(partial == .incomplete);
        }
        const result = try decoder.decode(std.testing.allocator, wire, 1);
        try std.testing.expect(result == .malformed);
    }
}

test "fragmented trailers enforce the exact cumulative metadata limit" {
    const buffer = try std.testing.allocator.alloc(u8, max_chunk_metadata + 1);
    defer std.testing.allocator.free(buffer);
    @memcpy(buffer[0..3], "0\r\n");
    var pos: usize = 3;
    while (max_chunk_metadata - pos > max_chunk_line + 4) {
        @memcpy(buffer[pos..][0..3], "X: ");
        @memset(buffer[pos + 3 ..][0 .. max_chunk_line - 3], 'a');
        @memcpy(buffer[pos + max_chunk_line ..][0..2], "\r\n");
        pos += max_chunk_line + 2;
    }
    @memcpy(buffer[pos..][0..3], "X: ");
    @memset(buffer[pos + 3 .. max_chunk_metadata - 4], 'a');
    @memcpy(buffer[max_chunk_metadata - 4 ..][0..4], "\r\n\r\n");

    var decoder: ChunkedDecoder = .{};
    for (0..max_chunk_metadata) |n| {
        const partial = try decoder.decode(std.testing.allocator, buffer[0..n], 0);
        try std.testing.expect(partial == .incomplete);
    }
    const result = try decoder.decode(std.testing.allocator, buffer[0..max_chunk_metadata], 0);
    try std.testing.expect(result == .done);
    defer std.testing.allocator.free(result.done.body);
    try std.testing.expectEqual(@as(usize, 0), result.done.body.len);
    try std.testing.expectEqual(max_chunk_metadata, result.done.consumed);

    decoder = .{};
    buffer[max_chunk_metadata - 4] = 'a';
    @memcpy(buffer[max_chunk_metadata - 3 ..][0..4], "\r\n\r\n");
    var oversized: ChunkedResult = .incomplete;
    for (0..buffer.len + 1) |n| {
        oversized = try decoder.decode(std.testing.allocator, buffer[0..n], 0);
        if (oversized != .incomplete) break;
    }
    try std.testing.expect(oversized == .malformed);
}

test "chunk metadata is bounded even with unlimited body size" {
    const buffer = try std.testing.allocator.alloc(u8, 2 * max_chunk_metadata + 64);
    defer std.testing.allocator.free(buffer);
    @memset(buffer, 'a');
    const line_result = try decodeChunked(
        std.testing.allocator,
        buffer[0 .. max_chunk_line + 1],
        std.math.maxInt(usize),
    );
    try std.testing.expect(line_result == .malformed);
    const chunk = "1\r\na\r\n";
    var pos: usize = 0;
    while (pos + chunk.len <= buffer.len - 5) : (pos += chunk.len) {
        @memcpy(buffer[pos..][0..chunk.len], chunk);
    }
    @memcpy(buffer[pos..][0..5], "0\r\n\r\n");
    const metadata_result = try decodeChunked(
        std.testing.allocator,
        buffer[0 .. pos + 5],
        std.math.maxInt(usize),
    );
    try std.testing.expect(metadata_result == .malformed);
}

fn checkFuzzInput(_: void, bytes: []const u8) !void {
    const input = bytes[0..@min(bytes.len, 4096)];
    const parsed = parseWithLimit(input, 4096);
    if (parsed == .request) {
        const request = parsed.request;
        try std.testing.expect(request.consumed <= input.len);
        try std.testing.expect(request.body.len <= 4096);
        try std.testing.expect(request.head.len <= max_head);
        const again = parseWithLimit(input[0..request.consumed], 4096);
        try std.testing.expect(again == .request);
        try std.testing.expectEqual(request.consumed, again.request.consumed);
        try std.testing.expectEqualStrings(request.body, again.request.body);
    }

    const whole = try decodeChunked(std.testing.allocator, input, 4096);
    defer if (whole == .done) {
        std.testing.allocator.free(whole.done.body);
    };
    var decoder: ChunkedDecoder = .{};
    var fragmented: ChunkedResult = .incomplete;
    var end: usize = 0;
    while (fragmented == .incomplete and end < input.len) {
        end = @min(input.len, end + 7);
        fragmented = try decoder.decode(std.testing.allocator, input[0..end], 4096);
    }
    if (input.len == 0) {
        fragmented = try decoder.decode(std.testing.allocator, input, 4096);
    }
    defer if (fragmented == .done) {
        std.testing.allocator.free(fragmented.done.body);
    };
    try std.testing.expectEqual(std.meta.activeTag(whole), std.meta.activeTag(fragmented));
    if (whole == .done and fragmented == .done) {
        try std.testing.expect(whole.done.consumed <= input.len);
        try std.testing.expect(whole.done.body.len <= 4096);
        try std.testing.expectEqual(whole.done.consumed, fragmented.done.consumed);
        try std.testing.expectEqualSlices(u8, whole.done.body, fragmented.done.body);
    }
}

fn fuzzHttp(_: void, smith: *std.testing.Smith) !void {
    var buffer: [4096]u8 = undefined;
    try checkFuzzInput({}, buffer[0..smith.slice(&buffer)]);
}

test "streaming decoder reset discards partial metadata and previous body limits" {
    var decoder: ChunkedStreamDecoder = .{};
    _ = try decoder.next("abcdef;old=metadata\r", std.math.maxInt(usize));
    decoder.reset();
    const payload = try decoder.next("1\r\nz", 1);
    try std.testing.expectEqualStrings("z", payload.data);
    const end = try decoder.next("\r\n0\r\n\r\nGET /next", 1);
    try std.testing.expect(end.done);
    try std.testing.expectEqual(@as(usize, 7), end.consumed);

    decoder.reset();
    try std.testing.expect((try decoder.next("0\r\n\r\n", 0)).done);
    decoder.reset();
    try std.testing.expectError(error.BodyTooLarge, decoder.next("2\r\n", 1));
    decoder.reset();
    try std.testing.expect((try decoder.next("0\r\n\r\n", 0)).done);
}

test "streaming chunks accept every fragment boundary and preserve pipelined bytes" {
    const body = "3;foo=\"a;b\"\r\na\x00b\r\n2\r\ncd\r\n0\r\nX-Digest: yes\r\n\r\n";
    const wire = body ++ "GET /next HTTP/1.1\r\n\r\n";
    for (1..wire.len + 1) |fragment| {
        var decoder: ChunkedStreamDecoder = .{};
        var decoded: std.ArrayListUnmanaged(u8) = .empty;
        defer decoded.deinit(std.testing.allocator);
        var offset: usize = 0;
        var done = false;
        while (offset < wire.len and !done) {
            const end = @min(wire.len, offset + fragment);
            const step = try decoder.next(wire[offset..end], 5);
            try std.testing.expect(step.consumed != 0 or step.done);
            try decoded.appendSlice(std.testing.allocator, step.data);
            offset += step.consumed;
            done = step.done;
        }
        try std.testing.expect(done);
        try std.testing.expectEqual(body.len, offset);
        try std.testing.expectEqualStrings("a\x00bcd", decoded.items);
    }
}

test "streaming chunks bound metadata and reject malformed framing before final" {
    const malformed = [_][]const u8{
        "1\na\r\n0\r\n\r\n",
        "1\rxa",
        "1\r\naX",
        "1\r\na\rx",
        "z\r\n",
        "1;bad=\"unterminated\r\na\r\n",
        "0\r\nContent-Length: 1\r\n\r\n",
        "0\r\nTransfer-Encoding: chunked\r\n\r\n",
        "0\r\n Bad: x\r\n\r\n",
        "0\r\nX-Bad: a\x00b\r\n\r\n",
        "fffffffffffffffff\r\n",
    };
    for (malformed) |wire| {
        var decoder: ChunkedStreamDecoder = .{};
        var offset: usize = 0;
        var rejected = false;
        while (offset < wire.len) {
            const step = decoder.next(wire[offset..][0..1], 64) catch |err| {
                try std.testing.expectEqual(error.MalformedChunkedBody, err);
                rejected = true;
                break;
            };
            try std.testing.expect(!step.done);
            offset += step.consumed;
        }
        try std.testing.expect(rejected);
    }

    var long_line: ChunkedStreamDecoder = .{};
    const byte = "f";
    for (0..max_chunk_line) |_| _ = try long_line.next(byte, 64);
    try std.testing.expectError(error.MalformedChunkedBody, long_line.next(byte, 64));

    var metadata: ChunkedStreamDecoder = .{};
    while (metadata.metadata + 5 <= max_chunk_metadata) {
        var offset: usize = 0;
        const chunk = "1\r\na\r\n";
        while (offset < chunk.len) {
            const step = try metadata.next(chunk[offset..], std.math.maxInt(usize));
            offset += step.consumed;
        }
    }
    try std.testing.expectError(
        error.MalformedChunkedBody,
        metadata.next("0\r\n\r\n", std.math.maxInt(usize)),
    );
}

test "streaming chunks apply cumulative payload limits and require final trailer CRLF" {
    var decoder: ChunkedStreamDecoder = .{};
    const first = try decoder.next("2\r\nab\r\n", 3);
    try std.testing.expectEqualStrings("ab", first.data);
    _ = try decoder.next("\r\n", 3);
    try std.testing.expectError(error.BodyTooLarge, decoder.next("2\r\n", 3));

    var empty: ChunkedStreamDecoder = .{};
    try std.testing.expect((try empty.next("0\r\n\r\nNEXT", 0)).done);
    var forbidden: ChunkedStreamDecoder = .{};
    try std.testing.expectError(error.BodyTooLarge, forbidden.next("1\r\n", 0));
    const incomplete = [_][]const u8{ "", "1\r", "1\r\na", "1\r\na\r", "0\r\n", "0\r\nX: a\r\n\r" };
    for (incomplete) |wire| {
        var truncated: ChunkedStreamDecoder = .{};
        var offset: usize = 0;
        while (offset < wire.len) {
            const step = try truncated.next(wire[offset..], 8);
            try std.testing.expect(!step.done);
            offset += step.consumed;
        }
        try std.testing.expect(!(try truncated.next("", 8)).done);
    }
}

test "fuzz HTTP and incremental chunk boundaries" {
    try std.testing.fuzz({}, fuzzHttp, .{ .corpus = &.{
        "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabcGET /next HTTP/1.1\r\nHost: x\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        "3\r\nabc\r\n0\r\nX-Checksum: ok\r\n\r\nGET /next",
        "1 ; x=\"a;b\"\r\na\r\n0\r\n\r\n",
        "ffffffffffffffff\r\n",
        "0\r\nContent-Length: 1\r\n\r\n",
    } });
}
