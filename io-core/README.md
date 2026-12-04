# mox

mox is an experimental I/O library for applications that need explicit resource ownership and bounded
concurrency. Its design targets Linux, macOS, and Windows.

The public API is unstable. Platform support and performance remain subject to implementation and
validation; the project does not claim production readiness or parity with Tokio.

## Design scope

- Native platform backends behind a consistent operation lifecycle.
- Worker-owned connections, bounded queues, and explicit backpressure.
- Caller-controlled allocation, buffer lifetimes, deadlines, and cancellation.
- TCP, UDP, timers, and separate adapters for blocking work.

These are design goals, not a declaration that every capability is available. HTTP, routing, and
build-time resource embedding belong in separate libraries. An embedded read-only filesystem can
later implement an appropriate file interface without becoming a dependency of the I/O runtime.

## Current native loop

`mox.native.Loop` is an experimental, bounded, caller-thread Linux TCP readiness
loop built on nonblocking sockets and epoll. It supports numeric IPv4/IPv6
listeners, one pending accept operation per listener, and one outstanding read
and write per stream. It attempts each operation immediately before waiting for
readiness. Windows and macOS expose the same type surface but return
`Unsupported`; `Runtime` remains a separate control-plane component.

The loop does not implement active connect, UDP integration, per-operation
deadlines, worker threads, or a cross-platform async runtime. Calls on an
initialized loop must be serialized by its owner, and the loop must not be
copied. `runOnce`'s timeout is a poll wait duration, not an operation deadline.

Read/write slices remain borrowed until the corresponding completion has been
consumed and its ID released. `cancel` applies only while an operation is waiting
for readiness; `close` cancels waiting operations and produces terminal
completions. Before `deinit`, close every listener/stream and release every
completion. Linux kernel interaction tests are present, but have not been
executed on this Windows host. These limits are not a production-readiness or
performance claim.

## Installation and development

Install exactly Zig **0.17.1** and work from the source tree. Other compiler versions are unsupported.
There is no stable release or compatibility guarantee yet.

The integration build must expose these development entry points:

```sh
zig version
zig fmt --check .
zig build
zig build test
zig build -Doptimize=ReleaseSafe
zig build test -Doptimize=ReleaseSafe
```

CI runs those build and test modes on Linux, macOS, and Windows. Linux kernel
interaction tests execute only on Linux; their compile-time skips on other hosts
are not runtime validation. CI target coverage is not a platform support
guarantee. A general application quick start remains withheld until native
execution and lifecycle validation are complete.

## API and configuration

Operation state and borrowed buffers must remain valid until terminal completion. A cancellation
request alone must not release memory still owned by an operating-system operation. Public API
documentation must state ownership, thread affinity, completion, cancellation, and shutdown rules.

Configuration belongs in explicit runtime options. The library must not read application environment
variables implicitly. Queue capacities, buffer limits, worker counts, and timeout units must be
documented alongside their implemented options.

Performance comparisons require matching workloads, compiler settings, hardware, and observable
semantics. Throughput alone cannot establish parity: tail latency, CPU use, memory, and overload
behavior also matter. The bounded-core runner is described in
[bench/README.md](bench/README.md); it is a local smoke benchmark, not network I/O or a Tokio
comparison. This README makes no performance-parity claim.

## License

MIT. See [LICENSE](LICENSE).
