# Web API

[Quick start](../README.md#quick-start) · [I/O runtime](https://github.com/lovez-dev/iobolt/blob/main/API.md) ·
[Compatibility](../README.md#api-compatibility)

Use `@import("mox")` for the [application modules](../src/root.zig). This reference
uses `Context` for `mox.server.Context`, `Response` for `mox.response.Response` and
`[]const u8` for borrowed byte strings. Method tables omit the receiver.

| I want to | Start here |
| --- | --- |
| Start, limit or stop a service | [Server configuration](#server-configuration) |
| Deploy behind a reverse proxy | [Deployment](#deployment) |
| Match a URL and extract data | [Routes](#routes) · [Request context](#request-context) |
| Validate access or handle an upload | [Middleware](#middleware) · [Uploads](#uploads) |
| Send a response | [Responses](#responses) · [Files and streams](#files-and-streams) |
| Forward or stream data | [Proxy](#proxy) · [WebSocket](#websocket) · [SSE](#sse) |
| Render a page | [HTML templates](#html-templates) |
| Measure or parse requests | [Observability](#observability) · [HTTP codec](#http-codec) |

## Server configuration

After [adding Mox](../README.md#quick-start), use this as `src/main.zig`.
Run `zig build run` and request `curl http://127.0.0.1:8080/api/books/42`.
The response is `{"id":"42","currency":"USD"}`.

```zig
const std = @import("std");
const mox = @import("mox");
const Context = mox.server.Context;
const Response = mox.response.Response;

const Store = struct { currency: []const u8 };

fn book(ctx: *Context) !Response {
    const store = try ctx.state(Store);
    const id = try ctx.requireParam("id");
    return Response.json(ctx.gpa, .{ .id = id, .currency = store.currency });
}

pub fn main() !void {
    var store: Store = .{ .currency = "USD" };
    const api = comptime mox.router.group("/api", &.{
        mox.router.route(.GET, "/books/:id", book),
    });
    const config: mox.server.Config = .{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .routes = api,
    };
    try mox.server.serve(config.withState(&store));
}
```

[`mox.server.serve(config: Config) !void`](../src/server.zig) runs on the calling thread.
Supply an allocator, an `io.Address` and a slice of routes. Keep their backing storage and
every borrowed object alive until `serve` returns. Startup can fail during route validation,
allocation, driver initialization or binding. Use `.ready = onReady` with
`fn onReady(bound: mox.io.Address) void` to learn the bound address, including the port
chosen for `loopback(0)`. This callback runs on the loop after listening starts.

### Limits and timeouts

[`Config`](../src/server/config.zig) uses bytes and milliseconds. Limits apply per server
unless a row names a smaller scope. Optional callbacks, assets, control, counters and
application or middleware state default to `null`.

| Field | Default | Effect |
| --- | ---: | --- |
| `max_connections` | 1024 | Stop accepting at capacity. Valid range 1–1,000,000. |
| `max_inflight_requests` | 0 | Excess requests get 503. SSE retains a slot until close. |
| `max_requests_per_second` | 0 | Fixed one-second window across routes. Excess requests get 429. |
| `max_websocket_connections` | 256 | Separate session quota. Excess upgrades get 503. |
| `max_memory_bytes` | 256 MiB | Router, deadlines, connections and requests. Excludes loop and OS. |
| `request_arena_retain_bytes` | 8 KiB | Budgeted idle storage per connection. Zero frees it. |
| `max_body_size` | 4 MiB | Reject oversized bodies with 413, including streamed data. |
| `ws_max_message_size` | 1 MiB | Per-connection frame and message limit. |
| `ws_max_queue_size` | 4 MiB | Per-connection WebSocket output queue limit. |
| `idle_timeout_ms` | 60000 | Wait for a new request on an idle connection. |
| `request_timeout_ms` | 30000 | First bytes through HTTP completion, including 101. Excludes SSE. |
| `accept_backoff_ms` | 50 | Delay before retrying a failed accept. |
| `shutdown_timeout_ms` | 5000 | Grace period for active requests. Zero cancels immediately. |

Zero disables the in-flight, rate, WebSocket **count**, dynamic memory, body size,
idle and request limits. It has no such general meaning for other options.

The server allocates one deadline slot per configured connection at startup, even with
workers disabled. The queue currently needs 64 bytes per slot on 64-bit targets
(64 KiB for 1024 connections). Leave room for routing and live requests too. If the
budget cannot cover startup allocations, `serve` returns `error.OutOfMemory`.

### Execution and shutdown

- `Config.backend` defaults to `.auto`; see the
  [I/O backend options](https://github.com/lovez-dev/iobolt/blob/main/API.md#platforms-and-options).
  On Linux, the server tries io_uring first and falls back to epoll if the kernel lacks
  support or host policy blocks setup. Resource exhaustion still fails startup.
  Set `.backend = .epoll` or `.backend = .uring` to require that driver without fallback.
- With io_uring, `uring_spin_after_write = true` briefly polls for reads after writes.
  Set it to `false` to reduce CPU use. Other drivers ignore this option.
- `executor = .{ .threads = 2 }` supplies workers for disk access and blocking work.
  A shared executor must outlive the server. `blocking_handlers = false` runs handlers
  on the loop. Setting it to `true` moves routes, their middleware, `not_found` and
  `error_handler` to workers. Combining it with `.disabled` returns `InvalidConfiguration`.
- Guards, upload callbacks, response producers, SSE callbacks and lifecycle hooks must
  return promptly. A blocking loop callback also delays deadlines for other clients.
  Use `ctx.deadline_ns` with the same monotonic clock and poll `ctx.isCanceled()` during
  long work. Expiry closes the connection. A worker retains its thread and request
  storage until it returns. Give external calls their own timeout.
- Initialize `var control: mox.server.ServerControl = .{};` and pass `.control = &control`.
  From another thread, `control.shutdown()` requests a drain and `control.close()` requests
  immediate cancellation. Both return immediately and close takes priority.
  [`getState()`](../src/server/control.zig) reports `idle`, `running`, `draining` or `stopped`.
  Wait for `serve` to return before reclaiming resources. Pending I/O and workers can
  outlast the grace period. Reuse of a started control returns `ControlAlreadyUsed`.
  The application owns OS signal and service-manager integration. Mox leaves signal
  handlers unchanged; stopping the process directly does not request this drain.

### Deployment

Mox accepts HTTP/1.1. Terminate HTTPS and HTTP/2 or HTTP/3 at a reverse proxy and
forward HTTP/1.1 to a loopback or private-network address. Configure the proxy to
forward WebSocket upgrades and allow SSE responses to stream as events arrive.
Forwarding headers remain ordinary request headers; `ctx.peer` identifies the
socket peer. If proxy-header rate limiting is enabled, the trusted proxy must
overwrite the identity headers described under [middleware](#middleware).

Each `serve()` invocation owns one listening address and one I/O loop on its calling
thread. Executor threads handle disk operations and blocking callbacks. For multiple
I/O loops, start separate server instances with distinct addresses or ports and
distribute requests at the reverse proxy. Configure limits separately for each
instance, including any long-lived WebSocket or SSE connections.

Build the application with `-Doptimize=ReleaseSafe` and choose explicit
[limits and timeouts](#limits-and-timeouts) for its workload. The server memory
budget excludes the I/O runtime, executor, thread stacks and kernel buffers; include
those allocations when sizing a process or container. Use
[access logs, diagnostics and metrics](#observability) to monitor the service, and
connect application stop requests to the [shutdown control](#execution-and-shutdown).

### Sharing a worker pool

Use `.executor = .{ .shared = &pool }` when multiple servers need the same
[executor](https://github.com/lovez-dev/iobolt/blob/main/API.md#workers-and-shared-executors). Reserve one client per server and
enough jobs for all attached loops. For this version, a [server](../src/server/runtime.zig)
with a connection limit of `n` reserves `4 * n + 16` operations and `3 * n + 1` resources.
At the default 1024 connections, one server needs 7185 jobs. The standalone executor
default of 4096 would cause `error.Capacity` at startup.

For one server at the default limit, initialize the pool before constructing `config`.
Add the shared executor field above to the configuration. The default server-owned
pool already sizes itself automatically.

```zig
var pool: mox.io.Executor = undefined;
try pool.init(mox.io.mem.page_allocator.allocator(), .{
    .clients = 1,
    .jobs = 7185,
    .threads = 2,
});
defer pool.deinit() catch |err| std.process.fatal("executor deinit failed: {t}", .{err});
```

## Routes

[`mox.router`](../src/router.zig) constructs routes that borrow their paths.

| Call | Result |
| --- | --- |
| `route(method: std.http.Method, path: []const u8, handler: Handler)` | Returns a `Route`. |
| `group(comptime prefix, comptime defs)` | Prefix each path verbatim and return `[]const Route`. |
| `routes(comptime groups)` | Flatten a tuple of slices in order, e.g. `routes(.{ api, public })`. |
| `proxyRoute(method, path, options: ProxyOptions)` | A route for a [fixed upstream](#proxy). |

Matching skips empty slash-separated segments. It tries literals before `:name` and
finally `*path`. For `/files/*path`, a request
for `/files/css/app.css` captures `/css/app.css` including the slash. A wildcard requires
a remaining segment. At the same node an explicit HEAD wins, otherwise GET handles HEAD
without sending its body. A known path with no matching method returns 405 and `Allow`.
An unknown path uses `Config.not_found`, a `Handler` returning 404 by default.

Registration rejects more than 32 segments (`TooManySegments`), more than eight captures
(`TooManyParameters`), or a wildcard before the end (`NonTerminalWildcard`).
See [routing](../examples/routing.zig) and [the upload callbacks](#uploads).

For standalone routing, call `try Router.init(gpa, definitions)` and defer `router.deinit()`.
Pass `(method, path, &params)` to the following methods, using the path without its query.
Start with `var params: mox.router.Params = .{};` for each lookup.

- `match` returns `?Handler`. `matchBody` returns `?BodyChunkHandler` and can capture
  parameters even when a matched route has no body hook.
- `matchEntry` returns `?Entry` by value. `matchEntryRef` returns `?*const Entry` valid
  until deinit. Successful matches append captures, and misses preserve the prior length.
  `params.get(name)` borrows the target. Capture names borrow route definitions.
  `params.push(name, value)` returns `false` at `Params.max`.
- `allowedMethods(path, out: []std.http.Method) usize` writes at most `out.len` distinct
  methods and returns the count written. GET also contributes HEAD.

## Request context

A `mox.server.Handler` is a `*const fn (*Context) anyerror!Response`. The
[context](../src/context.zig) and its request are valid during the callback.
Use `ctx.gpa` for dynamic response data so it survives the handler. Copy data to
application storage before keeping it beyond request cleanup.

`ctx.request` points to an [`http.Request`](../src/http.zig). Its `target` includes the
query, `path` excludes it, and `head` holds the raw header block. Read `method`, `version`
and `keep_alive` directly. `ctx.route_path` is the matched template or `null`.
`ctx.peer` identifies the socket peer independently of forwarding headers.
`ctx.body` contains the buffered bytes, or an empty slice after streaming.

| Call on `ctx` | Result and key behavior |
| --- | --- |
| `param(name)`, `query(name)` | `?[]const u8`. Raw value. Query skips bare keys. |
| `paramDecoded(name)`, `queryDecoded(name)` | `!?[]const u8`. Decode the selected value. |
| `form(name)`, `formDecoded(name)` | `!?[]const u8`. A bare key gives an empty value. |
| `request.header(name)` | `?[]const u8`. First case-insensitive match, trimmed. |
| `cookie(name)` | `?[]const u8`. First matching name in the first Cookie field, verbatim. |
| `requireParam(name)`, `requireQuery(name)` | `![]const u8` or `MissingParam`, `MissingQuery`. |
| `requireForm(name)`, `requireHeader(name)` | `![]const u8` or `MissingForm`, `MissingHeader`. |
| `json(comptime T)` | `!std.json.Parsed(T)`. Check the media type separately and read `.value`. |
| `state(comptime T)` | `!*T`. Retrieve the configured application object. |
| `isCanceled()` | `bool`. Checks server cancellation and the optional absolute deadline. |

The four required accessors return raw values. Query lookup uses the first exact encoded
name. Form lookup decodes field names and compares them case-sensitively.
Form access requires `application/x-www-form-urlencoded` or returns `InvalidContentType`.
`form` leaves values encoded. `formDecoded` decodes them. Both validate field names.
`mox.server.urlDecode(gpa, bytes) ![]const u8` decodes `%XX` and turns `+` into a space,
even for `paramDecoded`. Malformed escapes yield `InvalidEncoding`. Without either
marker the result borrows the input. Otherwise the allocator owns an exact-size result.
Using the request arena handles both lifetimes.

`ctx.json(T)` can fail on malformed data, a type mismatch or allocation failure.
Use `defer parsed.deinit();` after success and keep parsed values in scope while encoding
the response. See [JSON validation and error mapping](../examples/json.zig).

`config.withState(&store)` returns a new configuration borrowing a naturally aligned
mutable `*T`. Keep the object at a stable address through shutdown and synchronize access
across workers. See the [atomic counter](../examples/state.zig). Without a binding,
`ctx.state(T)` returns `MissingApplicationState`. A mismatched type or untyped binding
returns `InvalidApplicationState`.

## Middleware

[`mox.middleware.compose(comptime wrappers, comptime terminal) Handler`](../src/middleware.zig)
wraps a handler at compile time. Each `Middleware` has type `fn (comptime next: Handler) Handler`.
The first wrapper runs first and sees the final response on the way out. A wrapper may
return early. For example, replace `book` in the route above with `protectedBook`.

```zig
const protectedBook = mox.middleware.compose(.{
    mox.middleware.securityHeaders(.{}),
    mox.middleware.requireHeader("X-Client", "catalog"),
}, book);
```

The outer wrapper adds headers even to a 401. Send `-H 'X-Client: catalog'` to pass
this example check. For credentials, use a verifier and TLS. Choose the hook by **when**
it must run. Handler wrappers run after the body. A guard runs before upload side effects.

| Factory or wrapper | Behavior |
| --- | --- |
| `requireHeader(name, value)` | Exact value match or 401. Use for fixed protocol values. |
| [`bearerAuth(verify)`](../src/middleware/auth.zig) | Check one Bearer credential. |
| `bearerGuard(verify)` | Return a `router.BeforeBody` guard for `Route.before_body`. |
| `bodyLimit(max_bytes)` | Reject oversized buffered bodies with 413. |
| [`cache(max_age_seconds)`](../src/middleware/cache.zig) | Set public caching on 2xx responses. |
| [`requestId`](../src/middleware/logging.zig) | Add `X-Request-Id` or return 503 without state. |
| `jsonLog` or `logging` | Log successful handler returns to stdout. |

Set `Config.max_body_size` to bound buffering before `bodyLimit` runs. Apply `cache` only
to public data. Put `jsonLog` outside `requestId` to include the response ID in the log.

`BearerVerifier` is `*const fn (*Context, []const u8) anyerror!bool`. The token borrows
request headers. False, absent, malformed or duplicate credentials produce a 401 challenge.
Verifier errors go to `error_handler`. See [the authentication example](../examples/middleware.zig).

### Policy options

- [`cors(CorsOptions)`](../src/middleware/cors.zig) defaults to no allowed origins,
  `allow_credentials = false` and `max_age_seconds = 86400`. `allow_methods` defaults to
  GET, HEAD, POST, PUT, DELETE, PATCH and OPTIONS. `allow_headers` defaults to Content-Type,
  Authorization and Accept. Register an OPTIONS route with the wrapper for preflight
  responses (204). A wildcard must be the sole origin and requires credentials disabled.
- [`securityHeaders(SecurityHeadersOptions)`](../src/middleware/security.zig) defaults to
  `nosniff = true`, `referrer_policy = "strict-origin-when-cross-origin"` and
  `frame_options = "DENY"`. The handler's existing fields take priority.
  `content_security_policy` and `hsts` default to null. Enable HSTS only under HTTPS.
  `HstsOptions` defaults to 31536000 seconds with subdomains and preload disabled.
- [`rateLimit(RateLimitOptions)`](../src/middleware/rate_limit.zig) uses a fixed window.
  Set `.rate_limit_state = &limits` with `var limits: mox.middleware.RateLimitState = .{};`.
  Missing state gives 503. Defaults are `max_requests = 100` and `window_ms = 60000`.
  Rejections return 429 with Retry-After and a configurable `message`. Identical policies
  share a global bucket in that state. Enable `trust_proxy_headers` only if a trusted proxy
  overwrites X-Real-IP and X-Forwarded-For. The first present field supplies the bucket key,
  with a 64-byte limit. The state holds 1024 buckets and replaces the oldest window.
- Initialize `mox.middleware.RequestIds` with `.{}` for `requestId`. Its atomic `next() u64`
  starts at zero. Keep both middleware state objects stable while serving.

## Uploads

For a small multipart form, check the media type first. Use
[`mox.multipart.extractBoundary(content_type) ?[]const u8`](../src/multipart.zig)
to borrow one unambiguous boundary. Then call `try mox.multipart.parse(ctx.body, boundary, out)`.
It writes into `out: []Part` and returns the count. Use only `out[0..count]`. Each
`Part` borrows `name`, `filename`, `content_type` and `data` from the body. Treat the
filename as client metadata. The [upload example](../examples/upload.zig) accepts one
file and reports its size without opening any client-supplied path.

### Streaming input

For large bodies, set `on_body` on a `Route`. The server accepts both Content-Length
and chunked uploads. All four hooks run on the loop. The signatures below describe
the functions behind the optional callback pointers.

| Route field | Function | Contract |
| --- | --- | --- |
| `before_body` | `fn (*Context) anyerror!?Response` | Return null to proceed. |
| `body_stream_init` | `fn (*Context) anyerror!?*anyopaque` | Create per-upload state. |
| `on_body` | `fn (*Context, ?*anyopaque, []const u8, bool) anyerror!void` | Consume bytes. |
| `body_stream_deinit` | `fn (*Context, ?*anyopaque) void` | Release per-upload state. |

An early guard response skips the body and closes the connection after the response.
Without an initializer, `on_body` receives null state. Its last argument flags the final
chunk. After successful initialization, the server calls the configured cleanup once,
including on interruption.

Copy any bytes you need after the callback. Wire boundaries may change. A valid body has
one final call, possibly empty. A truncated body can end without it. On success the route
handler runs with an empty `ctx.body`. On guard, initialization or chunk errors, Mox uses
`error_handler` and closes the connection. A failed initializer must clean up its own work.
Registration rejects state hooks without `on_body` (`MissingBodyHandler`) and streaming
proxy routes (`StreamingProxyUnsupported`).

For streaming multipart data, keep one `mox.multipart.StreamParser` per request.

1. `try StreamParser.init(allocator, boundary)` copies a valid boundary of 1–126 bytes.
2. Call `try parser.feed(chunk, final, state, handler)` for each chunk. The handler has
   type `*const fn (?*anyopaque, StreamEvent) anyerror!void`. Events are `part_begin`
   with metadata, `part_data` with bytes, `part_end`, then `complete`. Event slices
   expire on callback return. Never re-enter the parser from a handler.
3. Call `parser.deinit()` once after successful initialization, even on errors. Callbacks
   already dispatched stay effective. Start a fresh parser for the next message.

The stream parser limits each part's headers to 16 KiB excluding the final
`\r\n\r\n` and accepts at most 32 parts. Each `feed` copies the entire input chunk
before parsing it. Bound chunk sizes because the pending buffer may retain capacity
until `deinit`, even after the handler has consumed the bytes. Buffered parsing uses
the caller's output capacity. `ParseError` includes `MissingBoundary`, `InvalidBoundary`,
`InvalidParameter`, `TruncatedBody` and `TooManyParts`. Map expected input errors to
client responses explicitly. Allocation and callback errors can also propagate.

## Responses

Return a [`mox.response.Response`](../src/response.zig) from each handler.
Defaults are `.ok`, an empty body, `text/plain; charset=utf-8` and no extra headers.
The server borrows body bytes, the header array, header names and values, and file
paths through transmission. Use literals or `ctx.gpa`. A stack-local header array
expires too early. Mox owns Content-Length, Transfer-Encoding and Connection.

| Constructor | Result |
| --- | --- |
| `Response.withJson(bytes) Response` | Label existing JSON bytes without validation or copying. |
| `Response.json(gpa, value) !Response` | Serialize a Zig value to JSON using the allocator. |
| `Response.redirect(comptime url, status) Response` | Use a static Location header. |
| `Response.redirectTo(gpa, url, status) !Response` | Validate and copy a runtime URL. |
| `mox.response.problem(gpa, status, title, detail) !Response` | Return an RFC 9457 JSON problem. |

Use a redirect status in 300–399 except 304. `redirectTo` returns `InvalidRedirect` for
other statuses, empty URLs, spaces or control bytes. The problem helper uses
`type = "about:blank"` and the supplied status, title and detail.

Use `Config.error_handler` of type `*const fn (*Context, anyerror) Response` for errors
propagated by application callbacks. The default sends a generic JSON 500. Return a
response directly for expected client errors. For example, add this handler next to `book`.

```zig
fn preference(ctx: *Context) !Response {
    const theme = ctx.query("theme") orelse
        return mox.response.problem(ctx.gpa, .bad_request, "Missing theme", "Set ?theme=dark");
    if (!std.mem.eql(u8, theme, "dark")) return .{ .status = .bad_request };

    const headers = try ctx.gpa.alloc(mox.response.Header, 1);
    headers[0] = try mox.response.setCookieHeader(ctx.gpa, "theme", theme, .{});
    return .{ .headers = headers, .body = "Saved" };
}
```

`setCookieHeader(gpa, name, value, options: CookieOptions) !Header` defaults to
`path = "/"`, `http_only = true`, `secure = false`, `same_site = "Lax"` and
`max_age = null` (session). Set `secure` for HTTPS. An empty path or SameSite omits
that attribute. `max_age` uses seconds. Check for `InvalidCookieName`, `InvalidCookieValue`,
`InvalidCookiePath` or `InvalidSameSite` in addition to allocation errors.

## Files and streams

Set `.file_path` and `.content_type` to serve a file. For example, use
`mox.router.route(.GET, "/static/*path", mox.middleware.staticDir("public"))`.
[`staticDir`](../src/middleware/static_files.zig) percent-decodes the capture named `path`
once, preserving literal `+`, and picks a media type from the decoded filename. Invalid
encoding or an unsafe decoded path returns 400. Unknown extensions default to
`application/octet-stream`. Serve a directory whose contents and links you control.

- `Config.assets` borrows an [embedded filesystem](https://github.com/lovez-dev/iobolt/blob/main/API.md#embeddedfs). Lookup strips leading slashes.
  A miss falls back to the original path on disk. Embedded hits have no automatic
  validators or ranges. To require embedded access only, read from the image explicitly.
- Disk access needs an executor. For a 200 GET or HEAD, Mox supplies ETag, Last-Modified
  and Accept-Ranges and evaluates conditional requests. A single byte range on GET can
  produce 206 or 416. Malformed and unsupported ranges fall back to the full file.
  See [file response rules](../src/server/file_response.zig).

For generated output, set `.stream` to a `mox.response.Stream`. It takes precedence over
`file_path` and `body`. Supply `state: *anyopaque` and
`next: *const fn (*anyopaque, *mox.response.StreamWriter) anyerror!void`.
The loop requests another chunk only after sending the previous one.

- Check `writer.capacity()` and call `try writer.writeAll(bytes)`. Each call to `next`
  must produce bytes or call `writer.finish()`. Writes may return `NoSpaceLeft` or
  `StreamFinished`. Never retain the writer.
- HEAD skips `next`. A producer error closes the connection without a success terminator.
  HTTP/1.1 is required for chunked output.
- Optional `close: *const fn (*anyopaque, Stream.End) void` runs once on the loop with
  `complete`, `failed` or `cancelled`. State may use `ctx.gpa` through this callback.

## Proxy

Run `zig build run-hello` and `zig build run-proxy` in separate terminals, then request
`curl http://127.0.0.1:8081/`. The [proxy example](../examples/proxy.zig) sends the
request to `127.0.0.1:8080` and returns `Hello, Mox!`.

`mox.router.proxyRoute(method, path, options) Route` requires `ProxyOptions.address`,
a numeric `mox.io.Address`. The original request target, query and Host are forwarded.
Mox removes hop-by-hop fields and sends the decoded body with a single Content-Length.
Proxy routes require Host, including for HTTP/1.0; a missing Host returns 400.
It buffers both directions and closes the client connection after forwarding.
For HTTP/1.0 clients, it suppresses informational responses and decodes chunked bodies
to a close-delimited response; trailers are discarded. HEAD and 304 responses retain
Content-Length metadata when present. `OPTIONS *` can be forwarded by registering an
OPTIONS proxy route with the path `"*"`.

- `timeout_ms = 10000` bounds upstream I/O. Zero removes the upstream limit. An earlier
  HTTP deadline still applies and may close the client before a response is available.
- `max_response_bytes = 8 * 1024 * 1024` bounds the upstream response including headers.
  Each informational or final response head is limited to 64 KiB.
  The normal server body limit applies to the incoming request. Use `before_body` for
  authorization. `on_body` cannot be combined with a proxy.
- Upstream timeout completions map to 504. Invalid, oversized or failed upstream
  responses can produce 502. Use a separate proxy for DNS, TLS or streaming upstream SSE.

## WebSocket

Register GET and return `Response.upgrade(handler)`. The [echo server](../examples/websocket.zig)
accepts connections at `ws://127.0.0.1:8080/ws`. A valid HTTP/1.1 version-13 handshake
with no body receives 101. Invalid client handshakes receive 400, exhausted capacity 503.

To choose a subprotocol, add one `Sec-WebSocket-Protocol` header containing a single
token offered by the client. Additional ordinary headers survive the upgrade. Invalid
selections or attempts to set other Sec-WebSocket fields or framing headers produce 500.

Choose a callback in [`mox.websocket`](../src/websocket.zig).

- `Handler = *const fn (Connection, Message) void` runs on the loop for reassembled text
  and binary messages, ping, pong and valid peer close frames. Mox answers ping.
- `WorkHandler = *const fn (?*anyopaque, std.mem.Allocator, Message) anyerror![]const u8`
  runs on a worker. Pass it to `Response.upgradeBlocking(state, handler)`. Each connection
  processes data messages serially and sends one text reply per result.

In a loop callback, inspect `msg.opcode` and `msg.data`. Calls to `conn.sendText(bytes)`
and `conn.sendBinary(bytes)` copy bytes into the queue.
Handle [`SendError`](../src/websocket/types.zig)
values `Closed`, `MessageTooLarge`, `QueueFull`, `OutOfMemory` and `InvalidUtf8`.
Successful queueing does not guarantee delivery. `conn.close()` requests closure.
Never retain a connection handle or pass it to another thread.

For blocking messages, keep state alive through session retirement. The result can
borrow the input, state or supplied arena. Do not keep the arena or message after
return. A worker error closes the session with code 1011. Control frames stay on the loop.

## SSE

Return `Response.sse(handler)` for HTTP/1.1 server-sent events. A
[`mox.sse.Handler`](../src/sse.zig) is a `*const fn (mox.sse.Writer) bool`.
The [events example](../examples/sse.zig) sends two progress events and one done event.
Run `curl -N http://127.0.0.1:8080/events` to watch them.

- HEAD returns the SSE media type and chunked metadata without invoking the producer.
  As for GET, HTTP/1.1 is required.
- `writer.send(event, data) void` copies an event. An empty name uses the default
  message event. Encoding failure, allocation failure or exceeding the 64 KiB pending
  output budget before framing closes the connection. The call reports no delivery status.
- Return `true` to continue. Sending data schedules the next call after the send.
  With no output, `writer.setTick(interval_ms)` controls the timer. The default is
  1000 ms. Zero disables ticks. With ticks disabled, returning without sending an event
  ends the stream even if the callback returns `true`.
- Return `false` or call `writer.close()` to finish after queued events. Use the writer
  only during the callback on the loop. Keep work bounded and do not sleep there.

## HTML templates

Use an inline [`mox.template.Template(source, Model)`](../src/template.zig) for a
small page. With the imports from the first example, add the following handler.

```zig
const Greeting = mox.template.Template("<p>Hello, {{ name }}!</p>", struct {
    name: []const u8,
});

fn greet(ctx: *Context) !Response {
    const name = try ctx.queryDecoded("name") orelse "guest";
    const html = try Greeting.renderAlloc(ctx.gpa, .{ .name = name }, .{});
    return .{ .content_type = "text/html; charset=utf-8", .body = html };
}
```

For files, call [`@import("mox").templates(b, options)`](../build/templates.zig)
in `build.zig`. It accepts `TemplateOptions` and returns `*std.Build.Module`.
With `mox` bound to the dependency from the quick start, attach the
generated module to the executable. Use a source directory with ordinary `.html`
files and a module exporting `pub const Home = struct { name: []const u8 };`.

```zig
const views = @import("mox").templates(b, .{
    .directory = b.path("views"),
    .models = b.createModule(.{ .root_source_file = b.path("models.zig") }),
    .mox = mox.module("mox"),
    .entries = &.{.{ .path = "home.html", .model = "Home" }},
});
exe.root_module.addImport("views", views);
```

Use `@import("views").get("home.html")` in place of `Greeting`.
See the [page handler](../examples/templates/main.zig), [model](../examples/templates/models.zig)
and [view](../examples/templates/views/home.html). The helper rejects generated
directories and symlinks. Limits are 32 directory levels below the root, 4096 directory
entries, 1024 HTML files and 1024 registered entries.

For compile-time sources, `Bundle(sources, entries)` takes `[]const Source` with
`.path` and `.text`, and `[]const Entry` with `.path` and `.Model`. All entries are
checked when the bundle is evaluated. Sources must be UTF-8, at most 1 MiB each and
8 MiB in total. `get(comptime path)` returns a renderer type.

### Syntax and rendering

- `{{ name }}` escapes values for the surrounding HTML context. Use `Url.init(bytes)`
  for URL attributes. Relative paths and HTTP(S) URLs are supported. Invalid URLs
  return `InvalidUrl`. Keep the original bytes unchanged through rendering.
- `{{{ html }}}` requires `SafeHtml.fromTrusted(bytes)`. Supply balanced, trusted markup.
  This constructor does no sanitization.
- Use `{% if user %}...{% else %}...{% endif %}` and
  `{% for item in items %}...{% else %}...{% endfor %}`. Loops expose `loop.index`
  and `loop.last`. Use `{% include "item.html" with item %}` for partials.
  Layouts use `{% extends "base.html" %}` and named `{% block content %}...{% endblock %}`.
  See [working syntax examples](../src/template/tests.zig).

| Renderer method | Storage and failures |
| --- | --- |
| `renderInto(buffer, value, limits) ![]u8` | Return a slice of caller storage. |
| `renderAlloc(gpa, value, limits) ![]u8` | Two passes. Free the result or release its arena. |
| `renderTo(writer, value, limits) !void` | Call `writeAll` synchronously. |

Keep the model unchanged for the entire render. On `renderInto` failure, including
`BufferTooSmall`, discard any prefix. A failed `renderTo` may leave visible partial output.

[`Limits`](../src/template/runtime.zig) defaults to 1 MiB output, 8 MiB input,
100000 iterations and 1000000 work units. Set `max_output_bytes`, `max_input_bytes`,
`max_iterations` and `max_work` to adjust them. Input, iteration and work budgets
accumulate across both passes of `renderAlloc`. Exceeding these returns the corresponding
`OutputLimitExceeded`, `InputLimitExceeded`, `IterationLimitExceeded` or `WorkLimitExceeded`.
Invalid text, numbers and URLs can fail rendering. A caller-owned atomic flag in
`cancelled` can stop it with `Cancelled`. Supply `diagnostic: ?*Diagnostic` for path,
line, column, layout expansion and phase on failure.

## Observability

Set `.metrics = &counters` with `var counters: mox.observability.Collector = .{};`.
Keep it stable until all servers using it stop. Sharing aggregates counters.
[`getMetrics(&counters) Metrics`](../src/server/metrics.zig) reads independent atomic
counters for active connections and requests, total requests and errors, completions,
aborts, status classes and cumulative duration buckets in milliseconds. Concurrent
updates can occur between reads. `total_errors` counts handler failures independently
of response status. The duration bounds are 1, 5, 10, 50, 100, 500, 1000 and 5000 ms.
The collector assigns request IDs independently of the middleware's `X-Request-Id`.

- `metricsHandler` is a JSON route handler. It includes the current request and returns
  503 if metrics are disabled. Restrict access to authorized clients.
- `.on_request_complete = mox.observability.jsonAccessLog` logs the final outcome to
  stdout. Alternatively supply `fn (event: mox.observability.RequestEvent) void`.
  Read `request_id` (zero without metrics), `method`, `path`, `path_truncated`, `status`,
  `duration_ms`, `completed` and `error_name`. The path is a route template limited to
  256 bytes or `"(unmatched)"`. A WebSocket request completes when 101 is sent.
  Choose this hook or `middleware.jsonLog` to avoid duplicate access records.
- `.on_diagnostic = mox.observability.jsonDiagnosticLog` logs runtime failures.
  A custom `fn (event: mox.observability.DiagnosticEvent) void` receives the event kind,
  level, error name and optional native error, phase, attempt and retry delay.
  [Both hooks](../src/observability.zig) run synchronously. Copy any slices you keep.

## HTTP codec

Use [`mox.http`](../src/http.zig) when you already own the byte stream. Ordinary
handlers receive a parsed request. All parser byte limits here treat zero literally,
unlike `Config.max_body_size`.

1. `parse(buf) ParseResult` handles one request without a body limit.
   `parseWithLimit(buf, max_body_size)` rejects a declared oversize body early.
   `parseHeadWithLimit(buf, max_body_size)` can return a partial Content-Length body.
   Possible tags are `incomplete`, `request`, `malformed`, `body_too_large` and
   `expectation_failed`. The request head limit is 64 KiB.
2. A `Request` borrows the input. Inspect `body_complete`, `body_expected` and
   `chunked` before using `body`. Use `consumed` to locate subsequent bytes.
   `rebaseHead(request, input, stable_head) Request` requires an exact copy of the
   parsed prefix through the terminating blank line. It resets the body for later parsing.
3. For chunked input, parsing stops at the first chunk-size line.
   `decodeChunked(gpa, input, limit) !ChunkedResult` returns `incomplete`, `malformed`,
   `body_too_large` or `done`. Free `done.body` with `gpa` and advance by `done.consumed`.
   To retain progress, use `var decoder: mox.http.ChunkedDecoder = .{};` and
   `try decoder.decode(gpa, input, limit)`. On incomplete input, retain the old prefix
   and append new bytes. Start each new body with a fresh decoder.
4. For incremental consumption, `ChunkedStreamDecoder.next(input, limit) !Step` takes
   only unconsumed wire bytes. Advance by `consumed`, process borrowed `data` before
   reusing storage and stop at `done`. Call `reset()` for the next body. Chunk lines
   are limited to 8 KiB and cumulative metadata to 64 KiB. Close on `MalformedChunkedBody`
   or `BodyTooLarge`.
5. `serialize(resp, keep_alive, head_only, buf) ![]const u8` writes a wire
   `mox.http.Response` to caller storage. `head_only` suppresses bytes while retaining
   the declared length. `bodyAllowed(status)` excludes 1xx, 204, 205 and 304.
   For a separately written body, leave `body` empty and set `body_length`.
   With `chunked = true` the codec writes the transfer header and copies any supplied
   body verbatim. The caller supplies chunk framing.
   Handle `InvalidHeader` and `NoSpaceLeft` before sending anything.
