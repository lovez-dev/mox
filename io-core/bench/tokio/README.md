# Echo load client

`echo-load` applies the same bounded TCP echo workload to the mox and Tokio servers.
Build it once and use that exact executable for both servers, changing only the port.

## Build and CLI

The package pins Rust 1.84.1 (edition 2021) and Tokio 1.43.0. From this directory:

```sh
cargo build --release --bin echo-load
./target/release/echo-load --check 9001
./target/release/echo-load 9001 64 1024 2 10
```

Run the server separately. For a second server listening on port 9002, reuse
`./target/release/echo-load 9002 64 1024 2 10`. Windows executables have the `.exe` suffix.
Use the same build profile, executable, arguments, machine and measurement procedure for
both runs; do not compare a debug client with a release client.

The CLI has exactly two forms; there are no host, runtime or socket tuning flags:

```text
echo-load --check <port>
echo-load <port> <connections> <payload_bytes> <warmup_seconds> <duration_seconds>
```

All arguments are decimal integers. The port is 1..=65535; connections are 1..=65536;
payload size is 1..=16777216 bytes. Warmup can be zero; measurement duration must be
positive. Durations use whole seconds and must fit the platform's monotonic clock range.
The allocation budget below can reject otherwise valid connection/payload combinations.
Missing, extra, malformed or out-of-range arguments cause a nonzero exit.

## Runtime and workload

- Every connection targets IPv4 `127.0.0.1`. `TCP_NODELAY` is explicitly **false**, so
  Nagle's algorithm stays enabled. No other socket buffer or keepalive tuning is applied.
- The client uses a Tokio multithread runtime with exactly two worker threads and
  `.enable_all()`. No blocking jobs are submitted. OS scheduling, timer granularity and
  socket buffer defaults still affect results.
- There is one asynchronous task and one reusable reply buffer per connection, plus one
  shared deterministic payload. Each task allows one outstanding echo transaction at a
  time. Payload bytes follow `(index * 31 + 17) % 251` within the allowed size range.
- An exchange concurrently advances its write and read halves in the same task. This
  avoids send-buffer deadlock with large payloads. Borrowed socket halves, stack-pinned
  futures, retained byte offsets and a fixed histogram avoid allocation per successful
  transaction. Every reply is checked byte for byte; validation work is included in RTT.
- Before warmup, all requested connections must be established and each must echo one
  full payload. Connects and preflights are sequential and share one 30-second readiness
  deadline. A connection or preflight IO/mismatch failure drops the whole attempt. The
  requested retry sleep is capped at 50 ms; a stalled attempt consumes the remaining
  readiness budget.
  Preflight bytes and time do not enter the reported throughput or histogram.

After preflight and buffer/task creation, a watch broadcast starts the warmup interval.
Immediately before broadcasting the measurement phase, the coordinator writes and flushes
exactly `MEASURE\n` to stderr. `--check` and readiness failures emit no such marker.
Workers share absolute deadlines; scheduling delay can shorten an individual worker's
active window. There is no per-worker start barrier, reconnect during the workload,
request pacing, connection churn or pipelining of multiple transactions.

## Timeouts and phase cutoffs

Each warmup or measured transaction has a fixed **5-second operation deadline**, measured
from its start and covering both write and read. IO waits use the earlier of that deadline
and the current phase deadline. The phase deadline is a normal cutoff, not a connection
failure. If both deadlines coincide, the phase cutoff wins.

An operation timer expiring at a deadline strictly before the phase deadline counts as a
real timeout, including when scheduling delays delivery of that timer. IO failures and
invalid replies observed before the applicable operation/phase deadline count as errors.
Successful IO observed
at or after the phase cutoff is excluded from that phase's completed count and RTT samples;
it is not converted into a timeout merely because the measurement window ended.

At warmup cutoff, a partially written/read transaction retains its offsets. At measurement
start, that connection finishes the same transaction before sending a measured request,
using its **original** operation deadline and the measurement cutoff. This prevents a
cancelled partial frame from corrupting subsequent replies. Its latency and bytes never
enter measured samples/throughput. A real failure while finishing that transaction remains
a warmup error; its real operation timeout also increments `warmup_timeouts`. If the
measurement cutoff arrives first, the connection simply stops without an error. This
carryover can reduce available measurement time, especially with very short runs.

A failed connection stops producing traffic; other connections continue. At measurement
cutoff, outstanding work is cancelled and sockets are dropped. Incomplete requests and
replies contribute no measured samples or bytes. No unbounded post-measurement drain is
performed. These are cooperative asynchronous deadlines, not hard real-time guarantees;
finite payload validation, task scheduling and cleanup can finish after the target time.

## Output and latency bounds

A completed load run writes exactly one JSON line to stdout without a JSON dependency.
Counters are also reported when workload failures cause a nonzero exit. Argument,
readiness, runtime or output failures can exit before a complete result line is available.
Diagnostics go to stderr. The result includes:

| Field | Meaning |
| --- | --- |
| `completed`, `sample_count` | Completed measured transactions and measured RTT samples |
| `completed_per_second` | Completed transactions / requested measurement seconds |
| `bytes_per_second`, `payload_bytes_per_second` | Identical one-way payload rates: completed * payload size / requested seconds |
| `p50_ns`, `p95_ns`, `p99_ns` | Approximate nearest-rank RTT bucket upper bounds, or `null` with no samples |
| `errors`, `timeouts` | Measured IO/mismatch/task failures and separate measured operation timeouts |
| `warmup_completed` | Completed warmup transactions, including successful carryover |
| `warmup_errors`, `warmup_timeouts` | All warmup failures and the timeout subset |
| `warmup_cutoffs`, `measurement_cutoffs` | Transactions interrupted or excluded by a phase boundary; informational |
| `connections`, `payload_bytes`, `warmup_seconds`, `duration_seconds` | Requested workload settings |
| `elapsed_seconds` | Coordinator wall time from measurement start to its deadline wakeup, excluding task joins/output |
| `operation_timeout_seconds`, `allocation_budget_bytes` | Fixed operation timeout and checked allocation budget |
| `rtt_histogram` | Exactly 64 unsigned integer bucket counts in increasing latency order |

Rates use the exact scheduled measurement window, rather than delayed coordinator wakeup
or cleanup time. Byte rates count one payload per completed transaction, not both network
directions, TCP/IP headers, preflight, warmup or incomplete traffic. A round trip echoes
that payload back, so completed application traffic across both directions is twice the
reported payload byte rate. This closed-loop benchmark includes client, socket and server
costs; it does not isolate server execution time. Short tests can have no samples and still
exit successfully if no actual failures occurred.

The histogram uses nanoseconds, clamped to `u64::MAX` before bucketing:

- Bucket 0 contains 0..=1 ns.
- Bucket `i` for 1..=62 contains `2^i ..= 2^(i+1)-1` ns.
- Bucket 63 contains `2^63 ..= 18446744073709551615` ns.

For percentile `p`, the rank is `ceil(sample_count * p / 100)`. The reported value is the
inclusive upper bound of the first bucket reaching that rank. These are coarse upper-bound
estimates, not exact percentiles or retained per-request samples. All counters and merges
saturate at `u64::MAX`; the histogram stays fixed in size regardless of run length.

A nonzero `errors`, `timeouts` or `warmup_errors` causes a nonzero exit after the JSON line.
Phase cutoff counters alone never cause failure. `warmup_timeouts` is already included in
`warmup_errors`; measured `timeouts` is separate from measured `errors`.

## Allocation and platform limits

Before starting the runtime, checked arithmetic enforces a **256 MiB application allocation
budget**. For `C` connections and `P` payload bytes, the calculation is:

```text
C * (P + size_of(Connection) + size_of(Stats) + size_of(TcpStream)
       + size_of(JoinHandle<Stats>) + size_of(watch::Receiver<Phase>) + 4096)
+ 2 * P + size_of(Vec<u8>) + 2 * size_of(usize) + size_of(Stats) + 16384
```

`Connection` includes inline statistics/the 64-bucket histogram and buffer metadata. The
additional `Stats` per task budgets retained results. `2 * P` covers the one shared payload
and the reusable preflight reply; `C * P` covers every connection's reply. Stream and handle
vector storage, Arc metadata, a 4096-byte reserve per task and a 16 KiB reserve for fixed
channel/output bookkeeping are included conservatively, even where lifetimes do not overlap.
The shared `Arc<Vec<u8>>` reuses the original payload allocation without copying it.
Arithmetic overflow or a budget above the limit is rejected before payload allocation.
`--check` instead uses two fixed 65536-byte payload/reply buffers and one extra byte.

This budget is not an RSS cap: allocator overhead, runtime/IO-driver internals, thread
stacks, command-line storage and kernel socket memory are outside the accounting/reserves.
The nominal 65536-connection ceiling is further reduced by the budget, file descriptor
limits, loopback ephemeral ports and server capacity. All explicit payload/reply buffers,
statistics and task counts remain bounded; no unbounded sample or reply collection exists.

## Fragmented half-close check

`--check` connects once with a 10-second connect timeout. A separate 10-second deadline
covers sending 65536 deterministic bytes in five write fragments (ending at offsets 1, 3,
10, 41 and 65536), half-closing the write side, reading exactly 65536 expected bytes, checking
their content, and reading at most one additional byte to require EOF. Early EOF, extra
bytes, mismatches and missing EOF fail; an overlong response cannot grow a buffer. TCP may
coalesce fragments despite a yield between writes, so this checks stream semantics rather
than packet boundaries. Success writes one JSON line with `check: "ok"`, byte count,
fragment count, half-close and EOF fields.

When rustfmt is installed, check this source without formatting other targets:

```sh
rustfmt --check --edition 2021 src/client.rs
```
