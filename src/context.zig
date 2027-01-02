//! Request context, parameters, and application callback contracts.

const std = @import("std");
const http = @import("http.zig");
const iobolt = @import("iobolt");
const Response = @import("response.zig").Response;

/// Decode a URL-encoded slice using gpa, normally the request arena ctx.gpa.
/// %XX accepts either hexadecimal case; + becomes a space for form encoding.
/// If s contains neither % nor +, the result borrows s without allocating: keep
/// s valid while using the result and do not free the result. Otherwise, the
/// caller owns an exact-length allocation from gpa and must release it with gpa
/// or its owning arena. The input is never modified.
/// Malformed or truncated escapes return InvalidEncoding without retaining an allocation.
pub fn urlDecode(gpa: std.mem.Allocator, s: []const u8) ![]const u8 {
    // Return the original slice when no decoding is needed.
    if (std.mem.indexOfScalar(u8, s, '%') == null and std.mem.indexOfScalar(u8, s, '+') == null) {
        return s;
    }
    // First validate and calculate the exact result length. Returning a shortened
    // slice of an input-sized allocation would violate the allocator's free contract.
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '+') {
            out_len += 1;
            i += 1;
        } else if (s[i] == '%') {
            if (i + 2 >= s.len) {
                return error.InvalidEncoding;
            }
            _ = std.fmt.charToDigit(s[i + 1], 16) catch return error.InvalidEncoding;
            _ = std.fmt.charToDigit(s[i + 2], 16) catch return error.InvalidEncoding;
            out_len += 1;
            i += 3;
        } else {
            out_len += 1;
            i += 1;
        }
    }
    // Allocate the exact length and decode on the second pass.
    const out = try gpa.alloc(u8, out_len);
    errdefer gpa.free(out);
    var w: usize = 0;
    i = 0;
    while (i < s.len) {
        if (s[i] == '+') {
            out[w] = ' ';
            w += 1;
            i += 1;
        } else if (s[i] == '%') {
            // Validated on the first pass.
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch unreachable;
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch unreachable;
            out[w] = (hi << 4) | lo;
            w += 1;
            i += 3;
        } else {
            out[w] = s[i];
            w += 1;
            i += 1;
        }
    }
    return out;
}

/// Path parameters captured for one request. Values borrow slices of the request target.
pub const Params = struct {
    items: [max]Item = undefined,
    len: usize = 0,

    pub const max = 8;

    pub const Item = struct { name: []const u8, value: []const u8 };

    pub fn get(self: *const Params, name: []const u8) ?[]const u8 {
        for (self.items[0..self.len]) |item| {
            if (std.mem.eql(u8, item.name, name)) {
                return item.value;
            }
        }
        return null;
    }

    /// Store a parameter captured during route matching.
    pub fn push(self: *Params, name: []const u8, value: []const u8) bool {
        if (self.len == max) {
            return false;
        }
        self.items[self.len] = .{ .name = name, .value = value };
        self.len += 1;
        return true;
    }
};

// A writable static has a distinct address for each specialization, even with
// identical layouts. The byte is never read or modified.
pub fn stateType(comptime T: type) *const u8 {
    const Key = struct {
        const Value = T;
        var identity: u8 = 0;
    };
    return &Key.identity;
}

/// Per-request state passed to handlers and middleware, valid during invocation.
pub const Context = struct {
    /// Socket peer, independent of untrusted forwarded request headers.
    peer: iobolt.Peer = .unknown,
    /// Borrowed server metrics; do not retain beyond the request or reset it.
    metrics: ?*@import("server/metrics.zig").Collector = null,
    /// Borrowed application data; the configured pointee type must match any cast.
    /// Do not free it or retain it beyond the server lifetime.
    application_state: ?*anyopaque = null,
    state_type: ?*const u8 = null,
    /// Absolute monotonic request deadline in nanoseconds. Null disables the limit.
    /// Pass it to downstream operations with the same clock, such as mox.io.Loop.
    deadline_ns: ?u64 = null,
    cancellation: ?*const std.atomic.Value(bool) = null,
    /// Borrowed configured middleware state; valid for this request only.
    rate_limit_state: ?*@import("middleware/rate_limit.zig").RateLimitState = null,
    request_ids: ?*@import("middleware/logging.zig").RequestIds = null,
    /// Runtime-owned cleanup queue shared by context copies during worker dispatch.
    stream_cleanup: ?*@import("middleware/headers.zig").StreamCleanup = null,
    gpa: std.mem.Allocator,
    request: *const http.Request,

    /// Matched route template, borrowed for the request; null when no route matched.
    route_path: ?[]const u8 = null,

    /// Captured path parameters, valid for this request only.
    params: *const Params,

    /// Complete buffered body, empty for streaming uploads. The request owns the storage
    /// until cleanup, including decoded chunks allocated in its arena.
    body: []const u8 = "",

    /// Cooperative stop signal for long-running handlers. The owning loop sets it
    /// when it closes the connection. Blocking calls still need their own timeout.
    pub fn isCanceled(self: *const Context) bool {
        if (self.cancellation) |flag| {
            if (flag.load(.acquire)) return true;
        }
        const deadline = self.deadline_ns orelse return false;
        return iobolt.time.now() >= deadline;
    }

    /// Borrow the value bound by Config.withState. Raw application_state pointers
    /// have no type identity and cannot be recovered through this accessor.
    pub fn state(self: *const Context, comptime T: type) error{
        MissingApplicationState,
        InvalidApplicationState,
    }!*T {
        const value = self.application_state orelse return error.MissingApplicationState;
        if (self.state_type != stateType(T)) return error.InvalidApplicationState;
        return @ptrCast(@alignCast(value));
    }

    /// Read a raw, undecoded path parameter.
    pub fn param(self: *const Context, name: []const u8) ?[]const u8 {
        return self.params.get(name);
    }

    /// URL-decode a path parameter: %XX escapes and + as a space.
    /// The decoded value uses ctx.gpa and remains valid until the request ends.
    pub fn paramDecoded(self: *const Context, name: []const u8) !?[]const u8 {
        const raw = self.params.get(name) orelse return null;
        return try urlDecode(self.gpa, raw);
    }

    /// Read a query parameter from ?key=val&... without allocation.
    /// The value borrows request.target and remains encoded; use queryDecoded for decoding.
    pub fn query(self: *const Context, name: []const u8) ?[]const u8 {
        const target = self.request.target;
        const q_start = (std.mem.indexOfScalar(u8, target, '?') orelse return null) + 1;
        var pairs = std.mem.splitScalar(u8, target[q_start..], '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            if (std.mem.eql(u8, pair[0..eq], name)) {
                return pair[eq + 1 ..];
            }
        }
        return null;
    }

    /// URL-decode a query parameter using the request arena.
    /// Missing parameters return null; invalid % escapes return InvalidEncoding.
    pub fn queryDecoded(self: *const Context, name: []const u8) !?[]const u8 {
        const raw = self.query(name) orelse return null;
        return try urlDecode(self.gpa, raw);
    }

    /// Read the first URL-encoded form field with this decoded, case-sensitive name.
    /// Requires application/x-www-form-urlencoded (case-insensitive, parameters allowed),
    /// otherwise returns InvalidContentType, including when Content-Type is missing.
    /// Values remain encoded and borrow ctx.body. Bare names have an empty value.
    /// Scans only the completed body, bounded by the server's configured body limit;
    /// no field collection or allocation is created. Invalid names encountered during
    /// lookup return InvalidEncoding. Use formDecoded to decode the selected value.
    pub fn form(self: *const Context, name: []const u8) !?[]const u8 {
        const content_type = self.request.header("content-type") orelse
            return error.InvalidContentType;
        const media_end = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
        const media_type = std.mem.trim(u8, content_type[0..media_end], " \t");
        if (!std.ascii.eqlIgnoreCase(media_type, "application/x-www-form-urlencoded")) {
            return error.InvalidContentType;
        }

        var pairs = std.mem.splitScalar(u8, self.body, '&');
        while (pairs.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
            if (try formNameMatches(pair[0..eq], name)) {
                return if (eq == pair.len) "" else pair[eq + 1 ..];
            }
        }
        return null;
    }

    /// Decode the first matching form value (%XX and +) using ctx.gpa.
    /// The result borrows the body if unencoded; otherwise its allocation is at most
    /// the encoded value length and lives in the request arena. Malformed escapes
    /// return InvalidEncoding. Charset parameters do not transcode the decoded bytes.
    pub fn formDecoded(self: *const Context, name: []const u8) !?[]const u8 {
        const raw = (try self.form(name)) orelse return null;
        return try urlDecode(self.gpa, raw);
    }

    /// Read a required raw form value, or return MissingForm.
    /// Content-Type and name encoding errors are propagated as with form().
    pub fn requireForm(self: *const Context, name: []const u8) ![]const u8 {
        return (try self.form(name)) orelse error.MissingForm;
    }

    /// Parse the request body as T, returning std.json.Parsed(T).
    /// In a mox server its arena uses ctx.gpa. Calling deinit is safe but optional,
    /// because request cleanup reclaims the underlying arena.
    pub fn json(self: *const Context, comptime T: type) !std.json.Parsed(T) {
        return std.json.parseFromSlice(
            T,
            self.gpa,
            self.body,
            .{},
        );
    }

    /// Read the first named cookie from the first Cookie header without allocation.
    /// Semicolons separate pairs; spaces and tabs around pairs/names are ignored.
    /// Names must be HTTP tokens and compare case-sensitively. Values preserve embedded
    /// equals signs, quotes, percent escapes and plus signs; no decoding is performed.
    /// Returned slices borrow request headers and remain valid for this request.
    pub fn cookie(self: *const Context, name: []const u8) ?[]const u8 {
        if (!cookieNameValid(name)) return null;
        const hdr = self.request.header("cookie") orelse return null;
        var parts = std.mem.splitScalar(u8, hdr, ';');
        while (parts.next()) |raw_part| {
            const part = std.mem.trim(u8, raw_part, " \t");
            const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            const key = std.mem.trim(u8, part[0..eq], " \t");
            if (std.mem.eql(u8, key, name)) {
                return part[eq + 1 ..];
            }
        }
        return null;
    }

    /// Read a required path parameter, or return MissingParam.
    pub fn requireParam(self: *const Context, name: []const u8) ![]const u8 {
        return self.param(name) orelse error.MissingParam;
    }

    /// Read a required query parameter, or return MissingQuery.
    pub fn requireQuery(self: *const Context, name: []const u8) ![]const u8 {
        return self.query(name) orelse error.MissingQuery;
    }

    /// Read a required request header, or return MissingHeader.
    pub fn requireHeader(self: *const Context, name: []const u8) ![]const u8 {
        return self.request.header(name) orelse error.MissingHeader;
    }
};

pub const Handler = *const fn (*Context) anyerror!Response;

/// Runs once after route matching and admission, before body callbacks or buffering.
/// Return null to continue or a response to reject and close the connection. Errors
/// use the configured error handler and also close. Runs on the event-loop thread,
/// including with blocking_handlers: return promptly and never perform blocking I/O.
pub const BeforeBody = *const fn (*Context) anyerror!?Response;

/// Called once for each request body segment on the event-loop thread.
/// The final call has `final = true`; consumers must not retain `chunk`.
pub const BodyChunkHandler = *const fn (*Context, ?*anyopaque, []const u8, bool) anyerror!void;

pub const BodyStreamInit = *const fn (*Context) anyerror!?*anyopaque;

pub const BodyStreamDeinit = *const fn (*Context, ?*anyopaque) void;

pub const ErrorHandler = *const fn (*Context, anyerror) Response;

// Decode only the name during comparison so lookups never allocate per field.
// Continue validating after a mismatch to reject malformed field names predictably.
fn formNameMatches(encoded: []const u8, name: []const u8) !bool {
    var input_index: usize = 0;
    var decoded_index: usize = 0;
    var matches = true;
    while (input_index < encoded.len) {
        const byte: u8 = switch (encoded[input_index]) {
            '+' => value: {
                input_index += 1;
                break :value ' ';
            },
            '%' => value: {
                if (encoded.len - input_index < 3) return error.InvalidEncoding;
                const high = std.fmt.charToDigit(encoded[input_index + 1], 16) catch
                    return error.InvalidEncoding;
                const low = std.fmt.charToDigit(encoded[input_index + 2], 16) catch
                    return error.InvalidEncoding;
                input_index += 3;
                break :value (high << 4) | low;
            },
            else => value: {
                const raw_byte = encoded[input_index];
                input_index += 1;
                break :value raw_byte;
            },
        };
        if (decoded_index >= name.len or name[decoded_index] != byte) matches = false;
        decoded_index += 1;
    }
    return matches and decoded_index == name.len;
}

fn cookieNameValid(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return false;
    }
    return true;
}

// Tests.
test "query parses URL query parameters" {
    const req: http.Request = .{
        .method = .GET,
        .target = "/path?name=alice&age=30",
        .path = "/path",
        .version = "HTTP/1.1",
        .head = "",
        .body = "",
        .keep_alive = true,
    };
    var params: Params = .{};
    const ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &req,
        .params = &params,
        .body = "",
    };
    try std.testing.expectEqualStrings("alice", ctx.query("name").?);
    try std.testing.expectEqualStrings("30", ctx.query("age").?);
    try std.testing.expectEqual(@as(?[]const u8, null), ctx.query("missing"));
    // Lookup is case-sensitive.
    try std.testing.expectEqual(@as(?[]const u8, null), ctx.query("NAME"));
}

test "query returns null without a query string" {
    const req: http.Request = .{
        .method = .GET,
        .target = "/path",
        .path = "/path",
        .version = "HTTP/1.1",
        .head = "",
        .body = "",
        .keep_alive = true,
    };
    var params: Params = .{};
    const ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &req,
        .params = &params,
    };
    try std.testing.expectEqual(@as(?[]const u8, null), ctx.query("key"));
}

test "ctx.json parses a JSON request body" {
    const body = "{\"n\":42}";
    const req: http.Request = .{
        .method = .POST,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = "",
        .body = body,
        .keep_alive = false,
    };
    var params: Params = .{};
    const ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &req,
        .params = &params,
        .body = body,
    };

    const T = struct { n: i64 };
    const parsed = try ctx.json(T);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 42), parsed.value.n);
}

test "urlDecode decodes percent escapes and plus signs" {
    const gpa = std.testing.allocator;
    // Accept spaces, escaped slashes, plus signs, and both hexadecimal cases.
    const a = try urlDecode(gpa, "hello%20world+again");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("hello world again", a);

    const b = try urlDecode(gpa, "a%2Fb%3Dc%25d");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("a/b=c%d", b);

    // Mixed hexadecimal case.
    const c = try urlDecode(gpa, "%4a%4A");
    defer gpa.free(c);
    try std.testing.expectEqualStrings("JJ", c);
}

test "urlDecode returns unencoded input without allocation" {
    const gpa = std.testing.allocator;
    // Return the input slice directly; testing.allocator verifies that no allocation leaks.
    const s = "plain-ascii-only";
    const out = try urlDecode(gpa, s);
    try std.testing.expectEqualStrings(s, out);
    try std.testing.expect(out.ptr == s.ptr);
}

test "urlDecode rejects malformed escapes with InvalidEncoding" {
    const gpa = std.testing.allocator;
    // Truncated escape: fewer than two digits after %.
    try std.testing.expectError(error.InvalidEncoding, urlDecode(gpa, "abc%2"));
    try std.testing.expectError(error.InvalidEncoding, urlDecode(gpa, "abc%"));
    // Non-hexadecimal digits.
    try std.testing.expectError(error.InvalidEncoding, urlDecode(gpa, "abc%zz"));
    try std.testing.expectError(error.InvalidEncoding, urlDecode(gpa, "abc%g1"));
}

test "ctx.queryDecoded and paramDecoded decode values" {
    const gpa = std.testing.allocator;
    const req = http.Request{
        .method = .GET,
        .target = "/u/john%20doe?name=Jane+Doe&city=%E5%8C%97%E4%BA%AC",
        .path = "/u/john%20doe",
        .version = "HTTP/1.1",
        .head = "GET /u/john%20doe?name=Jane+Doe HTTP/1.1\r\n",
        .body = "",
        .keep_alive = true,
    };
    var params: Params = .{};
    _ = params.push("user", "john%20doe");
    var ctx = Context{ .gpa = gpa, .request = &req, .params = &params };

    // query preserves the raw encoded value.
    try std.testing.expectEqualStrings("Jane+Doe", ctx.query("name").?);

    // queryDecoded converts + to a space.
    const name = (try ctx.queryDecoded("name")).?;
    defer gpa.free(name);
    try std.testing.expectEqualStrings("Jane Doe", name);

    // Multibyte UTF-8: the percent-encoded value represents Beijing in Chinese.
    const city = (try ctx.queryDecoded("city")).?;
    defer gpa.free(city);
    try std.testing.expectEqualStrings("\u{5317}\u{4eac}", city);

    // paramDecoded decodes path parameters.
    const user = (try ctx.paramDecoded("user")).?;
    defer gpa.free(user);
    try std.testing.expectEqualStrings("john doe", user);

    // Missing parameters return null rather than an error.
    try std.testing.expect((try ctx.queryDecoded("nope")) == null);
    try std.testing.expect((try ctx.paramDecoded("nope")) == null);
}

test "form reads first fields without allocation and decodes field names" {
    const body = "&&user+name=Jane+Doe&user%20name=ignored&bare&empty=&token=a=b%3Dc&=unnamed";
    const req = helperTestRequest(
        "POST / HTTP/1.1\r\nContent-Type: \t Application/X-WWW-Form-Urlencoded \t; charset=UTF-8\r\n",
        body,
    );
    var params: Params = .{};
    // No bytes are available for allocation: raw lookup must still succeed.
    var storage: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const ctx: Context = .{
        .gpa = fixed.allocator(),
        .request = &req,
        .params = &params,
        .body = body,
    };

    const raw = (try ctx.form("user name")).?;
    try std.testing.expectEqualStrings("Jane+Doe", raw);
    try std.testing.expect(raw.ptr == body.ptr + "&&user+name=".len);
    try std.testing.expectError(error.OutOfMemory, ctx.formDecoded("user name"));
    try std.testing.expectEqualStrings("", try ctx.requireForm("bare"));
    try std.testing.expectEqualStrings("", (try ctx.formDecoded("empty")).?);
    try std.testing.expectEqualStrings("a=b%3Dc", try ctx.requireForm("token"));
    try std.testing.expectEqualStrings("unnamed", try ctx.requireForm(""));
    try std.testing.expect((try ctx.form("USER NAME")) == null);
    try std.testing.expect((try ctx.formDecoded("missing")) == null);
    try std.testing.expectError(error.MissingForm, ctx.requireForm("missing"));
}

test "formDecoded uses request arena and preserves first duplicate value" {
    const body = "name=Jane+Doe&name=ignored&city=%E5%8C%97%E4%BA%AC&token=a%3Db%2Bc";
    const req = helperTestRequest(
        "POST / HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\n",
        body,
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var params: Params = .{};
    const ctx: Context = .{
        .gpa = arena.allocator(),
        .request = &req,
        .params = &params,
        .body = body,
    };

    try std.testing.expectEqualStrings("Jane Doe", (try ctx.formDecoded("name")).?);
    try std.testing.expectEqualStrings("\u{5317}\u{4eac}", (try ctx.formDecoded("city")).?);
    try std.testing.expectEqualStrings("a=b+c", (try ctx.formDecoded("token")).?);
}

test "form rejects missing and unsupported media types even for missing fields" {
    const heads = [_][]const u8{
        "POST / HTTP/1.1\r\n",
        "POST / HTTP/1.1\r\nContent-Type: application/json\r\n",
        "POST / HTTP/1.1\r\nContent-Type: multipart/form-data; boundary=x\r\n",
        "POST / HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded-extra\r\n",
    };
    var params: Params = .{};
    for (heads) |head| {
        const req = helperTestRequest(head, "name=value");
        const ctx: Context = .{
            .gpa = std.testing.allocator,
            .request = &req,
            .params = &params,
            .body = "name=value",
        };
        try std.testing.expectError(error.InvalidContentType, ctx.form("name"));
        try std.testing.expectError(error.InvalidContentType, ctx.formDecoded("missing"));
        try std.testing.expectError(error.InvalidContentType, ctx.requireForm("name"));
    }
}

test "form rejects malformed names and selected percent escapes without leaking" {
    const invalid_names = [_][]const u8{ "%=value", "name%2=value", "na%zzme=value" };
    var params: Params = .{};
    var req = helperTestRequest(
        "POST / HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded; charset=\"UTF-8\"\r\n",
        "",
    );
    var ctx: Context = .{
        .gpa = std.testing.allocator,
        .request = &req,
        .params = &params,
    };
    for (invalid_names) |body| {
        ctx.body = body;
        try std.testing.expectError(error.InvalidEncoding, ctx.form("name"));
    }

    const invalid_values = [_][]const u8{ "name=%", "name=%2", "name=%xz" };
    for (invalid_values) |body| {
        ctx.body = body;
        try std.testing.expect((try ctx.form("name")) != null);
        try std.testing.expectError(error.InvalidEncoding, ctx.formDecoded("name"));
    }

    ctx.body = "name=valid&name=%zz";
    try std.testing.expectEqualStrings("valid", (try ctx.formDecoded("name")).?);
}

test "query and form consistently choose first duplicate values" {
    var req = helperTestRequest("GET / HTTP/1.1\r\n", "");
    req.target = "/?name=first&name=%zz&empty=&token=a=b";
    var params: Params = .{};
    const ctx: Context = .{ .gpa = std.testing.allocator, .request = &req, .params = &params };

    try std.testing.expectEqualStrings("first", (try ctx.queryDecoded("name")).?);
    try std.testing.expectEqualStrings("", ctx.query("empty").?);
    try std.testing.expectEqualStrings("a=b", ctx.query("token").?);
    req.target = "/?name=%zz&name=valid";
    try std.testing.expectError(error.InvalidEncoding, ctx.queryDecoded("name"));
}

test "cookie handles semicolon OWS empty pairs duplicates and opaque values" {
    const req = helperTestRequest(
        "GET / HTTP/1.1\r\nCookie: a=1;b=2;\t c=3 \t; ;\t empty=;token=a=b==; raw=%2F+;quoted=\"x=y\";a=ignored;bare;\t spaced \t=ok \t\r\n",
        "",
    );
    var params: Params = .{};
    const ctx: Context = .{ .gpa = std.testing.allocator, .request = &req, .params = &params };

    try std.testing.expectEqualStrings("1", ctx.cookie("a").?);
    try std.testing.expectEqualStrings("2", ctx.cookie("b").?);
    try std.testing.expectEqualStrings("3", ctx.cookie("c").?);
    try std.testing.expectEqualStrings("", ctx.cookie("empty").?);
    try std.testing.expectEqualStrings("a=b==", ctx.cookie("token").?);
    try std.testing.expectEqualStrings("%2F+", ctx.cookie("raw").?);
    try std.testing.expectEqualStrings("\"x=y\"", ctx.cookie("quoted").?);
    try std.testing.expectEqualStrings("ok", ctx.cookie("spaced").?);
    try std.testing.expect(ctx.cookie("A") == null);
    try std.testing.expect(ctx.cookie("missing") == null);
    try std.testing.expect(ctx.cookie("bare") == null);
}

test "cookie ignores invalid names and missing headers" {
    var req = helperTestRequest("GET / HTTP/1.1\r\nCookie: =empty;bad name=value;good=yes\r\n", "");
    var params: Params = .{};
    const ctx: Context = .{ .gpa = std.testing.allocator, .request = &req, .params = &params };

    try std.testing.expect(ctx.cookie("") == null);
    try std.testing.expect(ctx.cookie("bad name") == null);
    try std.testing.expect(ctx.cookie("good=yes") == null);
    try std.testing.expectEqualStrings("yes", ctx.cookie("good").?);
    req.head = "GET / HTTP/1.1\r\n";
    try std.testing.expect(ctx.cookie("good") == null);
}

fn helperTestRequest(head: []const u8, body: []const u8) http.Request {
    return .{
        .method = .POST,
        .target = "/",
        .path = "/",
        .version = "HTTP/1.1",
        .head = head,
        .body = body,
        .keep_alive = false,
    };
}
