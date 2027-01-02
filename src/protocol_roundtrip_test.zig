//! Generate valid messages from payload bytes, varying HTTP chunks independently
//! of receive fragments. Only the payload and split points vary, never the grammar.

const std = @import("std");
const testing = std.testing;
const http = @import("http.zig");
const multipart = @import("multipart.zig");
const proxy = @import("server/proxy_framing.zig");
const ws = @import("websocket/protocol.zig");

const Upload = struct {
    remaining: []const u8,
    phase: enum { start, data, ended, complete } = .start,

    fn consume(raw: ?*anyopaque, event: multipart.StreamEvent) !void {
        const self: *Upload = @ptrCast(@alignCast(raw.?));
        switch (event) {
            .part_begin => |part| {
                try testing.expect(self.phase == .start);
                try testing.expectEqualStrings("file", part.name);
                self.phase = .data;
            },
            .part_data => |bytes| {
                try testing.expect(self.phase == .data);
                try testing.expect(std.mem.startsWith(u8, self.remaining, bytes));
                self.remaining = self.remaining[bytes.len..];
            },
            .part_end => {
                try testing.expect(self.phase == .data and self.remaining.len == 0);
                self.phase = .ended;
            },
            .complete => {
                try testing.expect(self.phase == .ended);
                self.phase = .complete;
            },
        }
    }
};

fn checkUpload(payload: []const u8, split: u16, stride: usize) !void {
    // Keep multipart delimiters unambiguous even when the source is binary.
    if (std.mem.indexOf(u8, payload, "--mox-boundary") != null) return;
    var body_buffer: [512]u8 = undefined;
    const body = try std.fmt.bufPrint(
        &body_buffer,
        "--mox-boundary\r\n" ++
            "Content-Disposition: form-data; name=\"file\"\r\n\r\n{s}\r\n--mox-boundary--\r\n",
        .{payload},
    );
    const cut = 1 + split % (body.len - 1);
    var chunk_buffer: [640]u8 = undefined;
    const chunks = try std.fmt.bufPrint(&chunk_buffer, "{x}\r\n{s}\r\n{x}\r\n{s}\r\n" ++
        "0\r\nX-End: yes\r\n\r\n", .{ cut, body[0..cut], body.len - cut, body[cut..] });

    const head = "POST /upload HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n" ++
        "Content-Type: multipart/form-data; boundary=mox-boundary\r\n\r\n";
    const next = "GET /next HTTP/1.1\r\nHost: localhost\r\n\r\n";
    var wire: [896]u8 = undefined;
    const request = try std.fmt.bufPrint(&wire, head ++ "{s}" ++ next, .{chunks});
    const parsed = http.parseHeadWithLimit(request, body.len);
    try testing.expect(parsed == .request and parsed.request.chunked);
    try testing.expectEqual(head.len, parsed.request.consumed);
    const input = request[parsed.request.consumed..];
    const decoded = try http.decodeChunked(testing.allocator, input, body.len);
    try testing.expect(decoded == .done);
    defer testing.allocator.free(decoded.done.body);
    try testing.expectEqualSlices(u8, body, decoded.done.body);
    try testing.expectEqual(chunks.len, decoded.done.consumed);
    var parts: [1]multipart.Part = undefined;
    try testing.expectEqual(1, try multipart.parse(decoded.done.body, "mox-boundary", &parts));
    try testing.expectEqualSlices(u8, payload, parts[0].data);

    var decoder: http.ChunkedStreamDecoder = .{};
    var parser = try multipart.StreamParser.init(testing.allocator, "mox-boundary");
    defer parser.deinit();
    var upload: Upload = .{ .remaining = payload };
    var offset: usize = 0;
    while (offset < input.len) {
        const fragment = input[offset..@min(input.len, offset + stride)];
        const step = try decoder.next(fragment, body.len);
        try testing.expect(step.consumed > 0 and step.consumed <= fragment.len);
        offset += step.consumed;
        try parser.feed(step.data, step.done, &upload, Upload.consume);
        if (step.done) break;
    }
    try testing.expect(upload.phase == .complete);
    try testing.expectEqualStrings(next, input[offset..]);

    const response = try std.fmt.bufPrint(&wire, "HTTP/1.1 100 Continue\r\n\r\n" ++
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{s}", .{chunks});
    const prefix = response.len - @min(stride, response.len);
    try testing.expect(!try proxy.complete(response[0..prefix], false, false));
    try testing.expect(!try proxy.complete(response[0 .. response.len - 1], false, false));
    try testing.expect(try proxy.complete(response, false, false));
}

fn checkFrame(payload: []const u8, mask: [4]u8, stride: usize) !void {
    var header: [10]u8 = undefined;
    const prefix = ws.header(&header, .binary, payload.len);
    var wire: [280]u8 = undefined;
    @memcpy(wire[0..prefix.len], prefix);
    wire[1] |= 0x80;
    @memcpy(wire[prefix.len..][0..4], &mask);
    const start = prefix.len + 4;
    for (payload, 0..) |byte, i| wire[start + i] = byte ^ mask[i % 4];
    const end = start + payload.len;
    const ping = "\x89\x80\x01\x02\x03\x04";
    @memcpy(wire[end..][0..ping.len], ping);
    var len: usize = 0;
    while (len < end) : (len += stride) {
        try testing.expect(try ws.parseWithLimit(wire[0..len], payload.len) == null);
    }
    const frame = try ws.parseWithLimit(wire[0 .. end + ping.len], payload.len) orelse
        return error.MissingFrame;
    try testing.expect(frame.final and frame.opcode == .binary);
    try testing.expectEqual(end, frame.consumed);
    ws.unmask(frame);
    try testing.expectEqualSlices(u8, payload, frame.payload);
    try testing.expectEqualSlices(u8, ping, wire[end..][0..ping.len]);
}

fn roundTrip(_: void, smith: *testing.Smith) !void {
    var config: [8]u8 = undefined;
    smith.bytes(&config);
    var storage: [255]u8 = undefined;
    const payload = storage[0..config[0]];
    smith.bytes(payload);
    const stride = 1 + @as(usize, config[1]);
    try checkUpload(payload, std.mem.readInt(u16, config[2..4], .little), stride);
    try checkFrame(payload, config[4..8].*, stride);
}

test "protocol round trips for every small payload length" {
    // Always replay the same splits, including on targets without Zig's fuzz engine.
    var random = std.Random.DefaultPrng.init(0);
    var input: [8 + 255]u8 = undefined;
    for (0..256) |length| {
        random.fill(&input);
        input[0] = @intCast(length);
        for ([_]u8{ 0, 6, input[1], 255 }) |stride_minus_one| {
            input[1] = stride_minus_one;
            var smith: testing.Smith = .{ .in = input[0 .. 8 + length] };
            try roundTrip({}, &smith);
        }
    }
}

test "protocol round trips across upload chunks and masked frames" {
    try testing.fuzz({}, roundTrip, .{ .corpus = &.{
        "\x00\x00\x00\x00mask",
        "\x06\x01\x07\x00abcd\x00\r\nabc",
        "\x7d\x00\x20\x00abcd" ++ @as([125]u8, @splat('a')),
        "\x7e\x06\x80\x00wxyz" ++ @as([126]u8, @splat('b')),
        "\xff\xff\xff\xff1234" ++ @as([255]u8, @splat('c')),
    } });
}
