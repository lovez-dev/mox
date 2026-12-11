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

`mox.native.Loop` provides bounded TCP completion loops using Linux epoll, Windows IOCP,
and macOS/FreeBSD kqueue. Numeric IPv4/IPv6 listeners and active connections are supported,
with one pending accept per listener and one pending read and write per stream.
`submitConnect(address, user_data)` delivers `.connected: Stream` on success; failed or cancelled
connections retain no caller-owned socket. Successful accept/connect completions transfer a stream
that must be closed independently of releasing the completion.

Calls must be serialized by one owner, and initialized loops must not be copied. Read/write slices
remain borrowed through completion release. Linux/BSD cancellation removes readiness interests;
Windows cancellation retains native storage and buffers until IOCP dequeue. A cancellation request
may race with success. Drain `takeCompleted()` and call `release(id)` for every result, including
cancellation and failure. Close every listener/stream and cancel private pending connects before
`deinit`. Raw `runOnce(timeout_ns)` limits the poll wait; it does not set an operation deadline.

## Native runtime and deadlines

`mox.IoRuntime` owns a native TCP loop, a deadline heap and a bounded FIFO task scheduler.
Its `Options.io` sets socket, operation and event-batch bounds; `ready_capacity` limits queued
callbacks, and `task_budget` bounds callbacks per drive. All storage is allocated during init.
Every call is serialized by the owner; callbacks execute inline and must return without blocking
the event loop. No worker threads are started. The existing `mox.Runtime` remains the separate
capacity-accounting control plane.

Use `submitAccept`, `submitConnect`, `submitRead` and `submitWrite` with `OperationOptions`:
`user_data` is returned unchanged and optional `deadline_ns` is an absolute monotonic timestamp.
`deadlineAfter(duration_ns)` performs checked relative-time conversion. The default clock uses
the native monotonic clock; `Options.clock` permits explicit clock injection.

`runOnce(timeout_ns)` executes at most `task_budget` callbacks, caps its native wait by the nearest
deadline, and requests cancellation of expired operations. Only a native cancelled completion is
converted to `.failure = error.TimedOut`; racing success or another terminal failure is preserved.
Expiry never releases borrowed buffers early. Deadlines are observed while driving the owner;
callback execution and OS cancellation may delay delivery.

`beginShutdown()` freezes new I/O and tasks, requests cancellation, and retains queued callbacks
for draining. Continue driving and consuming/releasing completions, close every owned socket,
then call `deinit()`. Destruction refuses outstanding operations, sockets, or tasks. Tasks can
enqueue more tasks while running, subject to capacity and the per-drive budget; recursive driving
or destruction inside a callback returns `Reentrant`.

Native UDP integration, DNS, TLS and a worker-thread executor remain outside this implementation.
`UdpSocket` and the portable TCP wrappers continue to use a caller-supplied `std.Io` provider.

A minimal owner-driven task cycle (run from this source tree):

```zig
const std = @import("std");
const mox = @import("mox");

fn increment(context: ?*anyopaque) void {
    const count: *usize = @ptrCast(@alignCast(context.?));
    count.* += 1;
}

pub fn main() !void {
    var runtime = try mox.IoRuntime.init(std.heap.page_allocator, .{});
    defer runtime.deinit() catch unreachable;

    var count: usize = 0;
    try runtime.enqueue(.{ .callback = increment, .context = &count });
    try runtime.runOnce(0);
    try runtime.beginShutdown();
    std.debug.print("completed tasks: {d}\n", .{count});
}
```

Save as `example.zig` and run
`zig run --dep mox -Mroot=example.zig -Mmox=src/root.zig` (add `-lc` on macOS/FreeBSD).

## Installation and development

Install exactly Zig **0.17.1** and work from the source tree. Other compiler versions are unsupported.
There is no stable release or compatibility guarantee yet.

From `io-core/`, use these development entry points:

```sh
zig version
zig fmt --check .
zig build
zig build test
zig build -Doptimize=ReleaseSafe
zig build test -Doptimize=ReleaseSafe
```

The CI workflow builds and tests on Linux, macOS and Windows, with native loopback tests on
each runner. Windows and macOS jobs include fragmented echo/half-close protocol smoke tests.
FreeBSD and additional architectures are cross-compiled; FreeBSD runtime validation still
requires a FreeBSD runner. Cross-compilation alone does not establish runtime support, and
CI correctness smoke does not establish production readiness or performance parity.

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
