//! Incrementally validate a buffered upstream response before forwarding any bytes.

const std = @import("std");
const syntax = @import("../http_syntax.zig");

const Error = error{InvalidResponse};
const max_head = 64 * 1024;

/// Feed the same append-only response buffer, with an unchanged head_only value.
/// Only offsets are retained, so the caller may reallocate the buffer between calls.
/// Discard or reset the parser after an error. The caller bounds total response bytes,
/// including chunk-size lines and trailers; each informational or final head is limited to 64 KiB.
pub const Parser = struct {
    const Phase = enum {
        status,
        fields,
        fixed_body,
        eof_body,
        chunk_size,
        chunk_data,
        chunk_crlf,
        trailers,
        done,
        invalid,
    };

    phase: Phase = .status,
    offset: usize = 0,
    scan: usize = 0,
    seen_len: usize = 0,
    head_start: usize = 0,
    status: u16 = 0,
    http10: bool = false,
    length: ?usize = null,
    chunked: bool = false,
    chunk_size: usize = 0,
    trailer_start: usize = 0,

    pub fn complete(self: *Parser, bytes: []const u8, eof: bool, head_only: bool) Error!bool {
        errdefer self.phase = .invalid;
        if (bytes.len < self.seen_len or self.phase == .invalid) {
            return error.InvalidResponse;
        }
        self.seen_len = bytes.len;

        while (true) {
            switch (self.phase) {
                .status => {
                    const line = try self.headLine(bytes) orelse return pending(eof);
                    try self.readStatus(line);
                    self.phase = .fields;
                },
                .fields => {
                    const line = try self.headLine(bytes) orelse return pending(eof);
                    if (line.len != 0) {
                        try self.readField(line);
                        continue;
                    }
                    try self.finishHead(head_only);
                },
                .fixed_body => {
                    const actual = bytes.len - self.offset;
                    const length = self.length.?;
                    if (actual > length) {
                        return error.InvalidResponse;
                    }
                    if (actual < length) {
                        return pending(eof);
                    }
                    self.offset = bytes.len;
                    self.phase = .done;
                },
                .eof_body => {
                    if (!eof) {
                        return false;
                    }
                    self.offset = bytes.len;
                    self.phase = .done;
                },
                .chunk_size => {
                    const line = self.nextLine(bytes) orelse return pending(eof);
                    self.chunk_size = syntax.chunkSize(line) orelse return error.InvalidResponse;
                    // A 205 may use chunked framing only to delimit zero content.
                    if (self.status == 205 and self.chunk_size != 0) {
                        return error.InvalidResponse;
                    }
                    if (self.chunk_size == 0) {
                        self.trailer_start = self.offset;
                        self.phase = .trailers;
                    } else {
                        self.phase = .chunk_data;
                    }
                },
                .chunk_data => {
                    if (self.chunk_size > bytes.len - self.offset) {
                        return pending(eof);
                    }
                    self.offset += self.chunk_size;
                    self.scan = self.offset;
                    self.phase = .chunk_crlf;
                },
                .chunk_crlf => {
                    if (bytes.len - self.offset < 2) {
                        return pending(eof);
                    }
                    if (!std.mem.eql(u8, bytes[self.offset..][0..2], "\r\n")) {
                        return error.InvalidResponse;
                    }
                    self.offset += 2;
                    self.scan = self.offset;
                    self.phase = .chunk_size;
                },
                .trailers => {
                    const line = self.nextLine(bytes) orelse return pending(eof);
                    if (line.len == 0) {
                        self.phase = .done;
                        continue;
                    }
                    const field = syntax.field(line) orelse return error.InvalidResponse;
                    if (syntax.forbiddenTrailer(field.name, .response)) {
                        return error.InvalidResponse;
                    }
                },
                .done => {
                    if (bytes.len != self.offset) {
                        return error.InvalidResponse;
                    }
                    return true;
                },
                .invalid => return error.InvalidResponse,
            }
        }
    }

    fn pending(eof: bool) Error!bool {
        return if (eof) error.InvalidResponse else false;
    }

    // Keep the last unpaired byte for a CRLF split across receives. Completed
    // lines are validated once; incomplete lines resume at their last scan offset.
    fn nextLine(self: *Parser, bytes: []const u8) ?[]const u8 {
        while (bytes.len - self.scan >= 2) : (self.scan += 1) {
            if (bytes[self.scan] == '\r' and bytes[self.scan + 1] == '\n') {
                const line = bytes[self.offset..self.scan];
                self.offset = self.scan + 2;
                self.scan = self.offset;
                return line;
            }
        }
        return null;
    }

    fn headLine(self: *Parser, bytes: []const u8) Error!?[]const u8 {
        const available = @min(bytes.len - self.head_start, max_head);
        const limited = bytes[0 .. self.head_start + available];
        if (self.nextLine(limited)) |line| {
            return line;
        }
        if (available == max_head) {
            return error.InvalidResponse;
        }
        return null;
    }

    fn readStatus(self: *Parser, line: []const u8) Error!void {
        if (line.len < 12 or (!std.mem.startsWith(u8, line, "HTTP/1.1 ") and
            !std.mem.startsWith(u8, line, "HTTP/1.0 ")) or (line.len > 12 and line[12] != ' '))
        {
            return error.InvalidResponse;
        }
        for (line[9..12]) |c| {
            if (!std.ascii.isDigit(c)) {
                return error.InvalidResponse;
            }
        }
        if (!syntax.validValue(line[12..])) {
            return error.InvalidResponse;
        }
        self.status = std.fmt.parseInt(u16, line[9..12], 10) catch return error.InvalidResponse;
        if (self.status < 100 or self.status > 599 or self.status == 101) {
            return error.InvalidResponse;
        }
        self.http10 = std.mem.startsWith(u8, line, "HTTP/1.0 ");
        self.length = null;
        self.chunked = false;
    }

    fn readField(self: *Parser, line: []const u8) Error!void {
        const field = syntax.field(line) orelse return error.InvalidResponse;
        if (std.ascii.eqlIgnoreCase(field.name, "content-length")) {
            if (self.length != null) {
                return error.InvalidResponse;
            }
            self.length = syntax.decimal(field.value) orelse return error.InvalidResponse;
        }
        if (std.ascii.eqlIgnoreCase(field.name, "transfer-encoding")) {
            if (self.chunked or !std.ascii.eqlIgnoreCase(field.value, "chunked")) {
                return error.InvalidResponse;
            }
            self.chunked = true;
        }
    }

    fn finishHead(self: *Parser, head_only: bool) Error!void {
        if (self.chunked and (self.length != null or self.http10)) {
            return error.InvalidResponse;
        }
        // Informational and 204 responses cannot carry framing fields.
        if ((self.status < 200 or self.status == 204) and
            (self.chunked or self.length != null))
        {
            return error.InvalidResponse;
        }
        if (self.status == 205 and self.length != null and self.length.? != 0) {
            return error.InvalidResponse;
        }
        if (self.status < 200) {
            self.head_start = self.offset;
            self.phase = .status;
        } else if (head_only or self.status == 204 or self.status == 304 or
            (self.status == 205 and !self.chunked))
        {
            self.phase = .done;
        } else if (self.chunked) {
            self.phase = .chunk_size;
        } else if (self.length != null) {
            self.phase = .fixed_body;
        } else {
            self.phase = .eof_body;
        }
    }
};

/// Validate a response provided in one call. Use Parser across successive receives.
pub fn complete(bytes: []const u8, eof: bool, head_only: bool) Error!bool {
    var parser: Parser = .{};
    return parser.complete(bytes, eof, head_only);
}

/// Return the trailer offset only after the entire chunked body validates.
/// An incomplete body returns null unless eof makes truncation an error.
pub fn chunkTrailers(body: []const u8, eof: bool) Error!?usize {
    var parser: Parser = .{ .phase = .chunk_size };
    return if (try parser.complete(body, eof, false)) parser.trailer_start else null;
}

test "fixed-length responses wait for the declared body and reject truncation" {
    const head = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n";
    try std.testing.expect(!(try complete(head ++ "ab", false, false)));
    try std.testing.expectError(error.InvalidResponse, complete(head ++ "ab", true, false));
    try std.testing.expect(try complete(head ++ "abc", false, false));
    try std.testing.expectError(error.InvalidResponse, complete(head ++ "abcd", false, false));
}

test "chunked responses require the terminating chunk and trailers" {
    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    try std.testing.expect(!(try complete(head ++ "3\r\nabc\r\n", false, false)));
    try std.testing.expectError(
        error.InvalidResponse,
        complete(head ++ "3\r\nabc\r\n", true, false),
    );
    try std.testing.expect(try complete(head ++ "3\r\nabc\r\n0\r\n\r\n", false, false));
    try std.testing.expect(try complete(head ++ "0\r\nX-End: yes\r\n\r\n", false, false));
}

test "205 chunked responses validate zero chunks and trailers before completing" {
    const head = "HTTP/1.1 205 Reset Content\r\nTransfer-Encoding: chunked\r\n\r\n";
    for ([_][]const u8{
        "0\r\n\r\n",
        "00;done=\"yes;empty\"\r\nX-End: yes\r\n\r\n",
    }) |body| {
        const response = try std.mem.concat(std.testing.allocator, u8, &.{ head, body });
        defer std.testing.allocator.free(response);
        try expectBytewise(response, false, false);

        for (head.len..response.len) |end| {
            var parser: Parser = .{};
            try std.testing.expect(!(try parser.complete(response[0..end], false, false)));
            try std.testing.expectError(
                error.InvalidResponse,
                parser.complete(response[0..end], true, false),
            );
        }

        const extra = try std.mem.concat(std.testing.allocator, u8, &.{ response, "x" });
        defer std.testing.allocator.free(extra);
        try std.testing.expectError(error.InvalidResponse, complete(extra, false, false));
    }
}

test "205 chunked responses reject nonzero content and malformed framing" {
    const head = "HTTP/1.1 205 Reset Content\r\nTransfer-Encoding: chunked\r\n\r\n";
    for ([_][]const u8{
        "1\r\n",
        "1\r\nx\r\n0\r\n\r\n",
        "g\r\n\r\n",
        "0;\r\n\r\n",
        "0;key=\"unterminated\r\n\r\n",
        "0\r\nContent-Length: 0\r\n\r\n",
        "0\r\nBad Name: value\r\n\r\n",
        "0\r\nX-End: bad\x00value\r\n\r\n",
    }) |body| {
        const response = try std.mem.concat(std.testing.allocator, u8, &.{ head, body });
        defer std.testing.allocator.free(response);
        try std.testing.expectError(error.InvalidResponse, complete(response, false, false));

        var parser: Parser = .{};
        for (0..response.len + 1) |end| {
            _ = parser.complete(response[0..end], false, false) catch |err| {
                try std.testing.expectEqual(error.InvalidResponse, err);
                break;
            };
            try std.testing.expect(end < response.len);
        }
    }
}

test "HEAD 205 accepts chunked metadata without a wire body" {
    const head = "HTTP/1.1 205 Reset Content\r\nTransfer-Encoding: chunked\r\n\r\n";
    try expectBytewise(head, true, false);
    try std.testing.expectError(error.InvalidResponse, complete(head ++ "0\r\n\r\n", false, true));
}

test "interim responses continue to the final response and HEAD has no body" {
    const interim = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    try std.testing.expect(try complete(interim, false, false));
    try std.testing.expect(
        try complete("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n", false, true),
    );
    try std.testing.expectError(
        error.InvalidResponse,
        complete("HTTP/1.1 200 OK\r\n\r\nx", false, true),
    );
    try std.testing.expect(try complete("HTTP/1.1 205 Reset Content\r\n\r\n", false, false));
}

test "response framing rejects conflicting lengths, malformed headers, and extra bytes" {
    try std.testing.expectError(
        error.InvalidResponse,
        complete(
            "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
            false,
            false,
        ),
    );
    try std.testing.expectError(
        error.InvalidResponse,
        complete("HTTP/1.1 200 OK\r\nBadHeader\r\n\r\nx", true, false),
    );
    try std.testing.expectError(
        error.InvalidResponse,
        complete("HTTP/1.1 204 No Content\r\n\r\nx", false, false),
    );
    try std.testing.expect(try complete("HTTP/1.1 200 OK\r\n\r\nbody", true, false));
    try std.testing.expectError(error.InvalidResponse, complete("garbage", true, false));
}

test "upstream parser rejects invalid field syntax and bodyless framing" {
    const invalid = [_][]const u8{
        "HTTP/1.1 +20 OK\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\x00\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length : 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nX-Value: a\x00b\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 100 Continue\r\nContent-Length: 0\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 205 Reset Content\r\nContent-Length: 9\r\n\r\n",
        "HTTP/1.0 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    };
    for (invalid) |response| {
        try std.testing.expectError(error.InvalidResponse, complete(response, false, false));
    }
}

test "upstream chunk extensions and trailers are validated before forwarding" {
    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    try std.testing.expect(
        try complete(head ++ "1;key=\"a;b\"\r\nx\r\n0\r\nX-Digest: yes\r\n\r\n", false, false),
    );
    for ([_][]const u8{
        "0;\r\n\r\n",
        "0;key=\"unterminated\r\n\r\n",
        "0\r\nContent-Length: 0\r\n\r\n",
        "0\r\nBad Name: value\r\n\r\n",
        "0\r\nX-Value: bad\x00value\r\n\r\n",
    }) |body| {
        const response = try std.mem.concat(std.testing.allocator, u8, &.{ head, body });
        defer std.testing.allocator.free(response);
        try std.testing.expectError(error.InvalidResponse, complete(response, false, false));
    }
}

fn expectBytewise(response: []const u8, head_only: bool, eof_delimited: bool) !void {
    var parser: Parser = .{};
    for (0..response.len + 1) |end| {
        const expected = end == response.len and !eof_delimited;
        try std.testing.expectEqual(
            expected,
            try parser.complete(response[0..end], false, head_only),
        );
        // Polling without appending must not consume or reinterpret any state.
        try std.testing.expectEqual(
            expected,
            try parser.complete(response[0..end], false, head_only),
        );
    }
    try std.testing.expect(try parser.complete(response, true, head_only));
}

test "incremental responses preserve every byte boundary and informational heads" {
    const cases = [_]struct {
        response: []const u8,
        head_only: bool = false,
        eof_delimited: bool = false,
    }{
        .{ .response = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc" },
        .{ .response = "HTTP/1.0 200 OK\r\nX-Test: yes\r\n\r\nabc", .eof_delimited = true },
        .{ .response = "HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n", .head_only = true },
        .{ .response = "HTTP/1.1 204 No Content\r\n\r\n" },
        .{ .response = "HTTP/1.1 205 Reset Content\r\nContent-Length: 0\r\n\r\n" },
        .{ .response = "HTTP/1.1 304 Not Modified\r\nContent-Length: 99\r\n\r\n" },
        .{
            .response = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>\r\n\r\n" ++
                "HTTP/1.1 100 Continue\r\n\r\n" ++
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
                "1;key=\"a;b\"\r\nx\r\n2\r\nyz\r\n0\r\nX-Digest: yes\r\n\r\n",
        },
    };
    for (cases) |case| {
        try expectBytewise(case.response, case.head_only, case.eof_delimited);
        for (0..case.response.len + 1) |split| {
            var parser: Parser = .{};
            const first_complete = split == case.response.len and !case.eof_delimited;
            try std.testing.expectEqual(
                first_complete,
                try parser.complete(case.response[0..split], false, case.head_only),
            );
            try std.testing.expect(try parser.complete(case.response, true, case.head_only));
        }
    }
}

test "incremental parsing retains no borrowed buffer across reallocations" {
    const response = "HTTP/1.1 103 Early Hints\r\n\r\n" ++
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "1;key=\"value\"\r\nx\r\n1\r\ny\r\n0\r\nX-Trailer: yes\r\n\r\n";
    var parser: Parser = .{};
    var buffer: []u8 = &.{};
    defer std.testing.allocator.free(buffer);

    for (1..response.len + 1) |end| {
        // Allocate before freeing the prior buffer to force a different address.
        const next = try std.testing.allocator.dupe(u8, response[0..end]);
        std.testing.allocator.free(buffer);
        buffer = next;
        try std.testing.expectEqual(
            end == response.len,
            try parser.complete(buffer, false, false),
        );
    }
}

test "incremental framing rejects EOF at every incomplete response boundary" {
    const responses = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc",
        "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "2;key=\"a;b\"\r\nxy\r\n0\r\nX-Digest: yes\r\n\r\n",
    };
    for (responses) |response| {
        for (0..response.len) |end| {
            var parser: Parser = .{};
            try std.testing.expect(!(try parser.complete(response[0..end], false, false)));
            try std.testing.expectError(
                error.InvalidResponse,
                parser.complete(response[0..end], true, false),
            );
        }
    }
}

test "incremental responses reject conflicts, invalid chunks, and extra bytes" {
    const invalid = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n",
        "HTTP/1.0 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
        "HTTP/1.1 100 Continue\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 204 No Content\r\nTransfer-Encoding: chunked\r\n\r\n",
        "HTTP/1.1 205 Reset Content\r\nContent-Length: 1\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nx!\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0;\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nBad Name: value\r\n\r\n",
    };
    for (invalid) |response| {
        var parser: Parser = .{};
        var rejected = false;
        for (1..response.len + 1) |end| {
            _ = parser.complete(response[0..end], false, false) catch |err| {
                try std.testing.expectEqual(error.InvalidResponse, err);
                rejected = true;
                break;
            };
        }
        try std.testing.expect(rejected);
    }

    const completed = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx",
        "HTTP/1.1 204 No Content\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    };
    for (completed) |response| {
        const extra = try std.mem.concat(std.testing.allocator, u8, &.{ response, "x" });
        defer std.testing.allocator.free(extra);

        var parser: Parser = .{};
        try std.testing.expect(try parser.complete(response, false, false));
        try std.testing.expectError(error.InvalidResponse, parser.complete(extra, false, false));
    }
}

test "each informational and final head has an independent 64 KiB limit" {
    const prefix = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nX-Pad: ";
    const suffix = "\r\n\r\n";
    const padding = max_head - prefix.len - suffix.len;
    const pad: [padding]u8 = @splat('a');
    const accepted = prefix ++ pad ++ suffix;
    const rejected = prefix ++ pad ++ "a" ++ suffix;

    try expectBytewise(accepted, false, false);
    try std.testing.expectError(error.InvalidResponse, complete(rejected, false, false));

    var parser: Parser = .{};
    try std.testing.expect(!(try parser.complete(rejected[0 .. max_head - 1], false, false)));
    try std.testing.expectError(
        error.InvalidResponse,
        parser.complete(rejected[0..max_head], false, false),
    );

    const interim_prefix = "HTTP/1.1 103 Early Hints\r\nX-Pad: ";
    const interim_padding = max_head - interim_prefix.len - suffix.len;
    const interim_pad: [interim_padding]u8 = @splat('a');
    const interim = interim_prefix ++ interim_pad ++ suffix;
    try expectBytewise(interim ++ accepted, false, false);
}

test "many small chunks and long chunk metadata validate incrementally" {
    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    const chunk = "1\r\nx\r\n";
    var chunks: [chunk.len * 4096]u8 = undefined;
    for (0..4096) |i| {
        @memcpy(chunks[i * chunk.len ..][0..chunk.len], chunk);
    }
    const response = try std.mem.concat(
        std.testing.allocator,
        u8,
        &.{ head, &chunks, "0\r\n\r\n" },
    );
    defer std.testing.allocator.free(response);
    try expectBytewise(response, false, false);

    // Chunk metadata shares the caller's total response cap, not the head cap.
    const extension: [max_head + 1]u8 = @splat('a');
    const trailer: [max_head + 1]u8 = @splat('b');
    const body = "1;key=\"" ++ extension ++ "\"\r\nx\r\n0\r\nX-Pad: " ++ trailer ++ "\r\n\r\n";
    try expectBytewise(head ++ body, false, false);
    const trailer_start = std.mem.indexOf(u8, body, "X-Pad: ").?;
    try std.testing.expectEqual(@as(?usize, trailer_start), try chunkTrailers(body, false));
}
