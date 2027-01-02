# mox

Mox is an HTTP/1.1 framework for **Zig 0.17.1**. Use it to build JSON APIs, serve HTML
and files, stream uploads and responses, or send updates over WebSockets and server-sent events.

Mox uses IOCP on Windows and kqueue on macOS and FreeBSD. On Linux, Mox prefers
io_uring and falls back to epoll when the kernel or host policy prevents its use.
Select a backend with `mox.server.Config.backend`.
For HTTPS, HTTP/2 or HTTP/3, put a reverse proxy in front of Mox.

[Quick start](#quick-start) · [Web API](docs/web.md) · [Deployment](#deployment) ·
[Examples](#examples)

## Quick start

In an empty directory, create a Zig application and add Mox as a dependency.

```sh
zig init
zig fetch --save=mox git+https://github.com/lovez-dev/mox.git#main
```

Commit the generated `build.zig.zon` to pin the resolved revision and package hash.
In `build.zig`, add these lines just before `b.installArtifact(exe);`.

```zig
const mox = b.dependency("mox", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("mox", mox.module("mox"));
```

Replace `src/main.zig` with a server that reads a name from the request path.

```zig
const std = @import("std");
const mox = @import("mox");

fn hello(ctx: *mox.server.Context) !mox.response.Response {
    const name = ctx.param("name") orelse return error.MissingName;
    const body = try std.fmt.allocPrint(ctx.gpa, "Hello, {s}!\n", .{name});
    return .{ .body = body };
}

pub fn main() !void {
    try mox.server.serve(.{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .routes = &.{
            .{ .method = .GET, .path = "/hello/:name", .handler = hello },
        },
    });
}
```

Start the server with `zig build run`. Send a request from another terminal.

```console
$ curl http://127.0.0.1:8080/hello/Ada
Hello, Ada!
```

Stop the example with Ctrl+C. Mox releases allocations made through `ctx.gpa` when
the request ends. Keep any other borrowed response buffers valid until the send completes.

## API reference

- [Web framework](docs/web.md) covers [server limits](docs/web.md#server-configuration),
  [request handling](docs/web.md#request-context), streaming, templates and metrics.
- I/O is provided by [iobolt](https://github.com/lovez-dev/iobolt), re-exported as `mox.io`.
  See the [iobolt API](https://github.com/lovez-dev/iobolt/blob/main/API.md) for loop
  lifecycle, TCP, files, workers, cancellation and embedded resources.

Use the reference from the same revision as your dependency. For an HTTP service,
set limits such as `.max_body_size = 1024 * 1024` on `mox.server.Config`. For a standalone
I/O application, import `iobolt` directly.

## Examples

Run `zig build run` from the repository root to start [Hello](examples/hello.zig).
Try `curl http://127.0.0.1:8080/` in another terminal. Each example opens with its
command and expected result. Stop the server before starting another on the same port.

| Example | Run from a checkout |
| --- | --- |
| [Routing](examples/routing.zig) | `zig build run-routing` |
| [JSON](examples/json.zig) | `zig build run-json` |
| [Shared state](examples/state.zig) | `zig build run-state` |
| [Authentication](examples/middleware.zig) | `zig build run-middleware` |
| [Uploads](examples/upload.zig) | `zig build run-upload` |
| [WebSocket](examples/websocket.zig) | `zig build run-websocket` |
| [Server-sent events](examples/sse.zig) | `zig build run-sse` |
| [HTML templates](examples/templates/main.zig) | `zig build run-templates` |
| [Reverse proxy](examples/proxy.zig) | `zig build run-proxy` |

For the proxy, keep Hello running on port 8080 and connect to port 8081.
For authentication, set `MOX_DEMO_TOKEN` to the same 32 random hex digits in both terminals.

## Deployment

Build the application with `-Doptimize=ReleaseSafe`. Put a reverse proxy in front for
TLS and HTTP/2 or HTTP/3, and forward HTTP/1.1 to Mox on loopback or a private network.
Configure WebSocket upgrades and SSE streaming on the proxy for routes that use them.

Choose connection, request, body and memory limits for the workload. Enable access logs,
diagnostics and metrics through `mox.server.Config`. Connect the application's service-stop
handling to `ServerControl.shutdown()` and wait for `serve()` to return before releasing
shared state. The shutdown grace period does not bound a running handler's duration.

See [deployment](docs/web.md#deployment), [limits](docs/web.md#limits-and-timeouts),
[execution and shutdown](docs/web.md#execution-and-shutdown), and
[observability](docs/web.md#observability) for configuration and ownership rules.

## API compatibility

On Zig 0.17.1, Mox 0.1.x patch releases preserve documented application calls,
configuration literals using defaults, callback signatures and ownership rules.
This covers the [public modules](src/root.zig) `server`, `router`, `http`, `response`,
`middleware`, `multipart`, `template`, `websocket`, `sse` and `observability`, types in
their signatures, and the `embed` and `templates` build helpers.
The I/O surface is re-exported from iobolt; its compatibility follows the iobolt package.
Use a default branch when matching extensible errors.
Changes that require application edits ship in a new minor version with migration notes.
Binary compatibility and struct layout are outside this guarantee.

Mox depends on the `iobolt` package for I/O. Native drivers, `io.core`, scheduler
internals and test hooks can change between iobolt patches.

## Development

Run these commands from the repository root:

| Command | Purpose |
| --- | --- |
| `zig build check` | Check formatting and compile tests and examples. |
| `zig build test -Doptimize=ReleaseSafe` | Run the framework tests. |
| `zig build test-api` | Test public APIs and real loopback connections. |
| `zig build test-protocols` | Replay protocol round trips. |
| `zig build bench-check -Dbench=true` | Compile the benchmark programs. |
| `zig build bench-test` | Test load response validation, deadlines and measurement windows. |
| `zig build bench -Dbench=true -Doptimize=fast` | Run the zlap microbenchmarks. |
| `zig build bench-load -Doptimize=fast -- 16 2000` | Run loopback HTTP load: connections and duration in ms. |

The zlap dependency is fetched lazily when `-Dbench=true` is enabled.
The loopback load window includes connection setup and counts only complete, validated
200 responses observed within the window. Later responses are reported separately as
`Drained`; they do not contribute to throughput or mean latency. Each request has a
10-second I/O deadline, including fragmented reads.

On Linux, run `zig build test-protocols --fuzz=1K` to vary payloads and fragment boundaries.
Linux CI also installs the checked-out commit in a fresh project and tests the public
modules and the `embed()` build helper.

When changing a public API, update its reference and any affected examples in the same change.

## License

[MIT](LICENSE).
