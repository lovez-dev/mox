# Mox benchmarks

This directory defines reproducible measurements of Mox and an equivalent Tokio server.
Performance results apply only to the recorded workload, platform, and configuration.
No acceptance-grade comparative performance result has been established by this document.

## Scope and prerequisites

The reference baseline is **Tokio 1.43.0**, selected as a fixed comparison point rather
than a claim about the latest release. The reference build must use an exact
`tokio = "=1.43.0"` dependency and retain `Cargo.lock`, including transitive dependencies.
Use Rust 1.84.1 for this baseline and Zig 0.17.1 for Mox. A different baseline requires
a separate result series with its own metadata; never silently replace it.

Mox measurements must not download dependencies or contact external services. The Tokio reference
source and automated comparison runner are supplied under `bench/tokio/` and `bench/compare.py`.
The dependency graph is committed in `bench/tokio/Cargo.lock`. Before measurements, fetch the
pinned dependencies with `cargo fetch --locked`, then build with
`cargo build --release --locked --offline` from `bench/tokio/`. Performance measurements
for this project run only in GitHub Actions. The active axum/fasthttp comparison is
[`HTTP performance`](../../.github/workflows/performance.yml), documented in
[`bench/http`](../../bench/http/README.md); the historical Tokio tools here are not
part of that acceptance gate.


### Local echo smoke

From `io-core/`, build and verify the native echo server on Linux or Windows:

```sh
mkdir -p out
zig build-exe -O ReleaseSafe --dep mox -Mroot=bench/echo.zig -Mmox=src/root.zig -femit-bin=out/mox-echo
python bench/echo_smoke.py out/mox-echo
```

On Windows, use `out/mox-echo.exe` in both commands. On macOS/FreeBSD, add `-lc` to the
compiler command. The smoke test checks concurrent clients, fragmented writes, half-close,
exact echoed payloads and EOF. It measures correctness only.

`bench/compare.py` runs optional paired Mox/Tokio workloads using the same validating client;
run `python bench/compare.py --help` for arguments. A short run with one paired repetition is
inconclusive under the performance acceptance criteria below.

Use loopback (`127.0.0.1`) by default. External hosts are an optional, separately reported
experiment on a controlled private network. Never mix loopback and physical-network results.

## Core microbenchmark smoke

In a GitHub Actions job, the in-process, bounded-resource microbenchmark command is:

```sh
zig build bench -Doptimize=ReleaseFast
```

This runner reports ten timed repetitions each for buffer-pool acquire/release and deadline-queue
schedule/cancel pairs, after a short warm-up. It records the OS, architecture, optimization mode,
iteration count, throughput, and checksum. The measurements exclude initialization and output, use
a monotonic clock, and do not contact external services. They are core smoke measurements, not
the network workload matrix or independent process repetitions required for performance acceptance.
Output is written to stderr; redirect stderr to capture results.
They do not compare against Tokio and establish no performance-parity claim. Each timed pair passes
through a noinline helper and an optimizer barrier; reported rates include the helper-call overhead.

## Equivalent server behavior


Both servers must implement a raw TCP byte echo with the same connection and resource limits.
No HTTP, TLS, compression, application logging, or payload allocation belongs in the timed
server hot path. Both must handle short reads and writes, echo every received byte in order,
recognize EOF, and close connections consistently. Verify the echoed payload rather than
counting successful write submissions as completed work.

Match worker counts, server read-buffer sizes, socket buffer settings, `TCP_NODELAY`, backlog,
and admission limits. Set these explicitly where possible and record the effective values.
A peer write-half-close must allow all accepted bytes to be echoed before the server closes.
If a server cannot provide a required behavior, record that workload as unsupported.

Test one worker and a fixed multiworker configuration separately. Pin server and client to
separate physical cores where available; document SMT siblings and NUMA placement. CPU
resources include all I/O workers, blocking workers, and helper threads. Never compare a
one-worker Mox process against a Tokio process using all host cores, or hide extra threads.
Compare native backends separately, reporting the backend actually selected. Unsupported
backends and workload sizes are missing coverage, not passing results.

## Workload matrix

The matrix below is an acceptance plan. A workload is implemented only when its runner and
raw output are available; the table alone does not claim executable coverage.

| Workload | Parameters | Primary observations |
| --- | --- | --- |
| Persistent ping-pong | Payload 64 B, 1 KiB, 16 KiB; 1, 64, 1,024 connections | Completed round trips/s; p50, p95, p99, p99.9 RTT |
| Sustained transfer | Payload blocks 64 KiB and 1 MiB; 1, 16, 128 connections | Verified payload bytes/s; CPU time; memory |
| Connection churn | Connect, echo 64 B, close; 1, 64, 256 concurrent clients | Completed connections/s; end-to-end latency; errors |
| Idle connections | 1,000, 10,000, 100,000 connections where supported | Idle CPU; incremental memory/connection; wake latency |
| Slow receiver | Fixed client read rate; 64 and 1,024 connections | Memory plateau; write stalls; service to other clients |
| Mixed load | One bulk-transfer group and one 64 B ping-pong group | Small-message tail latency under bulk traffic |
| Timer load | 1,000, 100,000, 1,000,000 scheduled deadlines | Deadline lateness; CPU; bytes/timer; cancellation cost |
| Cross-worker handoff | 1, 2, 4, 8 producers; fixed bounded queue capacity | Completed commands/s; enqueue-to-execution latency |
| Shutdown | Idle, active, and slow peers at the configured connection limit | Drain time; completed/cancelled work; leaked resources |

Run TCP workloads over IPv4 first; report IPv6 as a separate series. Client concurrency means
simultaneously active connections, not a promise that a runner provides that many OS threads.
For transfer throughput, count echoed application bytes in one direction; show any combined
bidirectional byte rate separately and label it. For connection churn, include connect and
close costs and record ephemeral port range, reuse policy, and `TIME_WAIT` pressure.

Use deterministic payload bytes and a recorded seed when varying contents or arrival times.
Persistent ping-pong permits one outstanding message per connection: this is a closed-loop
latency measurement. Add a separately labelled open-loop experiment at fixed offered rates
below and near saturation to expose queueing. Measure open-loop latency from scheduled send
time, preserve missed sends and timeouts, and report offered and completed rates. Never
present closed-loop results as overload latency or discard stalled requests from percentiles.

## Build and machine record

For every result series retain the following metadata alongside raw samples:

- Source revision or source archive hash for Mox, reference server, and client; executable hashes.
- CPU model, physical/logical core count, RAM, NUMA topology, and server/client CPU affinities.
- OS edition/version, kernel/build number, architecture, virtualization or container limits.
- Selected I/O backend and capabilities, worker/helper counts, allocator, buffer sizes, limits.
- Exact `zig version`, `rustc -Vv`, `cargo --version`, dependency lockfile, and compiler commands.
- Optimization, CPU target/features, LTO, panic/unwind strategy, and linked library versions.
- CPU governor or power plan, turbo policy, SMT policy, background load, and thermal conditions.
- Socket settings, descriptor/handle limits, timer resolution, and any modified kernel settings.
- Client binary version, connection count, payload size, pacing/window, duration, and random seed.

Use Mox `ReleaseFast` and Rust `--release` as the optimized series; report Mox `ReleaseSafe`
separately when studying safety overhead. Match architecture and CPU feature targets. Use
portable targets for both or explicitly enable the same host features for both. Compiler
flags are not assumed equivalent merely because they are both called release. Record the
full build commands and retain default LTO settings unless a separately named tuned series
applies an explicit policy to both. Build time is excluded from network timing.

## Measurement procedure

1. Predeclare workloads, limits, worker counts, comparison thresholds, and abort conditions.
   Run a correctness check, including fragmented writes, payload verification, EOF, and
   half-close. A corruption or resource leak invalidates performance acceptance for that run.
2. Start a fresh server process for each repetition. Wait for an explicit listening/readiness
   signal and establish persistent connections before timing. Keep connection establishment
   inside the measured interval only for churn or separately named startup workloads.
3. Warm up for at least 10 seconds, then measure for at least 30 seconds. Record actual
   intervals using a monotonic clock. These are minimums; lengthen the windows until steady
   state and tail-latency sample counts are adequate. Keep the durations identical for a pair.
4. Collect at least 10 independent repetitions per matrix cell. Alternate Mox/Tokio order,
   randomizing the first member with a recorded seed. Avoid running competing servers at
   the same time. Re-establish comparable thermal and background-load conditions between runs.
5. Save raw per-run counts and latency distributions, errors, timeouts, CPU time, peak resident
   memory, thread counts, and resource counts after shutdown. Record rejected submissions and
   admission failures separately from successfully completed requests.
6. Confirm the client has spare CPU and does not cap throughput. Repeat selected cells with
   more client capacity or a second client process. Report client CPU and topology. Label a
   client-limited result inconclusive for server capacity rather than a performance tie.

Use a monotonic high-resolution clock and report its resolution. Document timestamp and
histogram overhead. Retain histogram resolution and range; report overflow. For p99.9, target
at least one million successful measured samples per run and give sample counts. If this is
not feasible, mark that percentile insufficiently sampled. Do not average run percentiles and
call the result the pooled percentile; preserve each run's distribution and summary.

For idle memory, measure an otherwise identical zero-connection process, then report the RSS
or platform-equivalent delta and exact metric. Include kernel socket memory separately when
available; process RSS alone is not total connection cost. Measure allocation counts with
instrumented builds as a separate series so instrumentation does not silently alter timing.
Windows working set, macOS resident memory, and Linux RSS must retain their original labels.

## Results and acceptance

Store optional artifacts under `out/bench/<series>/<run>/` outside tracked source. Keep a
metadata file, raw samples or histograms, stdout/stderr, and one summary per series. Archive
all repetitions, including failures. Do not overwrite a previous series or publish only the
best repetition. A summary should contain one row per workload/configuration, with:

```text
platform, backend, workers, connections, payload_bytes, workload, repetitions,
completed_per_second, payload_bytes_per_second, p50_ns, p95_ns, p99_ns, p999_ns,
cpu_seconds, peak_memory_bytes, errors, timeouts, mox_to_tokio_throughput_ratio,
mox_to_tokio_p99_ratio, uncertainty, status
```

Keep each implementation's values as well as ratios. Summarize throughput with the median
across repetitions and its spread; retain per-run latency percentiles. Use paired comparisons
and a documented confidence-interval method, such as bootstrap resampling of run pairs with
a fixed seed. Samples within one run are correlated; millions of messages are not millions
of independent benchmark repetitions. Mark missing fields unavailable rather than zero.

For the strict parity target, the lower confidence bound of the throughput ratio must be at
least 1.0 and the upper confidence bound of the p99 ratio must be at most 1.0 for each required
cell, with no correctness failures. Otherwise mark the cell failed or inconclusive according
to the predeclared decision rule. Record CPU and memory tradeoffs even when throughput passes.
Do not average regressions away across platforms, payloads, or worker counts. Saturation,
resource exhaustion, and unsupported cells require explicit outcomes.

A short loopback echo measurement is a smoke benchmark. Production performance acceptance
requires the complete declared matrix, equivalent behavior, resource measurements, and raw
reproducible evidence. Neither a cross-compilation success nor this methodology establishes
Tokio parity.
