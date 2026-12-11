# mox

Native asynchronous I/O and an HTTP framework in Zig. This repository currently contains two
independent packages with different compiler requirements:

| Package | Zig | Entry point | Status |
| --- | --- | --- | --- |
| [I/O core](io-core/README.md) | **0.17.1** | `io-core/` | Native TCP, operation deadlines and bounded cooperative scheduling |
| HTTP framework | **0.14.1** | Repository root | HTTP/1.1, routing, middleware, WebSocket, SSE, static files and templates |

The new I/O core is developed in `io-core/`. The HTTP framework and its existing `mox.io` runtime
have not been migrated to Zig 0.17.1 and do not use the new core yet. Run each package's build
commands from its own directory with its required compiler.

## I/O core — Zig 0.17.1

The core provides native TCP listeners and active IPv4/IPv6 connections using Linux epoll,
Windows IOCP and macOS/FreeBSD kqueue. `IoRuntime` adds per-operation deadlines and a bounded
FIFO callback scheduler. Storage is allocated during initialization; read/write buffers remain
borrowed until their completions are consumed and released.

```sh
git clone https://github.com/lovez-dev/mox.git
cd mox/io-core
zig version
zig build
zig build test -Doptimize=ReleaseSafe
```

Use exactly Zig **0.17.1** for these commands. See the [I/O core README](io-core/README.md) for
API usage, cancellation, shutdown and ownership rules. The public API is experimental. Native
UDP integration and worker-thread execution are not implemented; FreeBSD needs native runtime
validation. Optional [benchmarks](io-core/bench/README.md) run separately from CI.

## HTTP framework — Zig 0.14.1

From a Zig **0.14.1** application, add the root package:

```sh
zig fetch --save=mox git+https://github.com/lovez-dev/mox.git#main
```

Attach it in `build.zig`:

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

From the repository root, run the basic server with `zig build run`, or the in-memory task board
with `zig build run-board`. Both listen on loopback port 8080 by default. The board embeds its
assets and stores up to 64 tasks; restarting clears them. Deploy behind a TLS-terminating proxy
for HTTPS.

Public namespaces include `mox.server`, `mox.router`, `mox.response`, `mox.middleware`,
`mox.template`, `mox.multipart`, `mox.websocket`, `mox.sse`, `mox.observability`, `mox.io`
and `mox.http`. The HTTP package's `mox.io` is separate from the Zig 0.17.1 core.

Handler execution and admission are explicit: configure `blocking_handlers`, `executor` and
`max_inflight_requests` on `mox.server.Config`. Pass application-owned state through
`application_state` and synchronize shared worker access. Metrics, rate-limit state and request-ID
state are also caller-owned and must outlive their borrowing servers. CORS requires explicit
allowed origins. Diagnostics and metrics are opt-in; see the [examples](examples) and
[server API](src/server.zig) for configuration.

## Development and CI

For the HTTP package, using Zig 0.14.1 from the repository root:

```sh
zig build check test
```

For the I/O core, using Zig 0.17.1 from `io-core/`:

```sh
zig fmt --check .
zig build test -Doptimize=ReleaseSafe
```

CI runs one HTTP check/test job on Linux and one ReleaseSafe I/O-core test job each on Linux,
Windows and macOS. Both workflows filter changes to their package paths. Benchmarks, sanitizers,
additional examples and cross-compilation remain optional local checks.

## License

[MIT](LICENSE).
