#!/usr/bin/env python3
"""MOX-only CPU profiling in GitHub Actions; never an acceptance sample.

Usage: python3 bench/http/profile.py
Uses the existing ReleaseFast binary unchanged. The workflow installs Linux perf
and permits profiling after all comparative measurements have finished.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import select
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

import run as benchmark


def select_perf(directory: Path, explicit: str | None = None) -> str:
    """Bypass Ubuntu's kernel-specific wrapper when only generic tools exist."""
    candidates = [explicit] if explicit else [shutil.which("perf")]
    if not explicit:
        candidates.extend(
            str(path) for path in sorted(Path("/usr/lib/linux-tools").glob("*/perf"))
        )
    attempts = []
    for candidate in dict.fromkeys(item for item in candidates if item):
        try:
            result = benchmark.command([candidate, "--version"])
        except OSError as failure:
            result = {"command": [candidate, "--version"], "error": str(failure)}
        attempts.append(result)
        (directory / "perf-discovery.json").write_text(json.dumps(attempts, indent=2))
        if result.get("exit_code") == 0:
            return candidate
    (directory / "perf-discovery.json").write_text(json.dumps(attempts, indent=2))
    raise RuntimeError("No usable Linux perf executable; inspect perf-discovery.json")


def require_valid_load(result: dict, seconds: int) -> None:
    if (
        result.get("exit_code") != 0
        or result.get("errors") != 0
        or result.get("requests", 0) <= 0
        or result.get("elapsed_seconds", 0) < seconds
    ):
        raise RuntimeError(f"Profile traffic failed response/duration validation: {result}")


def verify_target(pid: int, binary: Path, cpu: int) -> dict:
    state = benchmark.server_state(pid)
    if (
        state["executable"] != str(binary.resolve())
        or state["cpu_affinity"] != [cpu]
        or not benchmark.owns_listeners(state)
        or not any("io_uring" in item for item in state["descriptors"].values())
    ):
        raise RuntimeError(f"Profile target identity/backend check failed: {state}")
    return state


def control_recording(process, control_fd: int, ack_fd: int, action: str) -> bytes:
    """Require a real ACK frame, accepting perf versions with a trailing NUL."""
    if process.poll() is not None:
        raise RuntimeError(f"perf exited before {action}: {process.returncode}")
    os.write(control_fd, f"{action}\n".encode())
    deadline = time.monotonic() + 5
    acknowledgement = bytearray()
    while time.monotonic() < deadline:
        readable, _, _ = select.select([ack_fd], [], [], max(0, deadline - time.monotonic()))
        if not readable:
            break
        chunk = os.read(ack_fd, 1)
        if not chunk:
            break
        acknowledgement.extend(chunk)
        # Read only through the newline: some perf versions append a NUL,
        # which may arrive separately and prefix the next command's ACK.
        frame = bytes(acknowledgement).removeprefix(b"\0")
        if frame == b"ack\n":
            return bytes(acknowledgement)
        if not b"ack\n".startswith(frame):
            break
    raise RuntimeError(
        f"perf did not acknowledge {action} (received {bytes(acknowledgement)!r}); "
        "inspect perf-record.stderr.log"
    )


def collect(perf: str, binary: Path, loadgen: Path, directory: Path, result: dict) -> None:
    connections = result.get("connections", 64)
    result.update({"workload": "plain", "connections": connections, "pipeline": 1})
    server_cpu, client_cpus, layout = benchmark.cpu_layout()
    os.sched_setaffinity(0, client_cpus)
    result.update({"server_cpu": server_cpu, "loadgen_cpus": client_cpus, "cpu_layout": layout})
    with benchmark.server(binary, "mox", server_cpu, directory) as server:
        warmup = benchmark.load(loadgen, client_cpus, directory, "warmup", "plain", connections, 1, 2)
        (directory / "warmup.json").write_text(json.dumps(warmup, indent=2))
        require_valid_load(warmup, 2)
        result["target_before"] = verify_target(server.pid, binary, server_cpu)

        control_read, control_write = os.pipe()
        ack_read, ack_write = os.pipe()
        args = [
            perf,
            "record",
            "-e", "cpu-clock",
            "-F", "199",
            "--call-graph", "dwarf,8192",
            "--delay=-1",
            f"--control=fd:{control_read},{ack_write}",
            "-p", str(server.pid),
            "-o", str(directory / "perf.data"),
        ]
        result["record_command"] = args
        process = None
        recording_complete = False
        sigint_sent = False
        with (directory / "perf-record.stderr.log").open("w") as log:
            try:
                process = subprocess.Popen(
                    args,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    pass_fds=(control_read, ack_write),
                    start_new_session=True,
                )
                result["control_acknowledgements"] = {}
                result["control_acknowledgements"]["enable"] = control_recording(
                    process, control_write, ack_read, "enable"
                ).hex()
                measured = benchmark.load(
                    loadgen, client_cpus, directory, "profile-load", "plain", connections, 1, 10
                )
                result["load"] = measured
                (directory / "profile-load.json").write_text(json.dumps(measured, indent=2))
                require_valid_load(measured, 10)
                result["target_after"] = verify_target(server.pid, binary, server_cpu)
                result["control_acknowledgements"]["disable"] = control_recording(
                    process, control_write, ack_read, "disable"
                ).hex()
                recording_complete = True
            finally:
                try:
                    if process is not None:
                        # Keep the control pipe open through recorder exit. Closing it first
                        # sends POLLHUP, which some perf versions mishandle during teardown.
                        if process.poll() is None:
                            try:
                                process.send_signal(signal.SIGINT)
                            except ProcessLookupError:
                                pass
                            else:
                                # Popen may detect an exit during send_signal and skip delivery.
                                sigint_sent = process.returncode is None
                        try:
                            result["record_exit_code"] = process.wait(timeout=10)
                        except subprocess.TimeoutExpired:
                            process.kill()
                            process.wait(timeout=5)
                            raise RuntimeError("perf failed to flush the CPU profile after SIGINT")
                finally:
                    for descriptor in (control_read, control_write, ack_read, ack_write):
                        os.close(descriptor)
        # perf may retain SIGINT as its exit status after flushing a valid recording.
        # Only our stop of a live, acknowledged recorder can explain that status.
        expected_interrupt = recording_complete and sigint_sent
        result["record_sigint_sent"] = sigint_sent
        if result["record_exit_code"] != 0 and not (
            expected_interrupt and result["record_exit_code"] == -signal.SIGINT
        ):
            raise RuntimeError(f"perf record failed: {result['record_exit_code']}")

    report = benchmark.command([
        perf, "report",
        "--stdio",
        "--no-children",
        "--percent-limit", "0.5",
        "-i", str(directory / "perf.data"),
    ])
    (directory / "perf-report.txt").write_text(report["stdout"])
    (directory / "perf-report.stderr.log").write_text(report["stderr"])
    result["report_command"] = report["command"]
    result["report_exit_code"] = report["exit_code"]
    samples = re.search(
        r"(?m)^# Samples:\s+([0-9]+(?:,[0-9]{3})*(?:\.[0-9]+)?)[KMG]?\s+of event\b",
        report["stdout"],
    )
    if (
        report["exit_code"] != 0
        or samples is None
        or float(samples[1].replace(",", "")) <= 0
    ):
        raise RuntimeError("perf report failed or contains no samples; inspect perf-report logs")


def write_summary(directory: Path, result: dict) -> None:
    (directory / "profile.json").write_text(json.dumps(result, indent=2))
    lines = [
        "# MOX CPU profile — diagnostic only",
        "",
        f"Status: **{'PASS' if result['success'] else 'FAIL'}**",
        "",
        "This is an instrumented MOX-only run, excluded from performance acceptance.",
        "The unchanged ReleaseFast binary serves plain HTTP with "
        f"{result.get('connections', 64)} connections / pipeline 1",
        "for 10 seconds under response validation. Sampling uses cpu-clock at 199 Hz and",
        "DWARF stacks (8192 bytes). Profiling overhead invalidates throughput comparisons.",
        "See profile/perf-report.txt, perf.data, profile.json and recorder/traffic logs.",
        "Optimized/inlined frames and unavailable kernel symbols can limit attribution.",
    ]
    if result.get("error"):
        lines += ["", f"Error: {result['error']}"]
    summary = "\n".join(lines) + "\n"
    (directory / "summary.md").write_text(summary)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
            output.write(summary)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin-dir", type=Path, default=benchmark.ROOT / "zig-out/bin")
    parser.add_argument(
        "--output", type=Path, default=benchmark.ROOT / "tmp/http-performance/profile"
    )
    parser.add_argument(
        "--perf", help="Explicit perf executable instead of system/package discovery"
    )
    parser.add_argument("--connections", type=int, choices=(1, 64), default=64)
    args = parser.parse_args()
    if os.environ.get("GITHUB_ACTIONS") != "true" or not os.environ.get("GITHUB_RUN_ID"):
        parser.error("CPU profiling is restricted to GitHub Actions")
    directory = args.output.resolve()
    directory.mkdir(parents=True, exist_ok=True)
    result = {
        "diagnostic_only": True,
        "acceptance_sample": False,
        "success": False,
        "github_run_id": os.environ["GITHUB_RUN_ID"],
        "github_sha": os.environ.get("GITHUB_SHA"),
        "build_configuration": "unchanged ReleaseFast -Dcpu=baseline",
        "connections": args.connections,
        "setup_outcome": os.environ.get("PROFILE_SETUP_OUTCOME"),
    }
    try:
        if result["setup_outcome"] not in (None, "success"):
            raise RuntimeError("CPU profiling setup failed; inspect profile/setup.log")
        binary = (args.bin_dir / "mox-bench-mox").resolve()
        loadgen = (args.bin_dir / "http-loadgen").resolve()
        result["binaries_sha256"] = {
            name: hashlib.sha256(path.read_bytes()).hexdigest()
            for name, path in {"mox": binary, "loadgen": loadgen}.items()
        }
        result["binary_metadata"] = [
            benchmark.command(["file", str(binary)]),
            benchmark.command(["readelf", "-S", str(binary)]),
        ]
        # Keep the identical executable with perf.data for later offline symbolization.
        shutil.copy2(binary, directory / "mox-bench-mox")
        perf = select_perf(directory, args.perf)
        collect(perf, binary, loadgen, directory, result)
        result["success"] = True
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as failure:
        result["error"] = str(failure)
    finally:
        write_summary(directory, result)
    print(json.dumps(result, indent=2), flush=True)
    return 0 if result["success"] else 1


if __name__ == "__main__":
    sys.exit(main())
