//! Canonical upstream requests with a single body boundary and no hop headers.

const std = @import("std");
const http = @import("../http.zig");
const syntax = @import("../http_syntax.zig");
const framing = @import("proxy_framing.zig");

/// The caller frees the result. Chunked input must already have a decoded body.
pub fn buildRequest(allocator: std.mem.Allocator, req: http.Request) ![]const u8 {
    if (!req.body_complete) {
        return error.IncompleteRequest;
    }
    const asterisk = req.method == .OPTIONS and std.mem.eql(u8, req.target, "*");
    if (!asterisk and (req.target.len == 0 or req.target[0] != '/')) {
        return error.InvalidRequest;
    }
    for (req.target) |c| {
        if (c <= 0x20 or c >= 0x7f or c == '#') {
            return error.InvalidRequest;
        }
    }

    var hops: ConnectionHeaders = .{};
    defer hops.deinit(allocator);
    var lines = std.mem.splitSequence(u8, req.head, "\r\n");
    _ = lines.next() orelse return error.InvalidRequest;
    var host: ?[]const u8 = null;
    var length: ?usize = null;
    var chunked = false;
    while (lines.next()) |line| {
        const field = try parseField(line);
        if (std.ascii.eqlIgnoreCase(field.name, "host")) {
            if (host != null or !syntax.validHost(field.value)) {
                return error.InvalidRequest;
            }
            host = field.value;
        } else if (std.ascii.eqlIgnoreCase(field.name, "content-length")) {
            if (length != null) {
                return error.InvalidRequest;
            }
            length = syntax.decimal(field.value) orelse return error.InvalidRequest;
        } else if (std.ascii.eqlIgnoreCase(field.name, "transfer-encoding")) {
            if (chunked or !std.ascii.eqlIgnoreCase(field.value, "chunked")) {
                return error.InvalidRequest;
            }
            chunked = true;
        } else if (std.ascii.eqlIgnoreCase(field.name, "connection")) {
            hops.add(allocator, field.value, .request) catch |err| switch (err) {
                error.InvalidConnection => return error.InvalidRequest,
                else => return err,
            };
        }
    }
    hops.sort();
    if (host == null or (chunked and length != null)) {
        return error.InvalidRequest;
    }
    if (length) |n| {
        if (n != req.body.len) {
            return error.InvalidRequest;
        }
    } else if (!chunked and req.body.len != 0) {
        return error.InvalidRequest;
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    const start = try std.fmt.allocPrint(
        allocator,
        "{s} {s} HTTP/1.1\r\nHost: {s}\r\nContent-Length: {d}\r\n",
        .{ @tagName(req.method), req.target, host.?, req.body.len },
    );
    defer allocator.free(start);
    try out.appendSlice(allocator, start);
    lines.reset();
    _ = lines.next();
    while (lines.next()) |line| {
        const field = try parseField(line);
        if (std.ascii.eqlIgnoreCase(field.name, "host") or
            std.ascii.eqlIgnoreCase(field.name, "content-length") or
            hopHeader(field.name, &hops))
        {
            continue;
        }
        try out.appendSlice(allocator, line);
        try out.appendSlice(allocator, "\r\n");
    }
    try out.appendSlice(allocator, "Connection: close\r\n\r\n");
    try out.appendSlice(allocator, req.body);
    return out.toOwnedSlice(allocator);
}

/// Call only after proxy_framing.complete accepts the full response. The caller frees the result.
/// HTTP/1.0 downstreams receive only the final response, with chunked bodies decoded and
/// close-delimited. Empty chunked 205 responses retain their zero chunk on HTTP/1.1 and
/// decode to no body on HTTP/1.0. Existing HEAD and 304 Content-Length metadata is preserved.
pub fn forwardResponse(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    downstream_version: []const u8,
) ![]const u8 {
    const http10 = std.mem.eql(u8, downstream_version, "HTTP/1.0");
    if (!http10 and !std.mem.eql(u8, downstream_version, "HTTP/1.1")) {
        return error.InvalidResponse;
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var offset: usize = 0;
    while (true) {
        const end = std.mem.indexOfPos(u8, bytes, offset, "\r\n\r\n") orelse
            return error.InvalidResponse;
        const head = bytes[offset..end];
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        const status_line = lines.next() orelse return error.InvalidResponse;
        if (status_line.len < 12) {
            return error.InvalidResponse;
        }
        const status = syntax.decimal(status_line[9..12]) orelse return error.InvalidResponse;
        var hops: ConnectionHeaders = .{};
        defer hops.deinit(allocator);
        var chunked = false;
        while (lines.next()) |line| {
            const field = syntax.field(line) orelse return error.InvalidResponse;
            if (std.ascii.eqlIgnoreCase(field.name, "transfer-encoding")) {
                chunked = true;
            }
            if (std.ascii.eqlIgnoreCase(field.name, "connection")) {
                hops.add(allocator, field.value, .response) catch |err| switch (err) {
                    error.InvalidConnection => return error.InvalidResponse,
                    else => return err,
                };
            }
        }
        hops.sort();
        offset = end + 4;
        // HTTP/1.0 has no informational responses; do not expose upstream interim heads.
        if (http10 and status < 200) {
            continue;
        }

        if (http10) {
            try out.appendSlice(allocator, "HTTP/1.0");
            try out.appendSlice(allocator, status_line[8..]);
        } else {
            try out.appendSlice(allocator, status_line);
        }
        try out.appendSlice(allocator, "\r\n");
        lines.reset();
        _ = lines.next();
        while (lines.next()) |line| {
            const field = syntax.field(line) orelse return error.InvalidResponse;
            if ((http10 and std.ascii.eqlIgnoreCase(field.name, "transfer-encoding")) or
                (!framingHeader(field.name) and hopHeader(field.name, &hops)))
            {
                continue;
            }
            try out.appendSlice(allocator, line);
            try out.appendSlice(allocator, "\r\n");
        }
        if (status >= 200) {
            try out.appendSlice(allocator, "Connection: close\r\n\r\n");
            const body = bytes[offset..];
            // HEAD and 304 responses may retain Transfer-Encoding without a wire body.
            if (chunked and body.len != 0) {
                const trailer_start = try framing.chunkTrailers(body, true) orelse
                    return error.InvalidResponse;
                if (http10) {
                    // Trailers cannot be represented after a close-delimited HTTP/1.0 body.
                    try appendChunkData(allocator, &out, body);
                } else {
                    try out.appendSlice(allocator, body[0..trailer_start]);
                    var trailers = std.mem.splitSequence(u8, body[trailer_start..], "\r\n");
                    while (trailers.next()) |line| {
                        if (line.len == 0) {
                            break;
                        }
                        const field = syntax.field(line) orelse return error.InvalidResponse;
                        if (hopHeader(field.name, &hops)) {
                            continue;
                        }
                        try out.appendSlice(allocator, line);
                        try out.appendSlice(allocator, "\r\n");
                    }
                    try out.appendSlice(allocator, "\r\n");
                }
            } else {
                try out.appendSlice(allocator, body);
            }
            return out.toOwnedSlice(allocator);
        }
        try out.appendSlice(allocator, "\r\n");
    }
}

// chunkTrailers has already validated the complete chunk stream, including its trailers.
fn appendChunkData(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    body: []const u8,
) !void {
    var offset: usize = 0;
    while (true) {
        const end = std.mem.indexOfPos(u8, body, offset, "\r\n") orelse
            return error.InvalidResponse;
        const size = syntax.chunkSize(body[offset..end]) orelse return error.InvalidResponse;
        offset = end + 2;
        if (size == 0) {
            return;
        }
        if (size > body.len - offset or body.len - offset - size < 2) {
            return error.InvalidResponse;
        }
        try out.appendSlice(allocator, body[offset..][0..size]);
        offset += size + 2;
    }
}

fn framingHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "content-length") or
        std.ascii.eqlIgnoreCase(name, "transfer-encoding");
}

fn parseField(line: []const u8) error{InvalidRequest}!http.Header {
    return syntax.field(line) orelse error.InvalidRequest;
}

// Token slices borrow the already-buffered head. Storage is proportional to its size;
// sorting and binary search avoid repeated head scans and hash-collision worst cases.
const ConnectionHeaders = struct {
    names: std.ArrayListUnmanaged([]const u8) = .empty,

    fn deinit(self: *ConnectionHeaders, allocator: std.mem.Allocator) void {
        self.names.deinit(allocator);
    }

    fn add(
        self: *ConnectionHeaders,
        allocator: std.mem.Allocator,
        value: []const u8,
        direction: enum { request, response },
    ) !void {
        var tokens = std.mem.splitScalar(u8, value, ',');
        while (tokens.next()) |raw| {
            const token = std.mem.trim(u8, raw, " \t");
            // Removing authority or framing would reinterpret an already-validated message.
            if (!syntax.isToken(token) or framingHeader(token) or
                (direction == .request and std.ascii.eqlIgnoreCase(token, "host")))
            {
                return error.InvalidConnection;
            }
            try self.names.append(allocator, token);
        }
    }

    fn sort(self: *ConnectionHeaders) void {
        std.sort.heap([]const u8, self.names.items, {}, lessThan);
    }

    fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
        return std.ascii.lessThanIgnoreCase(lhs, rhs);
    }

    fn contains(self: *const ConnectionHeaders, name: []const u8) bool {
        var lo: usize = 0;
        var hi = self.names.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.ascii.orderIgnoreCase(name, self.names.items[mid])) {
                .lt => hi = mid,
                .gt => lo = mid + 1,
                .eq => return true,
            }
        }
        return false;
    }
};

fn hopHeader(name: []const u8, hops: *const ConnectionHeaders) bool {
    for ([_][]const u8{
        "connection",
        "keep-alive",
        "proxy-connection",
        "proxy-authorization",
        "proxy-authenticate",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
    }) |hop| {
        if (std.ascii.eqlIgnoreCase(name, hop)) {
            return true;
        }
    }
    return hops.contains(name);
}

test "proxy canonicalizes framing and removes all connection-nominated fields" {
    const req = http.parse(
        "POST /upload?q=1 HTTP/1.1\r\nHost: example.com\r\nContent-Length: 3\r\nConnection: X-First, x-FIRST\r\ncOnNeCtIoN: x-second, X-SECOND\r\nX-First: secret\r\nX-Second: secret\r\nKeep-Alive: timeout=5\r\nX-End: visible\r\n\r\nabc",
    ).request;
    const bytes = try buildRequest(std.testing.allocator, req);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(
        "POST /upload?q=1 HTTP/1.1\r\nHost: example.com\r\nContent-Length: 3\r\nX-End: visible\r\nConnection: close\r\n\r\nabc",
        bytes,
    );
}

test "proxy replaces decoded chunked framing with the actual content length" {
    var req = http.parse(
        "POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\nTrailer: X-Digest\r\n\r\n",
    ).request;
    req.body = "decoded body";
    req.body_complete = true;
    const bytes = try buildRequest(std.testing.allocator, req);
    defer std.testing.allocator.free(bytes);
    const parsed = http.parse(bytes).request;
    try std.testing.expectEqualStrings("decoded body", parsed.body);
    try std.testing.expectEqualStrings("12", parsed.header("content-length").?);
    try std.testing.expect(parsed.header("transfer-encoding") == null);
    try std.testing.expect(parsed.header("trailer") == null);
}

test "proxy rejects lost authority, ambiguous lengths, and incomplete bodies" {
    const forbidden = [_][]const u8{
        "Host: example.com\r\nConnection: Host",
        "Host: example.com\r\nConnection: Content-Length",
        "Host: example.com\r\nConnection: Transfer-Encoding",
        "Host: example.com\r\nContent-Length: 0\r\nTransfer-Encoding: chunked",
        "Host: example.com\r\nContent-Length: 0\r\nContent-Length: 0",
        "Host: example.com\r\nConnection: X,,Y",
        "Host : example.com",
        "Host: first\r\nHost: second",
    };
    for (forbidden) |fields| {
        const head = try std.fmt.allocPrint(
            std.testing.allocator,
            "GET / HTTP/1.1\r\n{s}",
            .{fields},
        );
        defer std.testing.allocator.free(head);
        const req: http.Request = .{
            .method = .GET,
            .target = "/",
            .path = "/",
            .version = "HTTP/1.1",
            .head = head,
            .body = "",
            .keep_alive = false,
        };
        try std.testing.expectError(error.InvalidRequest, buildRequest(std.testing.allocator, req));
    }
    var req = http.parse("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n").request;
    req.body_complete = false;
    try std.testing.expectError(error.IncompleteRequest, buildRequest(std.testing.allocator, req));
    req.body_complete = true;
    req.body = "unexpected";
    try std.testing.expectError(error.InvalidRequest, buildRequest(std.testing.allocator, req));
}

test "proxy response strips repeated hop nominations and preserves informational heads" {
    const input = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\nConnection: X-Hint\r\nX-Hint: secret\r\n\r\n" ++
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive, X-First\r\nConnection: X-Second\r\nX-First: secret\r\nX-Second: private\r\nKeep-Alive: timeout=5\r\nProxy-Authenticate: Basic\r\nX-End: yes\r\n\r\nok";
    const output = try forwardResponse(std.testing.allocator, input, "HTTP/1.1");
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\nX-End: yes\r\nConnection: close\r\n\r\nok",
        output,
    );
}

test "proxy response retains exact chunk wire framing after header sanitization" {
    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive\r\nTrailer: X-Digest\r\n\r\n";
    const body = "3;type=\"raw\"\r\nabc\r\n0\r\nX-Digest: abc\r\n\r\n";
    const output = try forwardResponse(std.testing.allocator, head ++ body, "HTTP/1.1");
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++ body,
        output,
    );
}

test "proxy response filters connection-nominated trailers and preserves legal chunk framing" {
    const head = "HTTP/1.1 200 OK\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "Connection: X-Internal, x-INTERNAL\r\n" ++
        "cOnNeCtIoN: x-private, X-PRIVATE\r\n" ++
        "Trailer: X-Internal, X-Private, X-Digest\r\n\r\n";
    const chunks = "3;type=\"raw\"\r\nabc\r\n2\r\nde\r\n0;done=yes\r\n";
    const input = head ++ chunks ++
        "x-internal: secret\r\n" ++
        "X-Private: private\r\n" ++
        "Keep-Alive: timeout=5\r\n" ++
        "Proxy-Authenticate: Basic\r\n" ++
        "X-Digest: visible\r\n\r\n";
    try std.testing.expect(try framing.complete(input, false, false));

    const output = try forwardResponse(std.testing.allocator, input, "HTTP/1.1");
    defer std.testing.allocator.free(output);

    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++
            chunks ++ "X-Digest: visible\r\n\r\n",
        output,
    );
    try std.testing.expect(try framing.complete(output, false, false));
}

test "proxy response keeps the final chunk terminator when every trailer is filtered" {
    const input = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" ++
        "Connection: X-Internal\r\n\r\n0\r\nX-Internal: secret\r\n\r\n";
    try std.testing.expect(try framing.complete(input, false, false));

    const output = try forwardResponse(std.testing.allocator, input, "HTTP/1.1");
    defer std.testing.allocator.free(output);

    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n0\r\n\r\n",
        output,
    );
    try std.testing.expect(try framing.complete(output, false, false));
}

test "proxy response scopes trailer nominations to the final head after informational responses" {
    const input = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n" ++
        "Connection: X-Hint\r\nX-Hint: private\r\n\r\n" ++
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" ++
        "Connection: X-Internal\r\n\r\n" ++
        "1\r\nx\r\n0\r\nX-Internal: secret\r\nX-Hint: visible\r\n\r\n";
    try std.testing.expect(try framing.complete(input, false, false));

    const output = try forwardResponse(std.testing.allocator, input, "HTTP/1.1");
    defer std.testing.allocator.free(output);

    try std.testing.expectEqualStrings(
        "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n" ++
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++
            "1\r\nx\r\n0\r\nX-Hint: visible\r\n\r\n",
        output,
    );
    try std.testing.expect(try framing.complete(output, false, false));
}

test "proxy HEAD response preserves transfer encoding without requiring chunk bytes" {
    const input = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    try std.testing.expect(try framing.complete(input, false, true));

    const output = try forwardResponse(std.testing.allocator, input, "HTTP/1.1");
    defer std.testing.allocator.free(output);

    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",
        output,
    );
    try std.testing.expect(try framing.complete(output, false, true));
}

test "proxy forwards empty chunked 205 responses for HTTP 1.1 and HTTP 1.0" {
    const head = "HTTP/1.1 205 Reset Content\r\nTransfer-Encoding: chunked\r\n" ++
        "Connection: X-Internal\r\nTrailer: X-Internal, X-End\r\n\r\n";
    const cases = [_]struct {
        body: []const u8,
        forwarded_body: []const u8,
        head_only: bool = false,
    }{
        .{ .body = "0\r\n\r\n", .forwarded_body = "0\r\n\r\n" },
        .{
            .body = "00;done=\"yes;empty\"\r\nX-Internal: secret\r\nX-End: yes\r\n\r\n",
            .forwarded_body = "00;done=\"yes;empty\"\r\nX-End: yes\r\n\r\n",
        },
        .{ .body = "", .forwarded_body = "", .head_only = true },
    };
    for (cases) |case| {
        const input = try std.mem.concat(std.testing.allocator, u8, &.{ head, case.body });
        defer std.testing.allocator.free(input);
        try std.testing.expect(try framing.complete(input, false, case.head_only));

        for ([_][]const u8{ "HTTP/1.1", "HTTP/1.0" }) |version| {
            const output = try forwardResponse(std.testing.allocator, input, version);
            defer std.testing.allocator.free(output);

            const http10 = std.mem.eql(u8, version, "HTTP/1.0");
            const expected = try std.fmt.allocPrint(
                std.testing.allocator,
                "{s} 205 Reset Content\r\n{s}Connection: close\r\n\r\n{s}",
                .{
                    version,
                    if (http10) "" else "Transfer-Encoding: chunked\r\n",
                    if (http10) "" else case.forwarded_body,
                },
            );
            defer std.testing.allocator.free(expected);
            try std.testing.expectEqualStrings(expected, output);
            try std.testing.expect(try framing.complete(output, false, case.head_only));
        }
    }
}

test "proxy response rejects connection nominations that change body framing" {
    for ([_][]const u8{ "Content-Length", "transfer-encoding", "X,,Y" }) |token| {
        const input = try std.fmt.allocPrint(
            std.testing.allocator,
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: {s}\r\n\r\n",
            .{token},
        );
        defer std.testing.allocator.free(input);
        try std.testing.expectError(
            error.InvalidResponse,
            forwardResponse(std.testing.allocator, input, "HTTP/1.1"),
        );
    }
}

test "proxy forwards the asterisk target only for OPTIONS" {
    var req = http.parse("OPTIONS * HTTP/1.1\r\nHost: example.com\r\n\r\n").request;
    const output = try buildRequest(std.testing.allocator, req);
    defer std.testing.allocator.free(output);

    try std.testing.expectEqualStrings(
        "OPTIONS * HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        output,
    );

    req.method = .GET;
    try std.testing.expectError(error.InvalidRequest, buildRequest(std.testing.allocator, req));
}

test "proxy forwards large heads without Connection fields" {
    const fields = comptime blk: {
        @setEvalBranchQuota(10_000);
        const field = "\r\nX-End: visible";
        var repeated: [field.len * 2048]u8 = undefined;
        for (0..2048) |i| {
            @memcpy(repeated[i * field.len ..][0..field.len], field);
        }
        break :blk repeated;
    };
    const request = http.parse("GET / HTTP/1.1\r\nHost: example.com" ++ fields ++ "\r\n\r\n").request;
    const forwarded_request = try buildRequest(std.testing.allocator, request);
    defer std.testing.allocator.free(forwarded_request);

    try std.testing.expectEqualStrings(
        "GET / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0" ++
            fields ++ "\r\nConnection: close\r\n\r\n",
        forwarded_request,
    );

    const forwarded_response = try forwardResponse(
        std.testing.allocator,
        "HTTP/1.1 200 OK\r\nContent-Length: 2" ++ fields ++ "\r\n\r\nok",
        "HTTP/1.1",
    );
    defer std.testing.allocator.free(forwarded_response);

    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Length: 2" ++
            fields ++ "\r\nConnection: close\r\n\r\nok",
        forwarded_response,
    );
}

test "HTTP 1.0 proxy response decodes chunks and discards trailers" {
    const input = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" ++
        "Connection: X-Internal, x-INTERNAL\r\ncOnNeCtIoN: x-private\r\n" ++
        "X-Internal: secret\r\nX-End: visible\r\n" ++
        "Trailer: X-Internal, X-Private, X-Digest\r\n\r\n" ++
        "3;type=\"raw\"\r\nabc\r\n2\r\nde\r\n0;done=yes\r\n" ++
        "X-Internal: secret\r\nX-Private: private\r\nX-Digest: digest\r\n\r\n";
    try std.testing.expect(try framing.complete(input, false, false));

    const output = try forwardResponse(std.testing.allocator, input, "HTTP/1.0");
    defer std.testing.allocator.free(output);

    try std.testing.expectEqualStrings(
        "HTTP/1.0 200 OK\r\nX-End: visible\r\nConnection: close\r\n\r\nabcde",
        output,
    );
    try std.testing.expect(try framing.complete(output, true, false));

    const empty = try forwardResponse(
        std.testing.allocator,
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        "HTTP/1.0",
    );
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqualStrings(
        "HTTP/1.0 200 OK\r\nConnection: close\r\n\r\n",
        empty,
    );
}

test "HTTP 1.0 proxy preserves HEAD and 304 metadata without inventing a body length" {
    const cases = [_]struct { input: []const u8, expected: []const u8, head_only: bool }{
        .{
            .input = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
            .expected = "HTTP/1.0 200 OK\r\nConnection: close\r\n\r\n",
            .head_only = true,
        },
        .{
            .input = "HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n",
            .expected = "HTTP/1.0 200 OK\r\nContent-Length: 99\r\nConnection: close\r\n\r\n",
            .head_only = true,
        },
        .{
            .input = "HTTP/1.1 304 Not Modified\r\nTransfer-Encoding: chunked\r\n\r\n",
            .expected = "HTTP/1.0 304 Not Modified\r\nConnection: close\r\n\r\n",
            .head_only = false,
        },
        .{
            .input = "HTTP/1.1 304 Not Modified\r\nContent-Length: 99\r\n\r\n",
            .expected = "HTTP/1.0 304 Not Modified\r\nContent-Length: 99\r\nConnection: close\r\n\r\n",
            .head_only = false,
        },
    };
    for (cases) |case| {
        try std.testing.expect(try framing.complete(case.input, false, case.head_only));

        const output = try forwardResponse(std.testing.allocator, case.input, "HTTP/1.0");
        defer std.testing.allocator.free(output);

        try std.testing.expectEqualStrings(case.expected, output);
        try std.testing.expect(try framing.complete(output, false, case.head_only));
    }
}

test "HTTP 1.0 proxy suppresses informational responses and preserves fixed length data" {
    const input = "HTTP/1.1 100 Continue\r\n\r\n" ++
        "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n" ++
        "Connection: X-Hint\r\nX-Hint: private\r\n\r\n" ++
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nX-Hint: final\r\n\r\nok";
    try std.testing.expect(try framing.complete(input, false, false));

    const output = try forwardResponse(std.testing.allocator, input, "HTTP/1.0");
    defer std.testing.allocator.free(output);

    try std.testing.expectEqualStrings(
        "HTTP/1.0 200 OK\r\nContent-Length: 2\r\nX-Hint: final\r\nConnection: close\r\n\r\nok",
        output,
    );
    try std.testing.expect(try framing.complete(output, false, false));
}

test "proxy connection indexes and forwarded outputs release every failed allocation" {
    const allocation = struct {
        fn check(allocator: std.mem.Allocator) !void {
            const req = http.parse(
                "GET / HTTP/1.1\r\nHost: example.com\r\n" ++
                    "Connection: Z, Y, X, W, V, U, T, S, R, Q, P, O, N, M, L, K\r\n" ++
                    "cOnNeCtIoN: z, y, x\r\nZ: secret\r\nX-End: visible\r\n\r\n",
            ).request;
            const request = try buildRequest(allocator, req);
            defer allocator.free(request);
            try std.testing.expectEqualStrings(
                "GET / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\n" ++
                    "X-End: visible\r\nConnection: close\r\n\r\n",
                request,
            );

            for ([_][]const u8{ "HTTP/1.0", "HTTP/1.1" }) |version| {
                const response = try forwardResponse(
                    allocator,
                    "HTTP/1.1 103 Early Hints\r\nConnection: X-Hint\r\nX-Hint: private\r\n\r\n" ++
                        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" ++
                        "Connection: Z, Y, X, W, V, U, T, S, R, Q, P, O, N, M, L, K\r\n" ++
                        "cOnNeCtIoN: z, y, x\r\nZ: secret\r\n\r\n" ++
                        "2\r\nok\r\n0\r\nZ: secret\r\nX-End: visible\r\n\r\n",
                    version,
                );
                defer allocator.free(response);

                const expected = if (std.mem.eql(u8, version, "HTTP/1.0"))
                    "HTTP/1.0 200 OK\r\nConnection: close\r\n\r\nok"
                else
                    "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\n" ++
                        "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++
                        "2\r\nok\r\n0\r\nX-End: visible\r\n\r\n";
                try std.testing.expectEqualStrings(expected, response);
            }
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocation.check, .{});
}
