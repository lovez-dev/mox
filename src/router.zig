//! Method-aware path routing with literal, parameter, and wildcard segments.

const std = @import("std");

const context = @import("context.zig");
const iobolt = @import("iobolt");

const Handler = context.Handler;
pub const BodyChunkHandler = context.BodyChunkHandler;
pub const BodyStreamInit = context.BodyStreamInit;
pub const BodyStreamDeinit = context.BodyStreamDeinit;
const Context = context.Context;
const Response = @import("response.zig").Response;

pub const Params = context.Params;
pub const BeforeBody = context.BeforeBody;

pub const Route = struct {
    method: std.http.Method,
    path: []const u8,
    handler: Handler,

    /// Header-only policy, invoked once before body init/consumption or the handler.
    /// Return null to proceed; a response or error closes without body callbacks.
    /// Runs on the event-loop thread and must return promptly without blocking.
    before_body: ?BeforeBody = null,

    /// Optional bounded-memory consumer for Content-Length and chunked bodies. Wire
    /// chunk boundaries are not preserved; slices are borrowed for each callback only.
    /// A validated body ends with exactly one final call (possibly empty). Invalid or
    /// truncated bodies close without a final call. Deinit runs after successful init.
    /// Proxy routes require a buffered body and reject this callback at startup.
    on_body: ?BodyChunkHandler = null,
    body_stream_init: ?BodyStreamInit = null,
    body_stream_deinit: ?BodyStreamDeinit = null,
    proxy: ?ProxyOptions = null,
};

/// Construct a method-specific route. The path is borrowed through server shutdown.
pub fn route(method: std.http.Method, path: []const u8, handler: Handler) Route {
    return .{ .method = method, .path = path, .handler = handler };
}

/// Fixed-IP HTTP/1 upstream. Use an external proxy for TLS and DNS.
pub const ProxyOptions = struct {
    address: iobolt.Address,
    timeout_ms: u32 = 10_000,
    max_response_bytes: usize = 8 * 1024 * 1024,
};

fn proxyPlaceholder(_: *Context) !Response {
    return error.ProxyRouteDispatchedByServer;
}

pub fn proxyRoute(method: std.http.Method, path: []const u8, options: ProxyOptions) Route {
    return .{
        .method = method,
        .path = path,
        .handler = proxyPlaceholder,
        .proxy = options,
    };
}

/// Prefix every route at compile time for composition in Config.routes.
///
///     const v1 = mox.router.group("/api/v1", &.{
///         .{ .method = .GET, .path = "/users", .handler = listUsers },
///         .{ .method = .POST, .path = "/users", .handler = createUser },
///     });
pub fn group(comptime prefix: []const u8, comptime defs: []const Route) []const Route {
    comptime {
        var out: [defs.len]Route = undefined;
        for (defs, 0..) |r, i| {
            out[i] = r;
            out[i].path = prefix ++ r.path;
        }

        const result = out;
        return &result;
    }
}

/// Flatten route slices at compile time: mox.router.routes(.{ v1_routes, v2_routes,
/// public_routes }).
pub fn routes(comptime groups: anytype) []const Route {
    comptime {
        var total: usize = 0;
        for (groups) |g| {
            total += g.len;
        }
        var out: [total]Route = undefined;
        var pos: usize = 0;
        for (groups) |g| {
            for (g) |r| {
                out[pos] = r;
                pos += 1;
            }
        }

        const result = out;
        return &result;
    }
}

pub const Entry = struct {
    /// Matched route template; borrows the route string until Router.deinit.
    path: []const u8 = "",
    method: std.http.Method,
    handler: Handler,
    before_body: ?BeforeBody = null,
    on_body: ?BodyChunkHandler = null,
    body_stream_init: ?BodyStreamInit = null,
    body_stream_deinit: ?BodyStreamDeinit = null,
    proxy: ?ProxyOptions = null,
};

const Node = struct {
    /// Literal segment; empty for the root and parameter nodes.
    segment: []const u8 = "",

    /// Capture exactly one path segment.
    param_name: ?[]const u8 = null,

    /// Capture the remaining path for a trailing `*name` segment.
    wildcard_name: ?[]const u8 = null,
    /// One owning array, partitioned by kind without changing order within a kind.
    children: std.ArrayListUnmanaged(*Node) = .empty,
    literal_end: usize = 0,
    parameter_end: usize = 0,
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    fn literalChildren(self: *const Node) []const *Node {
        return self.children.items[0..self.literal_end];
    }

    fn parameterChildren(self: *const Node) []const *Node {
        return self.children.items[self.literal_end..self.parameter_end];
    }

    fn wildcardChildren(self: *const Node) []const *Node {
        return self.children.items[self.parameter_end..];
    }

    fn addChild(self: *Node, gpa: std.mem.Allocator, value: Node) !*Node {
        const child = try gpa.create(Node);
        errdefer gpa.destroy(child);
        child.* = value;

        // Publish ownership and group boundaries only after insertion succeeds.
        if (value.wildcard_name != null) {
            try self.children.append(gpa, child);
        } else if (value.param_name != null) {
            try self.children.insert(gpa, self.parameter_end, child);
            self.parameter_end += 1;
        } else {
            try self.children.insert(gpa, self.literal_end, child);
            self.literal_end += 1;
            self.parameter_end += 1;
        }
        return child;
    }
};

const max_segments = 32;

/// Built once at startup; route strings must remain valid until deinit().
/// Match precedence is literal, parameter, then wildcard. A trailing wildcard
/// includes the leading slash: `/static/*path` captures `/css/app.css`.
pub const Router = struct {
    gpa: std.mem.Allocator,
    root: *Node,

    /// Allocate the route tree with `gpa`; release it with `deinit`. Route strings
    /// are borrowed, but the `route_defs` slice itself may be released after return.
    /// Definitions support 32 nonempty segments and up to Params.max captures.
    /// A named wildcard must be last. Upload consumers cannot buffer proxy bodies.
    /// Longer request paths can match only a wildcard consuming the full remainder.
    pub fn init(gpa: std.mem.Allocator, route_defs: []const Route) !Router {
        const root = try gpa.create(Node);
        root.* = .{};
        errdefer destroy(gpa, root);
        for (route_defs) |definition| {
            try insert(gpa, root, definition);
        }
        return .{ .gpa = gpa, .root = root };
    }

    pub fn deinit(self: *Router) void {
        destroy(self.gpa, self.root);
        self.* = undefined;
    }

    /// Match a handler with the same capture rules as `matchEntry`.
    pub fn match(
        self: *const Router,
        method: std.http.Method,
        target: []const u8,
        params: *Params,
    ) ?Handler {
        var buffer: [max_segments][]const u8 = undefined;
        return (search(
            self.root,
            splitPath(target, &buffer),
            target,
            method,
            params,
        ) orelse return null).handler;
    }

    /// Return a matched route's optional body handler. A matching route can append
    /// captures even when it has no body handler and this method returns null.
    pub fn matchBody(
        self: *const Router,
        method: std.http.Method,
        target: []const u8,
        params: *Params,
    ) ?BodyChunkHandler {
        var buffer: [max_segments][]const u8 = undefined;
        const entry = search(
            self.root,
            splitPath(target, &buffer),
            target,
            method,
            params,
        ) orelse return null;
        return entry.on_body;
    }

    /// Copy a matched entry. Captures follow the borrowing rules of `matchEntryRef`.
    pub fn matchEntry(
        self: *const Router,
        method: std.http.Method,
        target: []const u8,
        params: *Params,
    ) ?Entry {
        return (self.matchEntryRef(method, target, params) orelse return null).*;
    }

    /// Borrow a matched entry from immutable router storage until `Router.deinit`.
    /// Matching never moves entries, and returned pointers survive subsequent matches.
    /// Append captures to `params` on a match; a miss preserves its previous length.
    /// Capture names borrow route strings and values borrow `target`. Keep both valid
    /// until the captures are no longer used.
    pub fn matchEntryRef(
        self: *const Router,
        method: std.http.Method,
        target: []const u8,
        params: *Params,
    ) ?*const Entry {
        var buffer: [max_segments][]const u8 = undefined;
        return search(self.root, splitPath(target, &buffer), target, method, params);
    }

    /// Union methods available through literal, parameter, and wildcard backtracking.
    /// Deduplicate in matching precedence and registration order; GET adds HEAD.
    /// Write at most out.len methods and return the number written.
    pub fn allowedMethods(self: *const Router, target: []const u8, out: []std.http.Method) usize {
        var buffer: [max_segments][]const u8 = undefined;
        var count: usize = 0;
        collectMethods(self.root, splitPath(target, &buffer), target, 0, out, &count);
        return count;
    }
};

fn appendMethod(out: []std.http.Method, count: *usize, method: std.http.Method) void {
    for (out[0..count.*]) |existing| {
        if (existing == method) {
            return;
        }
    }
    if (count.* < out.len) {
        out[count.*] = method;
        count.* += 1;
    }
}

fn collectMethods(
    node: *Node,
    path: PathSegments,
    target: []const u8,
    captures: usize,
    out: []std.http.Method,
    count: *usize,
) void {
    if (path.items.len == 0) {
        if (!path.overflow) collectNodeMethods(node, out, count);
        return;
    }
    const segment = path.items[0];
    for (node.literalChildren()) |child| {
        if (std.mem.eql(u8, child.segment, segment)) {
            collectMethods(child, path.next(), target, captures, out, count);
        }
    }
    for (node.parameterChildren()) |child| {
        if (captures < Params.max) {
            collectMethods(child, path.next(), target, captures + 1, out, count);
        }
    }
    for (node.wildcardChildren()) |child| {
        const offset = @intFromPtr(segment.ptr) - @intFromPtr(target.ptr);
        if (offset != 0 and captures < Params.max) collectNodeMethods(child, out, count);
    }
}

fn collectNodeMethods(node: *Node, out: []std.http.Method, count: *usize) void {
    for (node.entries.items) |entry| {
        appendMethod(out, count, entry.method);
        if (entry.method == .GET) appendMethod(out, count, .HEAD);
    }
}

const PathSegments = struct {
    items: []const []const u8,
    overflow: bool = false,

    fn next(self: PathSegments) PathSegments {
        return .{ .items = self.items[1..], .overflow = self.overflow };
    }
};

fn splitPath(path: []const u8, buffer: *[max_segments][]const u8) PathSegments {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (n == buffer.len) {
            return .{ .items = buffer[0..n], .overflow = true };
        }
        buffer[n] = segment;
        n += 1;
    }
    return .{ .items = buffer[0..n] };
}

fn insert(gpa: std.mem.Allocator, root: *Node, definition: Route) !void {
    if (definition.proxy != null and definition.on_body != null)
        return error.StreamingProxyUnsupported;
    if (definition.on_body == null and
        (definition.body_stream_init != null or definition.body_stream_deinit != null))
        return error.MissingBodyHandler;

    var buffer: [max_segments][]const u8 = undefined;
    var node = root;

    const path = splitPath(definition.path, &buffer);
    if (path.overflow) return error.TooManySegments;
    var captures: usize = 0;
    for (path.items, 0..) |segment, index| {
        const is_param = segment.len > 1 and segment[0] == ':';
        const is_wildcard = segment.len > 1 and segment[0] == '*';
        if (is_param or is_wildcard) {
            if (captures == Params.max) return error.TooManyParameters;
            captures += 1;
        }
        if (is_wildcard) {
            if (index + 1 != path.items.len) return error.NonTerminalWildcard;
            node = try node.addChild(gpa, .{ .wildcard_name = segment[1..] });
            break;
        }

        const children = if (is_param) node.parameterChildren() else node.literalChildren();
        var found: ?*Node = null;

        for (children) |child| {
            const hit = if (is_param)
                std.mem.eql(u8, child.param_name.?, segment[1..])
            else
                std.mem.eql(u8, child.segment, segment);
            if (hit) {
                found = child;
                break;
            }
        }

        if (found) |existing| {
            node = existing;
            continue;
        }

        node = try node.addChild(gpa, if (is_param)
            .{ .param_name = segment[1..] }
        else
            .{ .segment = segment });
    }

    try node.entries.append(gpa, .{
        .path = definition.path,
        .method = definition.method,
        .handler = definition.handler,
        .before_body = definition.before_body,
        .on_body = definition.on_body,
        .body_stream_init = definition.body_stream_init,
        .body_stream_deinit = definition.body_stream_deinit,
        .proxy = definition.proxy,
    });
}

fn search(
    node: *Node,
    path: PathSegments,
    target: []const u8,
    method: std.http.Method,
    params: *Params,
) ?*const Entry {
    if (path.items.len == 0) {
        return if (path.overflow) null else entryAt(node, method);
    }

    const segment = path.items[0];

    for (node.literalChildren()) |child| {
        if (std.mem.eql(u8, child.segment, segment)) {
            if (search(child, path.next(), target, method, params)) |handler| {
                return handler;
            }
        }
    }

    for (node.parameterChildren()) |child| {
        const saved = params.len;
        if (params.push(child.param_name.?, segment)) {
            if (search(child, path.next(), target, method, params)) |handler| {
                return handler;
            }
        }
        params.len = saved;
    }

    for (node.wildcardChildren()) |child| {
        const offset = @intFromPtr(segment.ptr) - @intFromPtr(target.ptr);
        if (offset == 0) {
            continue;
        }
        const saved = params.len;
        if (params.push(child.wildcard_name.?, target[offset - 1 ..])) {
            if (entryAt(child, method)) |handler| {
                return handler;
            }
        }
        params.len = saved;
    }

    return null;
}

fn entryAt(node: *Node, method: std.http.Method) ?*const Entry {
    for (node.entries.items) |*entry| {
        if (entry.method == method) {
            return entry;
        }
    }
    // Fall back from HEAD to GET; response serialization suppresses the body.
    if (method == .HEAD) {
        for (node.entries.items) |*entry| {
            if (entry.method == .GET) {
                return entry;
            }
        }
    }
    return null;
}

fn destroy(gpa: std.mem.Allocator, node: *Node) void {
    for (node.children.items) |child| {
        destroy(gpa, child);
    }
    node.children.deinit(gpa);
    node.entries.deinit(gpa);
    gpa.destroy(node);
}

fn probe(ctx: *Context) !Response {
    _ = ctx;
    return .{ .body = "ok\n" };
}

test "route registration rejects unmatchable captures and conflicting body consumers" {
    const callbacks = struct {
        fn chunk(_: *Context, _: ?*anyopaque, _: []const u8, _: bool) !void {}
        fn init(_: *Context) !?*anyopaque {
            return null;
        }
    };
    const allocator = std.testing.allocator;
    const seven = "/:a/:b/:c/:d/:e/:f/:g";
    var router = try Router.init(allocator, &.{route(.GET, seven ++ "/*rest", probe)});
    defer router.deinit();
    var params: Params = .{};
    try std.testing.expect(router.match(.GET, "/1/2/3/4/5/6/7/8/9", &params) != null);
    try std.testing.expectEqualStrings("/8/9", params.get("rest").?);

    for ([_][]const u8{ seven ++ "/:h/:i", seven ++ "/:h/*rest" }) |path| {
        try std.testing.expectError(error.TooManyParameters, Router.init(allocator, &.{
            route(.GET, path, probe),
        }));
    }
    try std.testing.expectError(error.NonTerminalWildcard, Router.init(allocator, &.{
        route(.GET, "/files/*rest/edit", probe),
    }));
    var upload = route(.POST, "/", probe);
    upload.body_stream_init = callbacks.init;
    try std.testing.expectError(error.MissingBodyHandler, Router.init(allocator, &.{upload}));
    var proxy = proxyRoute(.POST, "/", .{ .address = .loopback(8081) });
    proxy.on_body = callbacks.chunk;
    try std.testing.expectError(error.StreamingProxyUnsupported, Router.init(allocator, &.{proxy}));
}

test "segment overflow rejects definitions and cannot match a truncated request" {
    const limit_path = "/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x/x";
    const overflow_path = limit_path ++ "/unexpected";
    try std.testing.expectError(error.TooManySegments, Router.init(std.testing.allocator, &.{
        .{ .method = .GET, .path = overflow_path, .handler = probe },
    }));
    var router = try Router.init(std.testing.allocator, &.{
        .{ .method = .GET, .path = limit_path, .handler = probe },
    });
    defer router.deinit();
    var params: Params = .{};
    try std.testing.expect(params.push("existing", "retained"));
    try std.testing.expect(router.matchEntryRef(.GET, limit_path ++ "/", &params) != null);
    try std.testing.expect(router.match(.GET, overflow_path, &params) == null);
    try std.testing.expect(router.matchBody(.GET, overflow_path, &params) == null);
    try std.testing.expect(router.matchEntry(.GET, overflow_path, &params) == null);
    try std.testing.expectEqual(@as(usize, 1), params.len);
    var allowed: [8]std.http.Method = undefined;
    try std.testing.expectEqual(@as(usize, 0), router.allowedMethods(overflow_path, &allowed));

    var wildcard = try Router.init(std.testing.allocator, &.{
        .{ .method = .GET, .path = "/x/*rest", .handler = probe },
    });
    defer wildcard.deinit();
    var captures: Params = .{};
    try std.testing.expect(wildcard.match(.GET, overflow_path ++ "/", &captures) != null);
    try std.testing.expectEqualStrings(overflow_path[2..] ++ "/", captures.get("rest").?);
    try std.testing.expectEqual(@as(usize, 2), wildcard.allowedMethods(overflow_path, &allowed));
}

test "allowed methods union literal parameter and wildcard backtracking without duplicates" {
    var router = try Router.init(std.testing.allocator, &.{
        .{ .method = .POST, .path = "/files/fixed/end", .handler = probe },
        .{ .method = .GET, .path = "/files/:first/end", .handler = probe },
        .{ .method = .HEAD, .path = "/files/:second/end", .handler = probe },
        .{ .method = .DELETE, .path = "/files/*rest", .handler = probe },
        .{ .method = .POST, .path = "/files/*other", .handler = probe },
    });
    defer router.deinit();
    var allowed: [8]std.http.Method = undefined;
    const count = router.allowedMethods("/files/fixed/end/", &allowed);
    try std.testing.expectEqualSlices(
        std.http.Method,
        &.{ .POST, .GET, .HEAD, .DELETE },
        allowed[0..count],
    );
    for (allowed[0..count]) |method| {
        var params: Params = .{};
        try std.testing.expect(router.matchEntryRef(method, "/files/fixed/end/", &params) != null);
    }
    var params: Params = .{};
    try std.testing.expect(params.push("existing", "retained"));
    try std.testing.expect(router.matchEntryRef(.PATCH, "/files/fixed/end", &params) == null);
    try std.testing.expectEqual(@as(usize, 1), params.len);
    try std.testing.expect(router.matchEntryRef(.DELETE, "/files/fixed/end", &params) != null);
    try std.testing.expectEqual(@as(usize, 2), params.len);
    try std.testing.expect(params.get("first") == null);
    try std.testing.expect(params.get("second") == null);
    try std.testing.expectEqualStrings("/fixed/end", params.get("rest").?);
    var short: [2]std.http.Method = undefined;
    try std.testing.expectEqual(@as(usize, 2), router.allowedMethods("/files/fixed/end", &short));
    try std.testing.expectEqualSlices(std.http.Method, &.{ .POST, .GET }, &short);
}

test "route groups preserve pre-body policies through insertion and matching" {
    const policy = struct {
        fn check(_: *Context) !?Response {
            return .{ .status = .unauthorized };
        }
    };
    const grouped = comptime group("/api", &.{.{
        .method = .POST,
        .path = "/upload/:id",
        .handler = probe,
        .before_body = policy.check,
    }});
    var router = try Router.init(std.testing.allocator, grouped);
    defer router.deinit();
    var params: Params = .{};
    const entry = router.matchEntry(.POST, "/api/upload/42", &params).?;
    try std.testing.expectEqual(@as(?BeforeBody, policy.check), entry.before_body);
    try std.testing.expectEqualStrings("42", params.get("id").?);
}

test "literal routes match, wrong method does not" {
    const gpa = std.testing.allocator;
    var router = try Router.init(gpa, &.{
        .{ .method = .GET, .path = "/", .handler = probe },
        .{ .method = .POST, .path = "/things", .handler = probe },
    });
    defer router.deinit();

    var params: Params = .{};
    try std.testing.expectEqual(@as(?Handler, probe), router.match(.GET, "/", &params));
    try std.testing.expectEqual(@as(?Handler, probe), router.match(.POST, "/things", &params));
    try std.testing.expectEqual(@as(?Handler, null), router.match(.GET, "/things", &params));
    try std.testing.expectEqual(@as(?Handler, null), router.match(.GET, "/missing", &params));
    var allowed: [8]std.http.Method = undefined;
    const count = router.allowedMethods("/things", &allowed);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(std.http.Method.POST, allowed[0]);
    try std.testing.expectEqual(@as(usize, 0), router.allowedMethods("/missing", &allowed));
}

test "allowed methods include HEAD for GET parameter routes" {
    var router = try Router.init(std.testing.allocator, &.{
        .{ .method = .GET, .path = "/users/:id", .handler = probe },
        .{ .method = .DELETE, .path = "/users/:id", .handler = probe },
    });
    defer router.deinit();
    var allowed: [8]std.http.Method = undefined;
    const count = router.allowedMethods("/users/42", &allowed);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqual(std.http.Method.GET, allowed[0]);
    try std.testing.expectEqual(std.http.Method.HEAD, allowed[1]);
    try std.testing.expectEqual(std.http.Method.DELETE, allowed[2]);
}

test "path parameters are captured and restored between attempts" {
    const gpa = std.testing.allocator;
    var router = try Router.init(gpa, &.{
        .{ .method = .GET, .path = "/users/:id/posts/:post", .handler = probe },
        .{ .method = .GET, .path = "/users/me", .handler = probe },
    });
    defer router.deinit();

    var params: Params = .{};
    try std.testing.expectEqual(
        @as(?Handler, probe),
        router.match(.GET, "/users/42/posts/7", &params),
    );
    try std.testing.expectEqualStrings("42", params.get("id").?);
    try std.testing.expectEqualStrings("7", params.get("post").?);
    try std.testing.expectEqualStrings(
        "/users/:id/posts/:post",
        router.matchEntry(.GET, "/users/private-user/posts/private-post", &params).?.path,
    );
    try std.testing.expectEqualStrings(
        "/users/:id/posts/:post",
        router.matchEntry(.HEAD, "/users/private-user/posts/private-post", &params).?.path,
    );

    // Prefer literal siblings and discard captures from failed branches.
    var second: Params = .{};
    try std.testing.expectEqual(@as(?Handler, probe), router.match(.GET, "/users/me", &second));
    try std.testing.expectEqual(@as(usize, 0), second.len);
}

test "catch-all captures the remainder with a leading slash" {
    const gpa = std.testing.allocator;
    var router = try Router.init(gpa, &.{
        .{ .method = .GET, .path = "/static/*filepath", .handler = probe },
        .{ .method = .GET, .path = "/users/me", .handler = probe },
    });
    defer router.deinit();

    var params: Params = .{};
    try std.testing.expectEqual(
        @as(?Handler, probe),
        router.match(.GET, "/static/css/app.css", &params),
    );
    try std.testing.expectEqualStrings("/css/app.css", params.get("filepath").?);

    var bare: Params = .{};
    // A wildcard needs a remaining segment, not just its literal prefix.
    try std.testing.expectEqual(@as(?Handler, null), router.match(.GET, "/static", &bare));

    // Literal siblings retain precedence.
    var sibling: Params = .{};
    try std.testing.expectEqual(@as(?Handler, probe), router.match(.GET, "/users/me", &sibling));
}

test "borrowed entries remain stable across matches and method rollback preserves captures" {
    var definitions = [_]Route{
        .{ .method = .POST, .path = "/items/fixed", .handler = probe },
        .{ .method = .GET, .path = "/items/:id", .handler = probe },
        .{ .method = .DELETE, .path = "/files/:failed/end", .handler = probe },
        .{ .method = .GET, .path = "/files/*rest", .handler = probe },
    };
    var router = try Router.init(std.testing.allocator, &definitions);
    defer router.deinit();
    // The definitions container is no longer needed after initialization.
    definitions[1].path = "/changed";

    var params: Params = .{};
    try std.testing.expect(params.push("existing", "kept"));
    const parameter = router.matchEntryRef(.GET, "/items/fixed", &params).?;
    try std.testing.expectEqualStrings("/items/:id", parameter.path);
    try std.testing.expectEqualStrings("fixed", params.get("id").?);
    try std.testing.expectEqualStrings("kept", params.get("existing").?);

    var head_params: Params = .{};
    try std.testing.expect(
        parameter == router.matchEntryRef(.HEAD, "/items/other", &head_params).?,
    );
    try std.testing.expectEqualStrings("other", head_params.get("id").?);
    var literal_params: Params = .{};
    const literal = router.matchEntryRef(.POST, "/items/fixed", &literal_params).?;
    try std.testing.expect(literal != parameter);
    try std.testing.expectEqual(@as(usize, 0), literal_params.len);
    const copied = router.matchEntry(.GET, "/items/copied", &literal_params).?;
    try std.testing.expectEqualStrings(parameter.path, copied.path);
    try std.testing.expectEqual(parameter.handler, copied.handler);

    var fallback_params: Params = .{};
    try std.testing.expect(fallback_params.push("existing", "kept"));
    const wildcard = router.matchEntryRef(.GET, "/files/value/end", &fallback_params).?;
    try std.testing.expectEqualStrings("/files/*rest", wildcard.path);
    try std.testing.expectEqualStrings("/value/end", fallback_params.get("rest").?);
    try std.testing.expect(fallback_params.get("failed") == null);
    try std.testing.expectEqual(@as(usize, 2), fallback_params.len);
    try std.testing.expect(
        router.matchEntryRef(.PUT, "/files/value/end", &fallback_params) == null,
    );
    try std.testing.expectEqual(@as(usize, 2), fallback_params.len);
    try std.testing.expectEqualStrings("kept", fallback_params.get("existing").?);
    try std.testing.expectEqualStrings("/value/end", fallback_params.get("rest").?);
    try std.testing.expectEqualStrings("/items/:id", parameter.path);
    var final_params: Params = .{};
    try std.testing.expect(
        parameter == router.matchEntryRef(.GET, "/items/final", &final_params).?,
    );
}

test "literal method mismatch falls back to a parameter without changing path precedence" {
    var router = try Router.init(std.testing.allocator, &.{
        .{ .method = .DELETE, .path = "/items/*rest", .handler = probe },
        .{ .method = .GET, .path = "/items/:id", .handler = probe },
        .{ .method = .POST, .path = "/items/fixed", .handler = probe },
        .{ .method = .GET, .path = "/items/other", .handler = probe },
    });
    defer router.deinit();

    for ([_]std.http.Method{ .GET, .HEAD }) |method| {
        var params: Params = .{};
        const entry = router.matchEntry(method, "/items/fixed", &params).?;
        try std.testing.expectEqualStrings("/items/:id", entry.path);
        try std.testing.expectEqual(@as(usize, 1), params.len);
        try std.testing.expectEqualStrings("fixed", params.get("id").?);
    }

    var literal_params: Params = .{};
    const literal = router.matchEntry(.POST, "/items/fixed", &literal_params).?;
    try std.testing.expectEqualStrings("/items/fixed", literal.path);
    try std.testing.expectEqual(@as(usize, 0), literal_params.len);

    var allowed: [8]std.http.Method = undefined;
    const count = router.allowedMethods("/items/fixed", &allowed);
    try std.testing.expectEqualSlices(
        std.http.Method,
        &.{ .POST, .GET, .HEAD, .DELETE },
        allowed[0..count],
    );
}

test "parameter alternatives retain order and roll captures back before wildcard fallback" {
    var router = try Router.init(std.testing.allocator, &.{
        .{ .method = .DELETE, .path = "/files/*deleted", .handler = probe },
        .{ .method = .GET, .path = "/files/:first/left", .handler = probe },
        .{ .method = .POST, .path = "/files/:second/right", .handler = probe },
        .{ .method = .GET, .path = "/files/*rest", .handler = probe },
        .{ .method = .POST, .path = "/files/fixed", .handler = probe },
        .{ .method = .GET, .path = "/files/:second/left", .handler = probe },
    });
    defer router.deinit();

    var first_params: Params = .{};
    const first = router.matchEntry(.HEAD, "/files/value/left", &first_params).?;
    try std.testing.expectEqualStrings("/files/:first/left", first.path);
    try std.testing.expectEqualStrings("value", first_params.get("first").?);
    try std.testing.expect(first_params.get("second") == null);

    var second_params: Params = .{};
    const second = router.matchEntry(.POST, "/files/value/right", &second_params).?;
    try std.testing.expectEqualStrings("/files/:second/right", second.path);
    try std.testing.expectEqualStrings("value", second_params.get("second").?);
    try std.testing.expect(second_params.get("first") == null);

    var wildcard_params: Params = .{};
    try std.testing.expect(wildcard_params.push("existing", "kept"));
    const wildcard = router.matchEntry(.GET, "/files/value//right/", &wildcard_params).?;
    try std.testing.expectEqualStrings("/files/*rest", wildcard.path);
    try std.testing.expectEqual(@as(usize, 2), wildcard_params.len);
    try std.testing.expectEqualStrings("kept", wildcard_params.get("existing").?);
    try std.testing.expectEqualStrings("/value//right/", wildcard_params.get("rest").?);
    try std.testing.expect(wildcard_params.get("first") == null);
    try std.testing.expect(wildcard_params.get("second") == null);
    try std.testing.expect(wildcard_params.get("deleted") == null);

    try std.testing.expect(router.matchEntry(.PUT, "/files/value/right", &wildcard_params) == null);
    try std.testing.expectEqual(@as(usize, 2), wildcard_params.len);
    try std.testing.expectEqualStrings("/value//right/", wildcard_params.get("rest").?);

    var allowed: [8]std.http.Method = undefined;
    const parameter_count = router.allowedMethods("/files/value/right", &allowed);
    try std.testing.expectEqualSlices(
        std.http.Method,
        &.{ .POST, .DELETE, .GET, .HEAD },
        allowed[0..parameter_count],
    );
    const wildcard_count = router.allowedMethods("/files/value/unknown", &allowed);
    try std.testing.expectEqualSlices(
        std.http.Method,
        &.{ .DELETE, .GET, .HEAD },
        allowed[0..wildcard_count],
    );
}

test "router initialization cleans up every failed allocation while inserting child groups" {
    const allocation = struct {
        fn check(gpa: std.mem.Allocator) !void {
            var router = try Router.init(gpa, &.{
                .{ .method = .GET, .path = "/*rest", .handler = probe },
                .{ .method = .GET, .path = "/:first/a", .handler = probe },
                .{ .method = .POST, .path = "/a", .handler = probe },
                .{ .method = .GET, .path = "/:second/b", .handler = probe },
                .{ .method = .POST, .path = "/*other", .handler = probe },
                .{ .method = .GET, .path = "/b", .handler = probe },
                .{ .method = .GET, .path = "/c", .handler = probe },
                .{ .method = .GET, .path = "/d", .handler = probe },
                .{ .method = .GET, .path = "/e", .handler = probe },
                .{ .method = .GET, .path = "/f", .handler = probe },
                .{ .method = .GET, .path = "/g", .handler = probe },
                .{ .method = .GET, .path = "/h", .handler = probe },
                .{ .method = .GET, .path = "/a/:id/end", .handler = probe },
            });
            defer router.deinit();

            var params: Params = .{};
            const entry = router.matchEntry(.GET, "/value/b", &params).?;
            try std.testing.expectEqualStrings("/:second/b", entry.path);
            try std.testing.expectEqualStrings("value", params.get("second").?);
            try std.testing.expect(params.get("first") == null);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocation.check, .{});
}
