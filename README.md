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

Run the [basic server](examples/basic.zig) with `zig build run`, or the
[in-memory task board](examples/board/main.zig) with `zig build run-board`.
Both listen on `127.0.0.1:8080` by default. Pass a different board port with
`zig build run-board -- 8081`. The board embeds its assets and stores up to 64 tasks;
restarting clears them. Deploy behind a TLS-terminating proxy for HTTPS.

## Runtime

The [I/O core](io-core/README.md) supplies the native TCP loops: epoll on Linux, IOCP on
Windows, and kqueue on macOS/FreeBSD. The HTTP transport adapter uses its `IoRuntime`
for accept, active connections, reads, writes and deadlines. A bounded executor handles
blocking application callbacks and disk work. Complete sends track partial writes, and
connection teardown waits for operations to retire before releasing their buffers.

The framework exports `mox.io` for HTTP-facing address, filesystem and transport utilities.
`mox.io.core` exposes the underlying I/O package. The core can also be developed independently
from `io-core/` with the same compiler. Its public API is experimental; native UDP integration,
DNS and TLS are outside the native TCP runtime.

## Application APIs

Use the namespaces `mox.server`, `mox.router`, `mox.response`, `mox.middleware`,
`mox.template`, `mox.multipart`, `mox.websocket`, `mox.sse`, `mox.observability` and `mox.http`.
See the [examples](examples) and [server configuration](src/server/config.zig).

Set `blocking_handlers` to run handlers on the bounded executor. Configure connection,
in-flight request, body, output queue and memory limits in `mox.server.Config`. Pass owned
application data through `application_state`; keep it valid until `serve` returns and
synchronize access from worker callbacks. `ServerControl` provides explicit shutdown and close
requests; shutdown grants a request grace period and then waits for I/O and worker retirement.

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

Exercise HTTP, WebSocket, SSE, disk files, proxying, worker callbacks and shutdown over real TCP:

```sh
zig build http-smoke-server -Doptimize=ReleaseSafe
python tests/http/smoke.py zig-out/bin/mox-http-smoke
```

On Windows, append `.exe` to the executable path.

From `io-core/`, run `zig build test -Doptimize=ReleaseSafe` for the core's unit and native-loop
suite. Optional performance tooling and its pinned Tokio reference are documented in
[the benchmark guide](io-core/bench/README.md).

CI uses one job each on Linux, Windows and macOS, with the same Zig version and ReleaseSafe
configuration for the HTTP framework and I/O core. Each job also runs the HTTP protocol
regression client; Linux also checks formatting across the repository. Benchmarks, sanitizers
and additional cross-compilation remain optional local checks.
FreeBSD still requires validation on a native runner.

## License

[MIT](LICENSE).
