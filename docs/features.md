# Web framework features and verification

Mox targets bounded HTTP/1.1 applications on Zig 0.17.1. Linux uses native io_uring;
Windows uses IOCP; macOS and FreeBSD use kqueue. The framework integrates the same
`io-core` runtime as standalone users, rather than maintaining a second TCP loop.

## Application surface

| Capability | Public entry point | Verification |
| --- | --- | --- |
| Static, parameter and wildcard routes; method and HEAD handling; route groups | `mox.router` | Router unit tests and `tests/http/smoke.py` |
| Per-request state, application state and path/query access | `mox.server.Context` | Context and router unit tests |
| Typed JSON decoding/encoding and runtime redirects | `Context.json`, `Response.json`, `Response.redirectTo` | Context/response unit tests and HTTP smoke |
| URLencoded forms and cookie access | `Context.form`, `formDecoded`, `requireForm`, `cookie` | Context unit tests and HTTP smoke |
| Complete request bodies and bounded streaming uploads | `Route.on_body` | Split Content-Length/chunked, malformed framing, EOF, keepalive and limits in HTTP smoke |
| Streaming multipart uploads | `mox.multipart` with `Route.on_body` | Multipart unit tests and fragmented multipart HTTP smoke |
| Composable middleware, CORS, headers, cache, logging and rate limits | `mox.middleware` | Middleware unit tests |
| Bearer authentication hooks and opt-in security headers | `Route.before_body`, `mox.middleware.bearerGuard`, `bearerAuth`, `securityHeaders` | Rejected uploads have no body side effects; credential/error, policy-header and allocation-failure cleanup tests |
| Static files, embedded resources and templates | `mox.middleware.staticDir`, `mox.template` | Static/template tests, negative compilation fixtures, disk file HTTP smoke |
| Bounded demand-driven responses | `Response.stream` | Chunked response, HEAD and close callback HTTP smoke |
| WebSocket text/binary, fragments, control messages and blocking workers | `mox.websocket` | Unit tests and bidirectional HTTP smoke |
| Server-sent events | `mox.sse` | Wire-format unit tests and HTTP smoke |
| Upstream HTTP proxy | Proxy routes | HTTP smoke verifies headers, status, query, complete binary body and EOF |
| Request limits, deadlines, bounded worker jobs and backpressure | `mox.server.Config` | Parser/runtime/transport unit tests and limit/worker HTTP smoke |
| Graceful shutdown and cancellation | `mox.server.ServerControl`, transport close | Idle and incomplete-request shutdown HTTP smoke; native and HTTP transport lifecycle tests |
| Metrics, request IDs and explicit logging | `mox.observability` | Logging/metrics unit tests |

Request-owned allocations use `ctx.gpa`; borrowed response data must remain alive until
transmission finishes. Loop callbacks must return promptly; opt into bounded blocking
workers for blocking application work. All body limits include incrementally decoded
chunked bytes. Streaming callbacks borrow their input only during the callback.

## Transport and operational boundaries

TLS termination and certificate management currently belong to a front proxy such as
Caddy, nginx or a load balancer; the server itself listens for HTTP. HTTP/2 and HTTP/3
can terminate at that proxy. Configure CORS and authentication explicitly for your app.
Database drivers, ORM, durable sessions and user/account policy remain application concerns.

Filesystem-backed `200` responses to GET and HEAD support `If-None-Match` and
`If-Modified-Since` (IMF-fixdate), in that order. The default weak `ETag` uses file size
and the filesystem modification timestamp, including available subsecond precision.
It cannot distinguish equal-size edits that preserve that timestamp. `Last-Modified` has
one-second precision. A match returns `304` without reading the file body.

GET supports a single byte range (`start-end`, `start-`, or `-suffix`). A satisfiable
range returns `206`; an unsatisfiable one returns `416` with `Content-Range: bytes */size`.
Malformed or multiple ranges and unknown units are ignored. HEAD ignores Range.
`If-Range` requires an exact strong ETag supplied by the handler. Weak tags and dates
fall back to the complete response because file metadata cannot prove byte identity.
Embedded assets use the in-memory path without automatic validators or range handling.

Upstream proxy routes currently use numeric IP endpoints and buffer complete requests and
responses within configured limits. They do not provide upstream SSE pass-through, a
connection pool or DNS discovery. Outbound proxy mode is not an unrestricted forward proxy.

Network event ownership is single-threaded per loop. The HTTP executor provides genuine
worker threads for blocking handlers and file jobs; it does not make the native I/O loop
multi-owner. Resource tables, operations and completion storage are bounded at initialization.

## Evidence and performance

`zig build check test http-smoke-server -Doptimize=ReleaseSafe` builds the framework,
examples, template generator and negative template fixtures. It also runs the embedded
asset generator and compiles its consumer; `test` verifies generated paths, file bytes and
read-only access. The normal CI additionally builds and runs `examples/io/embed` through
the public `embed()` build helper. Run the resulting protocol server with
`tests/http/smoke.py` for the real socket regression suite. Standalone core
unit/native tests run from `io-core/` with `zig build test -Doptimize=ReleaseSafe`.
The normal GitHub CI runs these checks on Linux, Windows and macOS. A separate
[FreeBSD workflow](../.github/workflows/freebsd.yml) runs them in an amd64 FreeBSD VM.
The parser has fuzz entry points; a normal unit-test run is not evidence of a sustained fuzz
campaign or prolonged load stability.

Performance comparisons run **only in GitHub Actions**, via the separate manual
[HTTP performance workflow](../.github/workflows/performance.yml). See the
[benchmark protocol](../bench/http/README.md). Reports must identify the source SHA,
versions, CPU affinity, samples, errors and acceptance result. The goal of outperforming
axum and fasthttp is accepted only when the measured CI gate passes; feature presence,
unit tests, compilation and a single favorable sample do not establish that result.
