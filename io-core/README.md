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

`mox.native.Loop` provides experimental, bounded native TCP completion loops on Linux and
Windows. Linux uses nonblocking sockets and epoll; Windows uses overlapped Winsock and IOCP.
Both support numeric IPv4/IPv6 listeners, one pending accept per listener, and one outstanding
read and write per stream. Submission attempts the operation immediately before waiting for
readiness or a completion packet. The macOS/FreeBSD socket and kqueue primitives compile as
separate backends, but the public native loop is not yet integrated there and reports
`Unsupported`. `Runtime` remains a separate control-plane component.

The loop does not implement active connect, UDP integration, per-operation
deadlines, worker threads, or a cross-platform async runtime. Calls on an
initialized loop must be serialized by its owner, and the loop must not be
copied. `runOnce`'s timeout is a poll wait duration, not an operation deadline.

Read/write slices remain borrowed until the corresponding completion has been
consumed and its ID released. Linux cancellation applies to an operation waiting
for readiness; Windows cancellation requests OS cancellation but retains the
operation storage and borrowed buffers until its IOCP completion is dequeued and
released. `close` cancels pending work and produces terminal completions. Before
`deinit`, close every listener/stream and release every completion. CI runs actual
Windows IOCP loopback tests and Windows echo protocol smoke. Linux kernel I/O tests
execute on Linux CI. macOS/FreeBSD ABI and socket targets are compile-checked, but
the BSD native event loop and its runtime behavior remain unimplemented.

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

CI runs build and test modes on Linux, macOS, and Windows. Linux kernel and Windows IOCP
integration tests execute on their respective hosted runners. macOS/FreeBSD native-loop runtime
tests cannot pass yet because that loop is not implemented. Cross-compilation is not runtime
validation, and CI target coverage alone does not establish production support. A general
application quick start remains withheld until every advertised backend is integrated and
validated.

## API and configuration

Operation state and borrowed buffers must remain valid until terminal completion. A cancellation
request alone must not release memory still owned by an operating-system operation. Public API
documentation must state ownership, thread affinity, completion, cancellation, and shutdown rules.

Configuration belongs in explicit runtime options. The library must not read application environment
variables implicitly. Queue capacities, buffer limits, worker counts, and timeout units must be
documented alongside their implemented options.

Performance comparisons require matching workloads, compiler settings, hardware, and observable
semantics. Throughput alone cannot establish parity: tail latency, CPU use, memory, and overload
behavior also matter. The paired network smoke and acceptance methodology is documented in
[bench/README.md](bench/README.md); CI runs short correctness/performance smoke trials but makes no
performance superiority claim. This README makes no performance-parity claim.

## License

MIT. See [LICENSE](LICENSE).
