//! Server configuration, request observations, and default handlers.

const std = @import("std");
const mox_io = @import("mox_io");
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

pub const Backend = mox_io.Backend;

pub const Config = struct {
    /// Run route, not_found and error handlers on the existing I/O worker pool.
    /// before_body stays on the loop; its errors go to the worker without reading the body.
    /// Callbacks may overlap across requests. Body, stream and SSE callbacks stay on the
    /// loop. Request storage is retained until running callbacks return.
    blocking_handlers: bool = false,
    backend: Backend = .auto,

    /// Shared executors must outlive serve(); disable only when no blocking/file/DNS work is used.
    executor: mox_io.ExecutorSelection = .{ .threads = 2 },

    /// Optional embedded files, kept valid until serve() returns; disk is the fallback.
    assets: ?*const mox_io.fs.EmbeddedFs = null,

    /// Called on the loop after listening begins, with the bound address.
    ready: ?*const fn (mox_io.types.Address) void = null,

    /// Optional cross-thread shutdown/close handle; must outlive serve().
    control: ?*@import("control.zig").ServerControl = null,

    /// Runs once after response completion or request interruption.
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
    /// Borrowed middleware state; keep each instance stable until this server stops.
    rate_limit_state: ?*@import("../middleware/rate_limit.zig").RateLimitState = null,
    request_ids: ?*@import("../middleware/logging.zig").RequestIds = null,
    gpa: std.mem.Allocator,
    address: mox_io.types.Address,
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

    /// Aggregate dynamic framework/request memory budget across active connections, excluding
    /// kernel and loop infrastructure; 0 is unlimited.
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

    /// Maximum request processing time in milliseconds; expiry closes the connection. Default
    /// 30s; 0 is unlimited.
    request_timeout_ms: u32 = 30_000,

    /// Fallback for handler errors. By default clients receive a generic JSON 500.
    /// `on_request_complete` receives the original error name when configured.
    error_handler: ErrorHandler = defaultErrorHandler,

    /// Fallback for unmatched routes. Defaults to status 404 and not found.
    not_found: Handler = defaultNotFound,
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
