//! Server configuration, request observations, and default handlers.

const std = @import("std");
const iobolt = @import("iobolt");
const context = @import("../context.zig");

const Context = context.Context;
const Handler = context.Handler;
const ErrorHandler = context.ErrorHandler;
const Response = @import("../response.zig").Response;
const Route = @import("../router.zig").Route;

/// Borrowed only during on_request_complete. Path is the matched route template
/// or "(unmatched)"; raw paths, query strings and route parameter values are excluded.
/// The template is bounded to 256 bytes; callbacks run on the loop and must return promptly.
pub const RequestEvent = struct {
    request_id: u64,
    method: []const u8,
    path: []const u8,
    path_truncated: bool,
    status: u16,
    duration_ms: u64,
    completed: bool,
    error_name: ?[]const u8,
};

pub const Backend = iobolt.Backend;

pub const Config = struct {
    /// Run route, not_found and error handlers on the existing I/O worker pool.
    /// Guard and upload callbacks run on the loop. Their errors also use the worker
    /// error handler, without consuming any remaining body or dispatching the route.
    /// Callbacks may overlap across requests. Body, stream and SSE callbacks stay on the
    /// loop. Request storage is retained until running callbacks return.
    blocking_handlers: bool = false,
    /// Linux auto selection prefers io_uring and falls back to epoll during setup.
    /// An explicit backend is required to initialize successfully.
    backend: Backend = .auto,

    /// With io_uring, briefly poll for a pending read after a write completes.
    /// Disable to favor lower CPU use over keepalive latency.
    uring_spin_after_write: bool = true,

    /// Shared executors must outlive serve(). Blocking handlers and disk files need one.
    executor: iobolt.ExecutorSelection = .{ .threads = 2 },

    /// Optional embedded files, kept valid until serve() returns; disk is the fallback.
    assets: ?*const iobolt.fs.EmbeddedFs = null,

    /// Called on the loop after listening begins, with the bound address.
    ready: ?*const fn (iobolt.Address) void = null,

    /// Optional cross-thread shutdown/close handle; must outlive serve().
    control: ?*@import("control.zig").ServerControl = null,

    /// Runs once after response completion or request interruption. A WebSocket
    /// upgrade completes when the HTTP 101 response has been sent.
    on_request_complete: ?*const fn (RequestEvent) void = null,

    /// Optional diagnostics sink; disabled by default. Event slices are callback-scoped.
    /// Callbacks run synchronously on the owning loop and must return promptly.
    on_diagnostic: ?@import("../diagnostics.zig").Sink = null,

    /// Optional caller-owned counters. Keep the collector alive at a stable address
    /// until this server stops. Sharing a collector explicitly aggregates servers.
    /// Null disables counters and uses request_id zero for lifecycle callbacks.
    metrics: ?*@import("metrics.zig").Collector = null,
    /// Application-owned data, borrowed until serve returns after worker and I/O retirement.
    /// Keep its address stable; synchronize access when callbacks use worker threads.
    application_state: ?*anyopaque = null,
    /// Set together with application_state by withState. Keep both fields unchanged.
    state_type: ?*const u8 = null,
    /// Borrowed middleware state; keep each instance stable until this server stops.
    rate_limit_state: ?*@import("../middleware/rate_limit.zig").RateLimitState = null,
    request_ids: ?*@import("../middleware/logging.zig").RequestIds = null,
    gpa: std.mem.Allocator,
    address: iobolt.Address,
    routes: []const Route,

    /// Maximum concurrent connections. At capacity, stop accepting and leave new connections in
    /// the kernel backlog.
    max_connections: usize = 1024,

    /// Per-server requests from parsed head through response completion; SSE holds its slot for
    /// the stream lifetime; 0 disables.
    max_inflight_requests: usize = 0,

    /// Maximum upgraded WebSocket connections, independent of ordinary request capacity; 0
    /// disables this limit.
    max_websocket_connections: usize = 256,

    /// Per-server fixed one-second window, shared across all routes; 0 disables.
    max_requests_per_second: u32 = 0,

    /// Includes the router and one deadline slot per configured connection at startup,
    /// plus live connection and request storage. Excludes the kernel and I/O loop.
    /// Zero disables the limit.
    max_memory_bytes: usize = 256 * 1024 * 1024,

    /// Usable request-arena capacity retained per idle HTTP connection; 0 frees all.
    /// Retained storage stays in max_memory_bytes and is reclaimed under pressure.
    request_arena_retain_bytes: usize = 8 * 1024,

    /// WebSocket frame/message and queued output byte limits, per connection.
    ws_max_message_size: usize = 1024 * 1024,
    ws_max_queue_size: usize = 4 * 1024 * 1024,

    /// Maximum idle time between requests in milliseconds; 0 disables it.
    idle_timeout_ms: u32 = 60_000,

    /// Backoff after an accept failure, in milliseconds.
    accept_backoff_ms: u32 = 50,

    /// Request grace period during shutdown, in milliseconds. 0 cancels immediately; I/O
    /// reclamation is awaited separately.
    shutdown_timeout_ms: u32 = 5_000,

    /// Maximum request body size in bytes. Exceeding it returns 413; 0 is unlimited.
    max_body_size: usize = 4 * 1024 * 1024,

    /// Time from the first request bytes through HTTP processing. Expiry closes
    /// the connection even if a worker is still running. The callback must return
    /// before its storage can be reclaimed. Loop callbacks must not block. 0 disables.
    request_timeout_ms: u32 = 30_000,

    /// Fallback for route, guard, and upload callback errors. Defaults to a generic
    /// JSON 500. Upload failures close the connection after the error response.
    /// `on_request_complete` receives the original error name when configured.
    error_handler: ErrorHandler = defaultErrorHandler,

    /// Fallback for unmatched routes. Defaults to status 404 and not found.
    not_found: Handler = defaultNotFound,

    /// Borrow a mutable single-item pointer for Context.state(T). The value must
    /// stay at its original address until serve returns, including during shutdown.
    pub fn withState(self: Config, value: anytype) Config {
        const pointer = @typeInfo(@TypeOf(value)).pointer;
        if (@TypeOf(value) != *pointer.child or pointer.child == anyopaque) {
            @compileError("withState expects a naturally aligned mutable *T");
        }
        var result = self;
        result.application_state = value;
        result.state_type = context.stateType(pointer.child);
        return result;
    }
};

pub fn defaultNotFound(_: *Context) !Response {
    return .{ .status = .not_found, .body = "not found\n" };
}

/// Return a stable client-facing error without including the internal error name.
pub fn defaultErrorHandler(_: *Context, _: anyerror) Response {
    return .{
        .status = .internal_server_error,
        .content_type = "application/json",
        .body = "{\"code\":\"internal_server_error\",\"message\":\"Internal server error\"}\n",
    };
}
