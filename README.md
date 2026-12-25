# mox

An HTTP/1.1 framework built on a native asynchronous I/O core, using **Zig 0.17.1**.
Routing, middleware, streaming, WebSocket, SSE, reverse proxying, static files and templates
share the core's TCP completion loop and operation deadlines.

## Installation

Use exactly Zig **0.17.1**. Add the framework to your application:

```sh
zig fetch --save=mox git+https://github.com/lovez-dev/mox.git#main
```

In `build.zig`:

```zig
const dep = b.dependency("mox", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("mox", dep.module("mox"));
```

```zig
const std = @import("std");
const mox = @import("mox");

fn hello(_: *mox.server.Context) !mox.response.Response {
    return .{ .body = "hello\n" };
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .routes = &.{.{ .method = .GET, .path = "/", .handler = hello }},
    });
}
```

Run the [basic server](examples/basic.zig) with `zig build run`, the
[task board](examples/board/main.zig) with `zig build run-board`, or the
[bookmark form](examples/templates/main.zig) with `zig build run-templates`.
All listen on `127.0.0.1:8080` by default. To change the board port, use
`zig build run-board -- 8081`. The board embeds its assets and stores up to 64 tasks.
The bookmark example accepts HTTP(S) links and redirects to the rendered list after each save.
It holds up to 64 bookmarks including the sample link. Restarting either example resets its data.
Deploy behind a TLS-terminating proxy for HTTPS.

## Runtime

The [I/O core](io-core/README.md) supplies the native TCP loops: io_uring on Linux, IOCP on
Windows, and kqueue on macOS/FreeBSD. The HTTP transport adapter uses its `IoRuntime`
for accept, active connections, reads, writes and deadlines. A bounded executor handles
blocking application callbacks and disk work. Complete sends track partial writes, and
connection teardown waits for operations to retire before releasing their buffers.
Linux requires kernel 5.19 or newer with io_uring enabled and permitted by host policy;
RECV uses `IORING_RECVSEND_POLL_FIRST`. Initialization and operation errors are surfaced
without selecting an alternate backend.
Already-buffered HTTP/1.1 requests can share a bounded response batch (at most 16 requests
and 64 KiB). Responses retain wire order; streams, files and protocol upgrades flush preceding
ordinary responses before continuing. In-flight limits and absolute deadlines still apply.

While an ordinary keepalive batch is sending, the server may prefetch one additional 16 KiB
read into separate storage. It waits for SEND to retire before parsing or dispatching that
input. Idle expiry requests cancellation and waits for the receive's actual terminal result,
so a successful receive already queued for delivery is preserved.

The framework exports `mox.io` for HTTP-facing address, filesystem and transport utilities.
`mox.io.core` exposes the underlying I/O package. The core can also be developed independently
from `io-core/` with the same compiler. Its public API is experimental; native UDP integration,
DNS and TLS are outside the native TCP runtime.

## Application APIs

Use the namespaces `mox.server`, `mox.router`, `mox.response`, `mox.middleware`,
`mox.template`, `mox.multipart`, `mox.websocket`, `mox.sse`, `mox.observability` and `mox.http`.
See the [examples](examples) and [server configuration](src/server/config.zig).

The [feature and verification map](docs/features.md) documents the supported HTTP/1.1 surface
and its tests. Request helpers include typed JSON, decoded query/form fields and cookies;
responses support typed JSON and runtime redirects. `Route.on_body` accepts both Content-Length
and chunked uploads, including streaming multipart parsing, without retaining the whole body.
Use `Route.before_body` for authentication before upload initialization or consumption; the
built-in `bearerGuard(verify)` rejects unauthorized requests before body callbacks run.
Handler middleware wraps the completed request and does not authorize earlier upload side effects.

Set `blocking_handlers` to run route, not-found and error handlers on the bounded executor.
The pre-body guard still runs on the event loop. If it raises an error, the worker maps it
without invoking the route or consuming the body. Stream callbacks, including cleanup after
built-in middleware failures, always run on the loop and must not block.

Configure connection, in-flight request, body, output queue and memory limits in
`mox.server.Config`. Pass owned application data through `application_state`; keep it valid
until `serve` returns and synchronize access from worker callbacks. `ServerControl` provides
explicit shutdown and close requests; shutdown grants a request grace period and then waits
for I/O and worker retirement.

Metrics, rate-limit state and request-ID state are caller-owned and must outlive every server
borrowing them. Diagnostics and request logging are opt-in. CORS requires explicit allowed
origins. Templates validate models and escaping at compile time; embedded files are immutable
build outputs, while disk static files use the blocking executor.

## Development

From the repository root:

```sh
zig build check test
zig build check test -Doptimize=ReleaseSafe
```

The test suite replays HTTP, multipart, proxy and WebSocket round trips with fixed
fragment sizes and payload lengths from 0 to 255 bytes. Run just these checks with
`zig build test-protocols`. On Linux, `zig build test-protocols --fuzz=1K -j2` also
varies binary payloads, masks and split points, as in CI. Zig 0.17.1 does not support
`--fuzz` on Windows.

Exercise HTTP, WebSocket, SSE, disk files, proxying, worker callbacks and shutdown over real TCP:

```sh
zig build http-smoke-server -Doptimize=ReleaseSafe
python tests/http/smoke.py zig-out/bin/mox-http-smoke
```

On Windows, append `.exe` to the executable path.
For a longer stability check, add `--soak-seconds 300` to the Python command (15–86400
seconds per handler mode). The client exercises pipelining, echo and disk reads while
idle sockets and incomplete uploads expire. It checks request accounting and cleanup
between rounds and after shutdown. Use the printed server PIDs for external memory
and handle sampling. This is a correctness check, not a throughput benchmark.

The [HTTP stability workflow](.github/workflows/stability.yml) runs Sundays at 03:23 UTC.
On Linux, Windows and macOS, it runs each handler mode for one hour (`--soak-seconds 3600`)
and repeats the TCP regression suite after each mode. For a manual run, choose 30 (default),
300 or 3600 seconds per mode in GitHub Actions. An independent
Linux job runs `zig build test-protocols --fuzz=100K -j2` on both triggers.

From `io-core/`, run `zig build test -Doptimize=ReleaseSafe` for the core's unit and native-loop
suite. HTTP performance comparisons against pinned axum and fasthttp versions run only in
GitHub Actions; see the [benchmark guide](bench/http/README.md) for workloads, CPU isolation,
raw artifacts and acceptance criteria.

CI uses one job each on Linux, Windows and macOS, with the same Zig version and ReleaseSafe
configuration for the HTTP framework and I/O core. Each job also runs the HTTP protocol
regression client; Linux also checks formatting across the repository. A separate manually
triggered performance workflow executes the comparison suite. Sanitizers and cross-compilation
are additional verification tools; performance measurements are restricted to GitHub Actions.

The separate [FreeBSD native tests](.github/workflows/freebsd.yml) workflow boots an amd64
FreeBSD 15.2 VM and builds and runs both suites and the TCP client inside the guest. Run it
from Actions with **Run workflow**, or use `gh workflow run freebsd.yml --ref main`. It also
runs when the workflow file changes on `main`. Cross-compilation alone does not exercise kqueue.

## License

[MIT](LICENSE).
