#!/usr/bin/env python3
"""CI-only orchestration. Traffic generation and response validation live in Go."""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import os
import random
import signal
import socket
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FRAMEWORKS = ("mox", "axum", "fasthttp")
SCENARIOS = ((1, 1), (64, 1), (64, 16))
WORKLOADS = ("plain", "json", "parameter", "echo")


def command(args: list[str]) -> dict:
    completed = subprocess.run(args, text=True, capture_output=True, check=False)
    return {
        "command": args,
        "exit_code": completed.returncode,
        "stdout": completed.stdout,
        "stderr": completed.stderr,
    }


def cpu_layout() -> tuple[int, list[int], list[dict]]:
    records = []
    for cpu in sorted(os.sched_getaffinity(0)):
        topology = Path(f"/sys/devices/system/cpu/cpu{cpu}/topology")
        records.append(
            {
                "cpu": cpu,
                "core": (topology / "core_id").read_text().strip(),
                "package": (topology / "physical_package_id").read_text().strip(),
            }
        )
    server = records[0]
    clients = [
        record["cpu"]
        for record in records
        if (record["core"], record["package"]) != (server["core"], server["package"])
    ]
    if not clients:
        raise RuntimeError(
            "Need at least two physical cores to separate server and load generator"
        )
    return server["cpu"], clients, records


def bootstrap_lower(ratios: list[float]) -> float:
    """Deterministic paired bootstrap lower endpoint for the median speed ratio."""
    rng = random.Random(61423)
    estimates = sorted(
        statistics.median(rng.choices(ratios, k=len(ratios))) for _ in range(10000)
    )
    return estimates[249]


def report(
    samples: list[dict], destination: Path, repetitions: int, diagnostic: bool = False
) -> bool:
    lines = [
        "# HTTP framework performance",
        "",
        (
            "One logical CPU per server; load generator uses separate physical cores. "
            "All responses are validated. Results describe this hosted runner, not all hardware."
        ),
        "",
        (
            "Gate: every scenario needs five valid rounds, MOX median throughput >1.01x "
            "each competitor, and paired-bootstrap 95% lower ratio >1.00. "
            "No failed sample is removed. Latencies are closed-loop, including pipeline queueing."
        ),
        "",
        (
            "| Workload | Connections / pipeline | Framework | Median req/s (min–max) | "
            "p50 / p95 / p99 ms | Errors |"
        ),
        "|---|---:|---|---:|---:|---:|",
    ]
    passed = not diagnostic and repetitions >= 5
    gates = []
    for workload in WORKLOADS:
        for connections, pipeline in SCENARIOS:
            group = {}
            group_valid = {}
            for framework in FRAMEWORKS:
                rows = sorted(
                    (
                        sample
                        for sample in samples
                        if sample["framework"] == framework
                        and sample["workload"] == workload
                        and sample["connections"] == connections
                        and sample["pipeline"] == pipeline
                    ),
                    key=lambda sample: sample["round"],
                )
                group[framework] = rows
                expected_rounds = list(range(repetitions))
                valid = [row["round"] for row in rows] == expected_rounds and all(
                    row.get("exit_code") == 0
                    and row.get("errors") == 0
                    and row.get("requests", 0) > 0
                    and row.get("elapsed_seconds", 0) >= (1 if diagnostic else 10)
                    for row in rows
                )
                passed &= valid
                group_valid[framework] = valid
                if not rows:
                    lines.append(
                        f"| {workload} | {connections}/{pipeline} | {framework} | MISSING | — | — |"
                    )
                    continue
                rates = [row.get("requests_per_second", 0) for row in rows]
                latency = " / ".join(
                    f"{statistics.median(row.get(field, 0) for row in rows) / 1e6:.3f}"
                    for field in ("p50_ns", "p95_ns", "p99_ns")
                )
                errors = sum(row.get("errors", 1) for row in rows)
                lines.append(
                    f"| {workload} | {connections}/{pipeline} | {framework} | "
                    f"{statistics.median(rates):,.0f} ({min(rates):,.0f}–{max(rates):,.0f}) | "
                    f"{latency} | {errors}{'' if valid else ' INVALID'} |"
                )
            for competitor in FRAMEWORKS[1:]:
                mox, other = group["mox"], group[competitor]
                ratio = lower = 0.0
                if len(mox) == len(other) == repetitions and all(
                    row.get("requests_per_second", 0) > 0 for row in mox + other
                ):
                    ratio = statistics.median(
                        row["requests_per_second"] for row in mox
                    ) / statistics.median(row["requests_per_second"] for row in other)
                    lower = bootstrap_lower(
                        [
                            left["requests_per_second"] / right["requests_per_second"]
                            for left, right in zip(mox, other)
                        ]
                    )
                accepted = (
                    not diagnostic
                    and repetitions >= 5
                    and group_valid["mox"]
                    and group_valid[competitor]
                    and ratio > 1.01
                    and lower > 1.0
                    and all(
                        row.get("exit_code") == 0
                        and row.get("errors") == 0
                        and row.get("elapsed_seconds", 0) >= 10
                        for row in mox + other
                    )
                )
                passed &= accepted
                gates.append(
                    {
                        "workload": workload,
                        "connections": connections,
                        "pipeline": pipeline,
                        "competitor": competitor,
                        "median_ratio": ratio,
                        "bootstrap_95_lower_ratio": lower,
                        "passed": accepted,
                    }
                )
    lines += [
        "",
        (
            "| Workload | Connections / pipeline | Compared with | Median ratio | "
            "95% lower ratio | Gate |"
        ),
        "|---|---:|---|---:|---:|---|",
    ]
    for gate in gates:
        lines.append(
            f"| {gate['workload']} | {gate['connections']}/{gate['pipeline']} | "
            f"{gate['competitor']} | {gate['median_ratio']:.3f}x | "
            f"{gate['bootstrap_95_lower_ratio']:.3f}x | {'PASS' if gate['passed'] else 'FAIL'} |"
        )
    status = (
        "DIAGNOSTIC ONLY — NOT ACCEPTANCE"
        if diagnostic
        else ("PASS" if passed else "FAIL")
    )
    lines += ["", f"Overall: **{status}**", ""]
    (destination / "summary.md").write_text("\n".join(lines))
    (destination / "gate.json").write_text(
        json.dumps(
            {"passed": passed, "diagnostic": diagnostic, "comparisons": gates}, indent=2
        )
    )
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as output:
            output.write("\n".join(lines))
    return passed


def listener_records() -> list[dict]:
    """Snapshot TCP listeners, retaining the kernel's address and inode evidence."""
    listeners = []
    for protocol in ("tcp", "tcp6"):
        table = Path(f"/proc/net/{protocol}")
        if protocol == "tcp6" and not table.exists():
            continue
        for row in table.read_text().splitlines()[1:]:
            fields = row.split()
            if fields[3] == "0A" and int(fields[1].rsplit(":", 1)[1], 16) == 8080:
                listeners.append(
                    {
                        "protocol": protocol,
                        "local_address": fields[1],
                        "inode": fields[9],
                        "uid": int(fields[7]),
                    }
                )
    return listeners


def listener_inodes() -> set[str]:
    """Find every TCP listener on the benchmark port in this network namespace."""
    return {listener["inode"] for listener in listener_records()}


def listener_evidence() -> dict:
    """Best-effort owner discovery; kernel-held sockets may have no process fd."""
    listeners = listener_records()
    targets = {f"socket:[{listener['inode']}]" for listener in listeners}
    owners = []
    errors = []
    try:
        processes = sorted(Path("/proc").iterdir())
    except OSError as failure:
        processes = []
        errors.append({"path": "/proc", "error": str(failure)})
    for process_path in processes:
        if not process_path.name.isdigit():
            continue
        try:
            descriptors = list((process_path / "fd").iterdir())
        except FileNotFoundError:
            continue
        except OSError as failure:
            errors.append({"path": str(process_path / "fd"), "error": str(failure)})
            continue
        matches = {}
        for descriptor in descriptors:
            try:
                target = os.readlink(descriptor)
            except FileNotFoundError:
                continue
            except OSError as failure:
                errors.append({"path": str(descriptor), "error": str(failure)})
                continue
            if target in targets:
                matches[descriptor.name] = target
        if not matches:
            continue
        owner = {"pid": int(process_path.name), "descriptors": matches}
        try:
            owner["executable"] = os.readlink(process_path / "exe")
        except OSError as failure:
            owner["executable"] = None
            owner["executable_error"] = str(failure)
        owners.append(owner)
    return {"listeners": listeners, "owners": owners, "inspection_errors": errors}


def server_state(pid: int) -> dict:
    """Read the child after exec, retaining enough evidence to identify its listener."""
    # Snapshot the table first: a newly opened listener must not be compared with
    # an older fd list taken before that listener existed.
    listeners = listener_inodes()
    descriptors = {}
    for descriptor in Path(f"/proc/{pid}/fd").iterdir():
        try:
            descriptors[descriptor.name] = os.readlink(descriptor)
        except FileNotFoundError:
            pass
    return {
        "pid": pid,
        "executable": os.readlink(f"/proc/{pid}/exe"),
        "cpu_affinity": sorted(os.sched_getaffinity(pid)),
        "descriptors": descriptors,
        "listener_inodes": sorted(listeners),
    }


def owns_listeners(state: dict) -> bool:
    listeners = set(state["listener_inodes"])
    sockets = {
        target[len("socket:[") : -1]
        for target in state["descriptors"].values()
        if target.startswith("socket:[") and target.endswith("]")
    }
    return bool(listeners) and listeners <= sockets


def stop_server(process, directory: Path) -> dict:
    started = time.monotonic()
    cleanup = {
        "pid": process.pid,
        "listener_timeout_seconds": 3.0,
        "listener_poll_seconds": 0.05,
        "forced_kill": False,
        "reaped": False,
        "listener_checks": 0,
        "released": False,
    }
    try:
        # Always reap before another sample can start, including an already-exited child.
        if process.poll() is None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            cleanup["forced_kill"] = True
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait(timeout=5)
        cleanup["reaped"] = True
        cleanup["return_code"] = process.returncode
        reaped_at = time.monotonic()
        cleanup["reap_seconds"] = reaped_at - started
        deadline = reaped_at + cleanup["listener_timeout_seconds"]
        # io_uring can retain socket references briefly after the child is reaped.
        # This grace period is outside measurement and applies equally to every server.
        while True:
            listeners = listener_inodes()
            cleanup["listener_checks"] += 1
            cleanup["final_listener_inodes"] = sorted(listeners)
            cleanup["listener_wait_seconds"] = time.monotonic() - reaped_at
            if not listeners:
                cleanup["released"] = True
                break
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                cleanup["evidence"] = listener_evidence()
                raise RuntimeError(
                    "Benchmark listener remains after server exit: "
                    + json.dumps(cleanup["evidence"], sort_keys=True)
                )
            time.sleep(min(cleanup["listener_poll_seconds"], remaining))
    except (OSError, RuntimeError, subprocess.SubprocessError) as failure:
        cleanup["error"] = str(failure)
        raise
    finally:
        cleanup["elapsed_seconds"] = time.monotonic() - started
        (directory / "cleanup.json").write_text(json.dumps(cleanup, indent=2))
    return cleanup


@contextlib.contextmanager
def server(binary: Path, framework: str, cpu: int, directory: Path):
    # Never connect to, replace or silently reuse a listener left by another sample.
    if listener_inodes():
        raise RuntimeError("Benchmark port 8080 already has a listener before startup")
    binary = binary.resolve()
    ready_marker = {"mox": "READY backend=uring", "axum": "READY axum"}.get(framework)
    log_path = directory / "server.log"
    with log_path.open("w") as log:
        process = subprocess.Popen(
            ["taskset", "-c", str(cpu), str(binary)],
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            env={**os.environ, "GOMAXPROCS": "1"},
        )
        try:
            deadline = time.monotonic() + 15
            while True:
                if process.poll() is not None:
                    raise RuntimeError(f"{framework} exited: {process.returncode}")
                state = server_state(process.pid)
                state["ready_marker"] = ready_marker is None or ready_marker in (
                    log_path.read_text().splitlines()
                )
                (directory / "server-state.json").write_text(json.dumps(state, indent=2))
                # Popen initially exposes taskset, which still has the client's affinity.
                # A successful connection alone could instead belong to a stale server.
                executed = state["executable"] == str(binary)
                if executed and state["cpu_affinity"] != [cpu]:
                    raise RuntimeError(f"{framework} has incorrect CPU affinity: {state}")
                if state["listener_inodes"] and not owns_listeners(state):
                    raise RuntimeError(f"Benchmark listener is not owned by new PID: {state}")
                if executed and state["ready_marker"] and owns_listeners(state):
                    if framework == "mox" and not any(
                        "io_uring" in target for target in state["descriptors"].values()
                    ):
                        raise RuntimeError("MOX has no live io_uring file descriptor")
                    with socket.create_connection(("127.0.0.1", 8080), timeout=0.2):
                        pass
                    if process.poll() is not None:
                        raise RuntimeError(f"{framework} exited during readiness check")
                    break
                if time.monotonic() >= deadline:
                    raise RuntimeError(f"{framework} startup timeout: {state}")
                time.sleep(0.05)
            yield process
        finally:
            stop_server(process, directory)


def load(
    loadgen: Path,
    client_cpus: list[int],
    directory: Path,
    stage: str,
    workload: str,
    connections: int,
    pipeline: int,
    duration: int,
) -> dict:
    # resource is Linux-only; keep deterministic report/parser checks portable.
    import resource

    args = [
        "taskset",
        "-c",
        ",".join(map(str, client_cpus)),
        str(loadgen),
        "-workload",
        workload,
        "-connections",
        str(connections),
        "-pipeline",
        str(pipeline),
        "-duration",
        f"{duration}s",
    ]
    started = time.monotonic()
    usage_before = resource.getrusage(resource.RUSAGE_CHILDREN)
    try:
        completed = subprocess.run(
            args,
            check=False,
            capture_output=True,
            text=True,
            timeout=duration + 15,
            env={**os.environ, "GOMAXPROCS": str(len(client_cpus))},
        )
        stdout, stderr, code = completed.stdout, completed.stderr, completed.returncode
    except subprocess.TimeoutExpired as failure:
        stdout = failure.stdout or b""
        stderr = failure.stderr or b""
        stdout = stdout.decode() if isinstance(stdout, bytes) else stdout
        stderr = stderr.decode() if isinstance(stderr, bytes) else stderr
        code = 124
    (directory / f"{stage}.stdout.json").write_text(stdout)
    (directory / f"{stage}.stderr.log").write_text(stderr)
    try:
        measured = json.loads(stdout)
    except json.JSONDecodeError:
        measured = {"errors": 1, "first_error": "loadgen did not produce JSON"}
    usage_after = resource.getrusage(resource.RUSAGE_CHILDREN)
    measured["loadgen_cpu_seconds"] = (
        usage_after.ru_utime
        + usage_after.ru_stime
        - usage_before.ru_utime
        - usage_before.ru_stime
    )
    measured["loadgen_cpu_capacity_fraction"] = measured["loadgen_cpu_seconds"] / (
        max(time.monotonic() - started, 0.000001) * len(client_cpus)
    )
    measured.update(
        {"exit_code": code, "command": args, "wall_seconds": time.monotonic() - started}
    )
    return measured


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin-dir", type=Path, default=ROOT / "zig-out/bin")
    parser.add_argument("--output", type=Path, default=ROOT / "tmp/http-performance")
    parser.add_argument("--seconds", type=int, default=10)
    parser.add_argument("--repetitions", type=int, default=5)
    parser.add_argument("--seed", type=int, default=61423)
    parser.add_argument(
        "--diagnostic",
        action="store_true",
        help="One short correctness round; cannot satisfy the acceptance gate",
    )
    args = parser.parse_args()
    if os.environ.get("GITHUB_ACTIONS") != "true" or not os.environ.get(
        "GITHUB_RUN_ID"
    ):
        parser.error("Performance execution is restricted to GitHub Actions")
    if args.diagnostic:
        args.seconds, args.repetitions = 1, 1
    elif args.seconds < 10 or args.repetitions < 5:
        parser.error("Acceptance requires >=10 seconds and >=5 repetitions")
    args.output.mkdir(parents=True, exist_ok=True)
    server_cpu, client_cpus, layout = cpu_layout()
    os.sched_setaffinity(0, client_cpus)
    binaries = {
        name: (args.bin_dir / f"mox-bench-{name}").resolve() for name in FRAMEWORKS
    }
    loadgen = (args.bin_dir / "http-loadgen").resolve()
    environment = {
        "github_run_id": os.environ["GITHUB_RUN_ID"],
        "github_sha": os.environ.get("GITHUB_SHA"),
        "server_cpu": server_cpu,
        "loadgen_cpus": client_cpus,
        "cpu_layout": layout,
        "duration_seconds": args.seconds,
        "repetitions": args.repetitions,
        "seed": args.seed,
        "diagnostic": args.diagnostic,
        "build_configuration": {
            "zig": "ReleaseFast -Dcpu=baseline",
            "rust": "release target-cpu=x86-64 lto=fat",
            "go": "GOAMD64=v1 CGO_ENABLED=0",
        },
        "binaries_sha256": {
            name: hashlib.sha256(path.read_bytes()).hexdigest()
            for name, path in {**binaries, "loadgen": loadgen}.items()
        },
        "commands": [
            command(items)
            for items in (
                ["uname", "-a"],
                ["lscpu"],
                ["zig", "version"],
                ["rustc", "-Vv"],
                ["go", "version"],
                ["git", "status", "--short"],
                ["sysctl", "kernel.io_uring_disabled", "net.core.somaxconn"],
                ["go", "version", "-m", str(binaries["fasthttp"])],
            )
        ],
        "os_release": Path("/etc/os-release").read_text(),
        "cpuinfo": Path("/proc/cpuinfo").read_text(),
    }
    (args.output / "environment.json").write_text(json.dumps(environment, indent=2))
    rng = random.Random(args.seed)
    schedule = []
    for repetition in range(args.repetitions):
        cases = [
            (workload, connections, pipeline)
            for workload in WORKLOADS
            for connections, pipeline in SCENARIOS
        ]
        rng.shuffle(cases)
        for workload, connections, pipeline in cases:
            order = list(FRAMEWORKS)
            rng.shuffle(order)
            schedule.extend(
                {
                    "round": repetition,
                    "workload": workload,
                    "connections": connections,
                    "pipeline": pipeline,
                    "framework": framework,
                }
                for framework in order
            )
    (args.output / "schedule.json").write_text(json.dumps(schedule, indent=2))
    samples = []
    for index, case in enumerate(schedule):
        directory = args.output / f"{index:03d}-{case['framework']}-{case['workload']}"
        directory.mkdir()
        sample = dict(case)
        try:
            with server(
                binaries[case["framework"]], case["framework"], server_cpu, directory
            ) as process:
                warmup = load(
                    loadgen,
                    client_cpus,
                    directory,
                    "warmup",
                    case["workload"],
                    case["connections"],
                    case["pipeline"],
                    2,
                )
                (directory / "warmup.json").write_text(json.dumps(warmup, indent=2))
                if warmup["exit_code"] != 0:
                    raise RuntimeError(
                        f"Warmup correctness failed: {warmup.get('first_error')}"
                    )
                sample.update(
                    load(
                        loadgen,
                        client_cpus,
                        directory,
                        "measurement",
                        case["workload"],
                        case["connections"],
                        case["pipeline"],
                        args.seconds,
                    )
                )
                if process.poll() is not None:
                    raise RuntimeError("Server exited during measurement")
        except (
            OSError,
            RuntimeError,
            ValueError,
            subprocess.SubprocessError,
        ) as failure:
            sample.update(
                {
                    "exit_code": 1,
                    "errors": max(1, sample.get("errors", 0)),
                    "first_error": str(failure),
                }
            )
        cleanup_path = directory / "cleanup.json"
        if cleanup_path.exists():
            sample["cleanup"] = json.loads(cleanup_path.read_text())
        samples.append(sample)
        (directory / "sample.json").write_text(json.dumps(sample, indent=2))
        with (args.output / "samples.jsonl").open("a") as output:
            output.write(json.dumps(sample) + "\n")
        print(
            f"{index + 1}/{len(schedule)} {case}: {sample.get('requests_per_second', 0):.0f} req/s "
            f"errors={sample.get('errors')}",
            flush=True,
        )
    accepted = report(samples, args.output, args.repetitions, args.diagnostic)
    if args.diagnostic:
        return (
            0
            if all(
                sample.get("exit_code") == 0
                and sample.get("errors") == 0
                and sample.get("requests", 0) > 0
                for sample in samples
            )
            else 1
        )
    return 0 if accepted else 1


if __name__ == "__main__":
    sys.exit(main())
