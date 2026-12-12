# Full-framework HTTP performance

Run the manual **HTTP performance** GitHub Actions workflow. Timed execution is restricted
by both the orchestrator and load generator to GitHub Actions; local commands are limited to
compilation and deterministic harness tests. The workflow takes about 40 minutes plus builds.
No performance result is claimed until its complete CI gate passes.

The optional `diagnostic` workflow input executes one short round to diagnose setup and protocol
correctness. It always writes `passed: false` and **DIAGNOSTIC ONLY — NOT ACCEPTANCE**; a successful
diagnostic job means only that setup and response checks worked. Leave it disabled for acceptance.

Enable the optional `profile` input to collect a separate MOX-only CPU profile after all
comparative samples finish. It uses the unchanged benchmark executable with verified traffic,
199 Hz `cpu-clock` sampling and DWARF call stacks. The `profile/` artifact includes `perf.data`,
a symbolized report, executable, traffic checks and setup/recorder logs. These instrumented
samples are excluded from throughput comparisons and the acceptance gate. Profiling failures
remain visible even when the comparison gate has already failed.
The workflow profiles plain HTTP with one persistent connection, matching the latency-sensitive
comparison scenario. The profiling script also accepts `--connections 64` for concurrency analysis;
the selected configuration is recorded in its JSON and summary.

## Workloads and fairness

All servers use their complete public framework server, router, parameter extraction and body
handling. MOX uses `mox.server.serve` with forced `.uring`, axum uses `axum::serve`, and fasthttp
uses `fasthttp.Server` with the published fasthttp router. The workflow verifies MOX's backend
message and a live `anon_inode:[io_uring]` descriptor before any timed traffic. There is no
fallback to epoll and no raw-socket responder replacing the MOX framework.

The steady-state workloads do not exercise deadlines. To avoid charging only MOX for protections that
Axum's configured server does not provide, this benchmark disables MOX request/idle deadlines and
fasthttp read/write/idle timeouts. MOX production defaults remain unchanged.

The echo route body cap is aligned at 2 MiB: Axum's `Bytes` extractor uses its 2 MiB default, and
MOX/fasthttp are configured to match it.

| Workload | Request | Required response |
| --- | --- | --- |
| plain | `GET /plain` | 200, `text/plain`, `Hello, World!` |
| json | `GET /json` | 200, `application/json`, `{"message":"Hello, World!"}` |
| parameter | `GET /users/100000` through `/users/100255` | 200, `text/plain`, captured ID |
| echo | `POST /echo`, changing 1024-byte binary body | 200, `application/octet-stream`, exact request body |

JSON means delivery of the same pre-serialized JSON response in every framework; this suite
does not claim to benchmark serializer implementations. Parameter IDs and echo bodies change
within each connection. Every response is checked for status, content type, exact body,
Content-Length framing and persistent connection behavior, including binary and pipelined bodies.
Framework-added headers can differ and are retained in the normal server path.
Accepted TCP streams use TCP_NODELAY in all three servers: MOX explicitly enables it, axum
sets it through the public `ListenerExt::tap_io` hook, and fasthttp retains Go's default.

Each workload runs with 1 connection / pipeline 1, 64 connections / pipeline 1, and 64 connections /
pipeline 16. All connections are persistent HTTP/1.1 over loopback. The Go load generator uses raw
TCP, a bounded response parser, independent goroutines, per-request latency histograms and
no Python in the traffic path. Every server gets the same logical CPU; client CPUs exclude all
SMT siblings of the server's physical core. The run fails if the runner lacks two physical cores.
Tokio uses a current-thread runtime, fasthttp uses `GOMAXPROCS=1`, and MOX has one I/O loop with
blocking workers disabled. No application handler uses a blocking operation.

Zig uses ReleaseFast/baseline x86-64, Rust uses release/x86-64 with fat LTO and one codegen unit,
and Go uses its normal optimizing compiler with GOAMD64=v1 and CGO disabled. Both competitors
use optimized builds without extra middleware. Dependencies and transitive versions are
committed in Cargo.lock and go.sum. The pinned stable versions, checked against official
registries, are axum 0.8.9, Tokio 1.54.1, fasthttp 1.82.0 and fasthttp/router 1.5.4;
toolchains are Zig 0.17.1, Rust 1.100.1 and Go 1.27.5.

## Measurement and gate

The runner executes 5 complete rounds, shuffling scenarios and interleaving the three frameworks
with a recorded seed. Each sample starts a new server, warms it for 2 seconds, then measures for
at least 10 seconds. It retains every sample, including correctness errors, startup failures,
missing data and slower results. No outlier trimming or automatic retry is used.
Before warmup, the runner requires the new PID's executable and CPU affinity to match the
requested server and checks that PID's socket descriptors against the benchmark listener inodes.
MOX and axum must also emit their own READY marker. Existing or foreign listeners fail the sample;
shutdown reaps the process and verifies that the port has no listener before another sample starts.

All **12 workload/scenario pairs** must have five valid, error-free samples for all frameworks.
For each pair MOX must exceed **both** competitors by more than 1% in median throughput, and the
lower endpoint of a deterministic paired-bootstrap 95% interval for the per-round throughput ratio
must exceed 1.00. A tie, loss, uncertain lead, short sample or response error fails the workflow.
The report lists the median, full min–max spread, p50/p95/p99, errors and every individual gate.
Bootstrap intervals from five rounds are approximate and do not remove hosted-runner variability.

Latency is closed-loop; pipelined latency includes waiting behind earlier requests and is measured
from batch submission until each complete verified response. This is not an open-loop service
latency guarantee and does not apply coordinated-omission correction. Histograms use 32 buckets
per power of two, with upper-bound percentile error of at most 3.125% (plus integer rounding).

The artifact contains all warmups, measurement JSON and histograms, commands, server stdout,
process affinity and descriptors, randomized schedule, kernel/CPU/OS metadata, dependency trees,
build logs, binary hashes, raw samples, machine-readable gates and the Markdown step summary.
Results apply to the exact runner and workload; they are not a claim that every MOX application
outperforms every axum or fasthttp application.

## Build and deterministic checks

From the repository root, build the MOX server without running traffic:

```sh
zig build http-bench-server -Doptimize=ReleaseFast
```

From this directory:

```sh
go test ./loadgen
go vet ./...
go build -mod=readonly -o ../../zig-out/bin/http-loadgen ./loadgen
go build -mod=readonly -o ../../zig-out/bin/mox-bench-fasthttp ./fasthttp
cargo build --manifest-path axum/Cargo.toml --release --locked
python -m unittest discover -s . -p '*_test.py'
```

The deterministic tests cover response framing and pipeline boundaries, corrupted/truncated
responses, changing binary/parameter fixtures, histogram bounds, complete scenario coverage,
and refusal to pass losing, noisy, failed, short or missing samples. They use no timed load.
