# mox I/O core

This package provides the native I/O runtime used by the [mox HTTP framework](../README.md).
It also builds independently with Zig **0.17.1** for applications that need explicit resource
ownership and bounded concurrency. Its design targets Linux, macOS, FreeBSD and Windows.

The public API is unstable. Platform support and performance remain subject to implementation and
validation; the project does not claim production readiness or parity with Tokio.

## Design scope

- Native platform backends behind a consistent operation lifecycle.
- Worker-owned connections, bounded queues, and explicit backpressure.
- Caller-controlled allocation, buffer lifetimes, deadlines, and cancellation.
- TCP, UDP, timers, and separate adapters for blocking work.

These are design goals, not a declaration that every capability is available. HTTP, routing and
build-time resource embedding are implemented in the framework above this package. An embedded
read-only filesystem can implement a file interface without becoming a dependency of this runtime.

## Current native loop

`mox.native.Loop` provides bounded TCP completion loops using Linux io_uring, Windows IOCP,
and macOS/FreeBSD kqueue. Numeric IPv4/IPv6 listeners and active connections are supported,
with one pending accept per listener and one pending read and write per stream.
Linux requires kernel 5.19 or newer with io_uring enabled and permission to create rings.
RECV uses `IORING_RECVSEND_POLL_FIRST`. Initialization errors are surfaced when rings
are unavailable; the loop never silently falls back to epoll.
The separate epoll implementation remains available as a low-level module.

`native.Options.event_batch` (`IoRuntime.Options.io.event_batch`) limits native events per
`runOnce`, not outstanding operations. All supported platforms default to 128 and accept
1 through 2,147,483,647. A drive can process fewer events. Windows reuses a buffer of at most
64 packets for successive IOCP dequeues; only the first may wait. Set 64 to retain the previous
Windows limit. On kqueue, the poller's registration capacity also bounds the batch.

`submitConnect(address, user_data)` delivers `.connected: Stream` on success; failed or cancelled
connections retain no caller-owned socket. Successful accept/connect completions transfer a stream
that must be closed independently of releasing the completion.

Calls must be serialized by one owner, and initialized loops must not be copied. Read/write slices
remain borrowed through completion release. Linux uses native ACCEPT/CONNECT/RECV/SEND
submissions and ASYNC_CANCEL; buffers and operation storage remain pinned until the target CQE
retires, even if a cancellation CQE arrives first. Windows similarly waits for IOCP dequeue.
BSD cancellation removes readiness interests. A cancellation request
may race with success. Drain `takeCompleted()` and call `release(id)` for every result, including
cancellation and failure. Close every listener/stream and cancel private pending connects before
`deinit`. Raw `runOnce(timeout_ns)` limits the poll wait; it does not set an operation deadline.

Linux callers can opt into `Options.same_thread` (`IoRuntime.Options.io.same_thread`) when
initialization, submission, driving and destruction stay on one OS thread; only `wake()` may
run elsewhere. This prefers `SINGLE_ISSUER | DEFER_TASKRUN` (Linux 6.1+) together with
`COOP_TASKRUN | TASKRUN_FLAG`. Explicit `GETEVENTS` calls progress deferred work during
nonblocking polling as well as blocking waits. On `EINVAL`, initialization retries cooperative
task work, then conservative io_uring; other errors propagate without retry. This preserves
the Linux 5.19 minimum and never falls back to epoll or rebuilds a live ring.
The default remains portable between serialized owner threads. The HTTP server's private loop
uses the same-thread contract.

Linux native TCP also defaults `Options.avoid_iowait` (`IoRuntime.Options.io.avoid_iowait`) to
`true`, independently of `same_thread`. On Linux 6.15+ kernels advertising
`IORING_FEAT_NO_IOWAIT`, potentially blocking `GETEVENTS` waits with `min_complete > 0` use
`IORING_ENTER_NO_IOWAIT`. This suppresses storage I/O-wait accounting for network waits;
it does not remove scheduling, spin, or change timeout/cancellation semantics. Zero polls,
submission-only calls and nonblocking task-work progression never add the flag. The low-level
ring's `Options.avoid_iowait` defaults to `false`, so mixed/storage callers opt in explicitly.
A missing feature retains the previous wait flags and Linux 5.19 support, without retrying
`EINVAL` or replaying submissions. No throughput or latency improvement is implied.

## Low-level pollers

The root poller aliases remain available. Import companion types from the same package:

| Poller | Caller-owned output | Configuration | Result of `poll` |
| --- | --- | --- | --- |
| `mox.EpollPoller` | `[]mox.epoll.Event` | `mox.epoll.Interest` | Ready slice |
| `mox.KqueuePoller` | `[]mox.kqueue.Event` | `mox.kqueue.Interest` | Ready count |
| `mox.IocpPoller` | `[]mox.iocp.Completion` | `mox.iocp.Options` | Packet count |

These are OS primitives, not interchangeable runtime backends. Registered handles remain
caller-owned. On Windows, keep each `mox.iocp.Overlapped` and its buffers alive until dequeue,
even after cancellation. The low-level IOCP poller still removes at most `mox.iocp.max_batch`
packets per call.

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
for draining. Keep driving and releasing completions until `.stopped`. This means operations
and tasks are drained, **not** that sockets are closed. Call `close` on every owned listener
and stream, including those delivered during shutdown. If `deinit()` returns `OpenSockets`,
close the remaining sockets and retry. Only successful destruction sets `.deinitialized`.
While running, tasks can enqueue more tasks within the queue capacity and per-drive budget.
Recursive driving or destruction inside a callback returns `Reentrant`.

Native UDP integration, DNS, TLS and a worker-thread executor remain outside this implementation.
`UdpSocket` and the portable TCP wrappers continue to use a caller-supplied `std.Io` provider.

A standalone task and listener (run from this source tree):

```zig
const std = @import("std");
const mox = @import("mox");

fn increment(context: ?*anyopaque) void {
    const count: *usize = @ptrCast(@alignCast(context.?));
    count.* += 1;
}

pub fn main() !void {
    var runtime = try mox.IoRuntime.init(std.heap.page_allocator, .{
        .io = .{ .max_sockets = 2, .max_operations = 2, .event_batch = 128 },
    });
    defer runtime.deinit() catch unreachable;

    const address = try mox.native.Address.parse("127.0.0.1", 0);
    const listener = try runtime.listen(address, .{});
    defer runtime.close(listener) catch unreachable;

    var count: usize = 0;
    try runtime.enqueue(.{ .callback = increment, .context = &count });
    try runtime.runOnce(0);
    try runtime.beginShutdown();
    // No I/O was submitted. The listener remains ours even after the task drains.
    std.debug.assert(runtime.state() == .stopped);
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

CI runs formatting once on Linux and ReleaseSafe unit/native-loop tests on Linux, Windows and
macOS, including the real HTTP protocol regression client. Sanitizers and cross-compilation
are separate checks. Performance runs are restricted to GitHub Actions.
The [FreeBSD native tests](../.github/workflows/freebsd.yml) workflow runs this package's
ReleaseSafe tests and the framework's TCP regression suite inside a FreeBSD 15.2 amd64 VM.

The [HTTP comparison workflow](../bench/http/README.md) measures the complete framework
against pinned axum and fasthttp versions on the same CI runner. The older
[core benchmark guide](bench/README.md) describes the core/Tokio harness. Measurements must
record matching workloads, compiler settings and hardware; no performance claim is implied
by compilation, protocol smoke, or a single short run.

## License

MIT. See [LICENSE](LICENSE).
