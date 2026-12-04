#!/usr/bin/env python3
"""Run paired TCP echo measurements; preserve every trial, including failures."""

import argparse
import hashlib
import json
import math
import os
import platform
import random
import statistics
import subprocess
import time
from decimal import Decimal, InvalidOperation
from pathlib import Path


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def command_output(command, directory, name):
    record = {}
    try:
        run_logged(command, directory, name, record, timeout=10)
    except Exception as error:
        record["error"] = str(error)
    for stream in ("stdout", "stderr"):
        path = directory / f"{name}.{stream}"
        record[stream] = path.read_text(encoding="utf-8", errors="replace") if path.exists() else ""
    return record


def cpu_pair():
    if not hasattr(os, "sched_getaffinity"):
        return None
    allowed = sorted(os.sched_getaffinity(0))
    first = allowed[0]
    first_key = None
    for cpu in allowed:
        topology = Path(f"/sys/devices/system/cpu/cpu{cpu}/topology")
        try:
            key = ((topology / "physical_package_id").read_text().strip(),
                   (topology / "core_id").read_text().strip())
        except OSError:
            return None
        if first_key is None:
            first_key = key
        elif key != first_key:
            return first, cpu
    return None


def pin(process, cpu):
    if cpu is not None:
        os.sched_setaffinity(process.pid, {cpu})


MIN_REPETITIONS = 10
MIN_WARMUP_SECONDS = 10
MIN_DURATION_SECONDS = 30
ACCEPTANCE_CRITERION = (
    f"Every requested cell must have all requested pairs measured, at least {MIN_REPETITIONS} "
    f"pairs, warmup >= {MIN_WARMUP_SECONDS} seconds and measurement >= {MIN_DURATION_SECONDS} "
    "seconds; the paired-median percentile-bootstrap 95% throughput-ratio lower bound "
    "must be > 1.0 and the p99-ratio upper bound must be <= 1.0 (Mox/Tokio)."
)


def integer_seconds(value):
    try:
        seconds = Decimal(value)
    except InvalidOperation as error:
        raise argparse.ArgumentTypeError("Seconds must be a finite whole number") from error
    if (not seconds.is_finite() or seconds < 0 or seconds > (1 << 64) - 1 or
            seconds != seconds.to_integral_value()):
        raise argparse.ArgumentTypeError("Seconds must be a whole number in 0..2^64-1")
    return int(seconds)


def validate_client_json(stdout, connections, payload, warmup, duration):
    def invalid_constant(value):
        raise ValueError(f"Non-finite JSON number: {value}")

    def unique_fields(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError(f"Duplicate client JSON field: {key}")
            result[key] = value
        return result

    result = json.loads(stdout, parse_constant=invalid_constant, object_pairs_hook=unique_fields)
    if not isinstance(result, dict):
        raise ValueError("Client result must be an object")

    def counter(field, positive=False):
        value = result.get(field)
        if type(value) is not int or not (int(positive) <= value <= (1 << 64) - 1):
            raise ValueError(f"Invalid or missing integer counter: {field}")
        return value

    for field in ("errors", "timeouts", "warmup_errors", "warmup_timeouts"):
        if counter(field) != 0:
            raise ValueError(f"Client reported failures: {field}")
    for field in ("warmup_completed", "warmup_cutoffs", "measurement_cutoffs"):
        counter(field)
    for field, expected in (("connections", connections), ("payload_bytes", payload),
                            ("warmup_seconds", warmup), ("duration_seconds", duration)):
        if counter(field) != expected:
            raise ValueError(f"Client configuration mismatch: {field}")
    for field in ("operation_timeout_seconds", "allocation_budget_bytes"):
        counter(field, positive=True)
    completed = counter("completed", positive=True)
    if counter("sample_count", positive=True) != completed:
        raise ValueError("Sample count must equal measured completions")
    for field in ("completed_per_second", "bytes_per_second", "payload_bytes_per_second",
                  "elapsed_seconds"):
        value = result.get(field)
        if type(value) not in (int, float) or not math.isfinite(value) or value <= 0:
            raise ValueError(f"Invalid or missing positive metric: {field}")
    # The client prints rates to three decimal places, using the scheduled duration.
    rate = completed / duration
    for field, expected in (("completed_per_second", rate),
                            ("bytes_per_second", rate * payload),
                            ("payload_bytes_per_second", rate * payload)):
        if not math.isclose(result[field], expected, rel_tol=1e-12, abs_tol=0.000501):
            raise ValueError(f"Rate does not match measured completions: {field}")
    histogram = result.get("rtt_histogram")
    if (not isinstance(histogram, list) or len(histogram) != 64 or
            any(type(count) is not int or not 0 <= count <= (1 << 64) - 1
                for count in histogram)):
        raise ValueError("RTT histogram must contain 64 nonnegative integer buckets")
    if sum(histogram) != completed:
        raise ValueError("Histogram sample count must equal measured completions")
    for field, percentile in (("p50_ns", 50), ("p95_ns", 95), ("p99_ns", 99)):
        reported = counter(field, positive=True)
        rank = (completed * percentile + 99) // 100
        cumulative = 0
        for index, count in enumerate(histogram):
            cumulative += count
            if cumulative >= rank:
                if reported != (1 << (index + 1)) - 1:
                    raise ValueError(f"Percentile does not match RTT histogram: {field}")
                break
    return result


def process_snapshot(pid):
    """Read Linux counters internally; only CPU deltas are persisted."""
    try:
        proc = Path(f"/proc/{pid}")
        stat = (proc / "stat").read_text().rsplit(")", 1)[1].split()
        status = (proc / "status").read_text().splitlines()
        fields = dict(line.split(":", 1) for line in status if ":" in line)
        return {
            "cpu_seconds_total": (int(stat[11]) + int(stat[12])) / os.sysconf("SC_CLK_TCK"),
            "lifetime_peak_rss_bytes": int(fields["VmHWM"].split()[0]) * 1024,
            "threads": int(fields["Threads"].strip()),
        }
    except (OSError, KeyError, ValueError, AttributeError, IndexError):
        return None


def stop_server(process):
    """Bound both graceful termination and forced cleanup; never block on pipes."""
    errors = []
    for action in (process.terminate, process.kill):
        if process.poll() is not None:
            break
        try:
            action()
            process.wait(timeout=5)
        except (OSError, subprocess.TimeoutExpired) as error:
            errors.append(str(error))
    return {"exit_code": process.poll(), "cleanup_complete": process.poll() is not None,
            "cleanup_errors": errors}


def run_logged(command, directory, name, record, timeout, cpu=None):
    record.update({"command": command, "exit_code": None, "timed_out": False,
                   "stdout_file": f"{name}.stdout", "stderr_file": f"{name}.stderr"})
    process = None
    try:
        # Direct files retain partial output on timeout, without an unbounded pipe drain.
        with (directory / record["stdout_file"]).open("w", encoding="utf-8") as stdout, \
                (directory / record["stderr_file"]).open("w", encoding="utf-8") as stderr:
            process = subprocess.Popen(command, stdout=stdout, stderr=stderr)
            pin(process, cpu)
            process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        record["timed_out"] = True
        raise
    except Exception as error:
        record["error"] = str(error)
        raise
    finally:
        if process is not None:
            record.update(stop_server(process))
    if record["exit_code"] != 0:
        raise RuntimeError(f"{name} failed: exit {record['exit_code']}")


def wait_ready(server, stderr_path, port):
    deadline = time.monotonic() + 15
    with stderr_path.open(encoding="utf-8", errors="replace") as stderr:
        while time.monotonic() < deadline:
            line = stderr.readline()
            if line.startswith("READY "):
                if line.strip() != f"READY {port}":
                    raise RuntimeError(f"Unexpected readiness: {line.strip()!r}")
                return
            if server.poll() is not None:
                raise RuntimeError(f"Server exited before readiness: {server.returncode}")
            if not line:
                time.sleep(0.05)
    raise TimeoutError("Server readiness timed out after 15 seconds")


def resource_window(before, after):
    delta = None
    if before is not None and after is not None:
        measured = after["cpu_seconds_total"] - before["cpu_seconds_total"]
        if measured >= 0:
            delta = measured
    return {
        "cpu_seconds_delta": delta,
        "cpu_window": "after readiness through preflight, warmup and measurement; before termination",
        "lifetime_peak_rss_bytes": after["lifetime_peak_rss_bytes"] if after else None,
        "rss_scope": "VmHWM lifetime peak through final snapshot; not a window delta",
        "threads_at_final_snapshot": after["threads"] if after else None,
    }


def trial(args, implementation, connections, payload, repetition, sequence, affinity):
    directory = args.output / f"c{connections}-b{payload}" / f"r{repetition:02}-{implementation}"
    directory.mkdir(parents=True, exist_ok=False)
    executable = args.mox if implementation == "mox" else args.tokio
    server_command = [str(executable), str(args.port), str(args.max_connections),
                      str(args.buffer_bytes)]
    record = {
        "implementation": implementation, "connections": connections,
        "payload_bytes": payload, "repetition": repetition, "sequence": sequence,
        "server_command": server_command, "status": "failed", "phase": "server_launch",
        "server": {"command": server_command, "exit_code": None,
                   "timed_out": False, "stdout_file": "server.stdout", "stderr_file": "server.stderr"},
    }
    server = None
    cpu_start = None
    try:
        with (directory / "server.stdout").open("w", encoding="utf-8") as stdout, \
                (directory / "server.stderr").open("w", encoding="utf-8") as stderr:
            server = subprocess.Popen(server_command, stdout=stdout, stderr=stderr)
        pin(server, affinity[0] if affinity else None)
        record["phase"] = "readiness"
        wait_ready(server, directory / "server.stderr", args.port)
        cpu_start = process_snapshot(server.pid)
        record["phase"] = "correctness"
        record["correctness"] = {}
        run_logged([str(args.client), "--check", str(args.port)], directory, "correctness",
                   record["correctness"], timeout=20)
        record["phase"] = "load"
        client_command = [str(args.client), str(args.port), str(connections), str(payload),
                          str(args.warmup), str(args.duration)]
        record["client_command"] = client_command
        record["client"] = {}
        start = time.monotonic()
        try:
            run_logged(client_command, directory, "client", record["client"],
                       timeout=args.warmup + args.duration + 45,
                       cpu=affinity[1] if affinity else None)
        finally:
            record["load_wall_seconds_including_warmup"] = time.monotonic() - start
        record["phase"] = "validation"
        result = validate_client_json((directory / "client.stdout").read_text(encoding="utf-8"),
                                      connections, payload, args.warmup, args.duration)
        record["result"] = result
        if server.poll() is not None:
            raise RuntimeError(f"Server exited unexpectedly: {server.returncode}")
        record["status"] = "measured"
        record["phase"] = "complete"
    except Exception as error:
        record["error"] = f"{type(error).__name__}: {error}"
        if isinstance(error, TimeoutError) and record["phase"] == "readiness":
            record["server"]["timed_out"] = True
        if server is None:
            record["server"]["launch_error"] = record["error"]
    finally:
        if server is not None:
            record["server_resources"] = resource_window(cpu_start, process_snapshot(server.pid))
            record["server"].update(stop_server(server))
        record["server_stop_exit_code"] = record["server"]["exit_code"]
        record["cleanup_complete"] = all(
            record.get(name, {}).get("cleanup_complete", True)
            for name in ("server", "correctness", "client")
        )
        if not record["cleanup_complete"]:
            record["status"] = "failed"
            record["cleanup_error"] = "Process still alive after bounded cleanup; stop series"
        record["stop_policy"] = "process termination after load; not a graceful-shutdown test"
        (directory / "result.json").write_text(json.dumps(record, indent=2) + "\n",
                                               encoding="utf-8")
    print(json.dumps(record), flush=True)
    return record


def paired_summary(records, repetitions, warmup, duration, seed, requested_cells=None):
    cells = sorted(set(requested_cells) if requested_cells is not None else
                   {(r["connections"], r["payload_bytes"]) for r in records})
    summaries = []
    for connections, payload in cells:
        rows = [r for r in records if (r["connections"], r["payload_bytes"]) ==
                (connections, payload)]
        by_key = {(r["repetition"], r["implementation"]): r for r in rows}
        throughput_ratios = []
        latency_ratios = []
        for repetition in range(1, repetitions + 1):
            mox = by_key.get((repetition, "mox"), {})
            tokio = by_key.get((repetition, "tokio"), {})
            if mox.get("status") == tokio.get("status") == "measured":
                throughput_ratios.append(mox["result"]["completed_per_second"] /
                                         tokio["result"]["completed_per_second"])
                latency_ratios.append(mox["result"]["p99_ns"] /
                                      tokio["result"]["p99_ns"])
        summary = {"connections": connections, "payload_bytes": payload,
                   "successful_pairs": len(throughput_ratios), "status": "inconclusive"}
        if throughput_ratios:
            rng = random.Random(seed)
            # Paired resampling keeps a run, rather than a message, the sampling unit.
            samples = [[], []]
            for _ in range(10000):
                indices = [rng.randrange(len(throughput_ratios))
                           for _ in throughput_ratios]
                samples[0].append(statistics.median(throughput_ratios[i] for i in indices))
                samples[1].append(statistics.median(latency_ratios[i] for i in indices))
            for values in samples:
                values.sort()
            summary.update({
                "throughput_ratio_median": statistics.median(throughput_ratios),
                "p99_ratio_median": statistics.median(latency_ratios),
                "throughput_ratio_ci95": [samples[0][249], samples[0][9749]],
                "p99_ratio_ci95": [samples[1][249], samples[1][9749]],
                "ci_method": "percentile bootstrap of paired run medians, 10000 samples",
            })
            qualified = (len(throughput_ratios) == repetitions and
                         len(rows) == len(by_key) == 2 * repetitions and
                         repetitions >= MIN_REPETITIONS and warmup >= MIN_WARMUP_SECONDS and
                         duration >= MIN_DURATION_SECONDS)
            if qualified:
                summary["status"] = ("passes_declared_cell" if
                                     summary["throughput_ratio_ci95"][0] > 1.0 and
                                     summary["p99_ratio_ci95"][1] <= 1.0 else
                                     "fails_declared_cell")
        summaries.append(summary)
    return summaries


def decision_exit_code(records, summaries, requested_cells, acceptance):
    if any(record["status"] != "measured" for record in records):
        return 1
    if acceptance:
        by_cell = {(row["connections"], row["payload_bytes"]): row for row in summaries}
        if not requested_cells or any(
                by_cell.get(cell, {}).get("status") != "passes_declared_cell"
                for cell in requested_cells):
            return 1
    return 0


def save_summary(args, records, cells, series_error=None):
    summaries = paired_summary(records, args.repetitions, args.warmup, args.duration,
                               args.seed, requested_cells=cells)
    exit_code = decision_exit_code(records, summaries, cells, args.acceptance)
    outcome = {"mode": "acceptance" if args.acceptance else "smoke",
               "criterion": ACCEPTANCE_CRITERION, "summary": summaries,
               "exit_code": 1 if series_error else exit_code}
    if series_error:
        outcome["series_error"] = series_error
    (args.output / "summary.json").write_text(json.dumps(summaries, indent=2) + "\n",
                                              encoding="utf-8")
    (args.output / "result.json").write_text(json.dumps(outcome, indent=2) + "\n",
                                             encoding="utf-8")
    print(json.dumps(outcome), flush=True)
    return outcome["exit_code"]


def self_test():
    """Synthetic parser/schema/statistics checks; no benchmark processes are started."""
    import copy
    import unittest

    class SyntheticTests(unittest.TestCase):
        def test_integer_seconds(self):
            self.assertEqual(integer_seconds("30.0"), 30)
            self.assertEqual(str(integer_seconds("1e1")), "10")
            self.assertEqual(integer_seconds("0"), 0)
            for value in ("NaN", "Infinity", "-1", "0.5", "30.00000000000000001",
                          "garbage", str(1 << 64)):
                with self.subTest(value=value), self.assertRaises(argparse.ArgumentTypeError):
                    integer_seconds(value)

        def fixture(self):
            return {
                "completed": 300, "sample_count": 300, "completed_per_second": 10.0,
                "bytes_per_second": 640.0, "payload_bytes_per_second": 640.0,
                "p50_ns": 1023, "p95_ns": 1023, "p99_ns": 1023,
                "errors": 0, "timeouts": 0, "warmup_errors": 0, "warmup_timeouts": 0,
                "warmup_completed": 100, "warmup_cutoffs": 1, "measurement_cutoffs": 1,
                "connections": 1, "payload_bytes": 64, "warmup_seconds": 10,
                "duration_seconds": 30, "elapsed_seconds": 30.001,
                "operation_timeout_seconds": 5, "allocation_budget_bytes": 16384,
                "rtt_histogram": [0] * 9 + [300] + [0] * 54,
            }

        def test_valid_client_schema(self):
            expected = self.fixture()
            self.assertEqual(validate_client_json(json.dumps(expected), 1, 64, 10, 30), expected)

        def test_reject_invalid_client_schema(self):
            fixture = self.fixture()
            for field in fixture:
                invalid = fixture.copy()
                del invalid[field]
                with self.subTest(missing=field), self.assertRaises(ValueError):
                    validate_client_json(json.dumps(invalid), 1, 64, 10, 30)
            mutations = {
                "errors": [1, -1, False], "timeouts": [1], "warmup_errors": [1],
                "connections": [2], "payload_bytes": [1024], "duration_seconds": [3],
                "sample_count": [0, 299], "completed": [0, -1],
                "completed_per_second": [0, -1, float("nan"), float("inf"), "10", True],
                "p99_ns": [0, 1024], "elapsed_seconds": [0, float("inf")],
                "rtt_histogram": [[], [0] * 64, [True] * 64, [-1] * 64, [0.5] * 64],
            }
            for field, values in mutations.items():
                for value in values:
                    invalid = copy.deepcopy(fixture)
                    invalid[field] = value
                    with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                        validate_client_json(json.dumps(invalid), 1, 64, 10, 30)
            for text in ("[]", "{}", '{"errors":0,"errors":0}', '{"errors":NaN}'):
                with self.subTest(text=text), self.assertRaises(ValueError):
                    validate_client_json(text, 1, 64, 10, 30)

        def rows(self, throughput=2.0, latency=0.5):
            return [
                {"connections": 1, "payload_bytes": 64, "implementation": implementation,
                 "repetition": repetition, "status": "measured",
                 "result": {"completed_per_second": throughput if implementation == "mox" else 1,
                            "p99_ns": latency if implementation == "mox" else 1}}
                for repetition in range(1, 11) for implementation in ("mox", "tokio")
            ]

        def test_bootstrap_and_acceptance_boundaries(self):
            cases = ((2.0, 0.5, "passes_declared_cell", 0),
                     (1.0, 0.5, "fails_declared_cell", 1),
                     (2.0, 1.0, "passes_declared_cell", 0),
                     (2.0, 1.01, "fails_declared_cell", 1))
            for throughput, latency, status, code in cases:
                rows = self.rows(throughput, latency)
                summary = paired_summary(rows, 10, 10, 30, 123)
                with self.subTest(throughput=throughput, latency=latency):
                    self.assertEqual(summary[0]["throughput_ratio_ci95"], [throughput] * 2)
                    self.assertEqual(summary[0]["p99_ratio_ci95"], [latency] * 2)
                    self.assertEqual(summary[0]["status"], status)
                    self.assertEqual(decision_exit_code(rows, summary, [(1, 64)], True), code)
                    self.assertEqual(decision_exit_code(rows, summary, [(1, 64)], False), 0)

        def test_incomplete_or_short_series_is_inconclusive(self):
            rows = self.rows()
            for subset, repetitions, warmup, duration in (
                    (rows[:-1], 10, 10, 30), (rows, 10, 9, 30),
                    (rows, 10, 10, 29), (rows[:6], 3, 10, 30), ([], 10, 10, 30)):
                summary = paired_summary(subset, repetitions, warmup, duration, 123, [(1, 64)])
                with self.subTest(count=len(subset), warmup=warmup, duration=duration):
                    self.assertEqual(summary[0]["status"], "inconclusive")
                    self.assertEqual(decision_exit_code(subset, summary, [(1, 64)], True), 1)
            summary = paired_summary(rows, 10, 10, 30, 123, [(1, 64), (64, 64)])
            self.assertEqual(summary[1]["successful_pairs"], 0)
            self.assertEqual(decision_exit_code(rows, summary, [(1, 64), (64, 64)], True), 1)
            failed = copy.deepcopy(rows)
            failed[0]["status"] = "failed"
            self.assertEqual(decision_exit_code(failed, summary, [(1, 64)], False), 1)

        def test_cpu_delta_and_lifetime_peak(self):
            before = {"cpu_seconds_total": 7.0, "lifetime_peak_rss_bytes": 100, "threads": 1}
            after = {"cpu_seconds_total": 9.5, "lifetime_peak_rss_bytes": 120, "threads": 2}
            window = resource_window(before, after)
            self.assertEqual(window["cpu_seconds_delta"], 2.5)
            self.assertEqual(window["lifetime_peak_rss_bytes"], 120)
            self.assertIsNone(resource_window(None, after)["cpu_seconds_delta"])

    suite = unittest.defaultTestLoader.loadTestsFromTestCase(SyntheticTests)
    return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mox", type=Path)
    parser.add_argument("--tokio", type=Path)
    parser.add_argument("--client", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--connections", default="1,64")
    parser.add_argument("--payloads", default="64,1024,16384")
    parser.add_argument("--repetitions", type=int, default=3)
    parser.add_argument("--warmup", type=integer_seconds, default=1, help="Whole seconds, >= 0")
    parser.add_argument("--duration", type=integer_seconds, default=3, help="Whole seconds, > 0")
    parser.add_argument("--max-connections", type=int, default=1024)
    parser.add_argument("--buffer-bytes", type=int, default=16384)
    parser.add_argument("--port", type=int, default=19091)
    parser.add_argument("--seed", type=int, default=20261205)
    parser.add_argument("--acceptance", action="store_true", help=ACCEPTANCE_CRITERION.replace("%", "%%"))
    parser.add_argument("--self-test", action="store_true",
                        help="Run synthetic parser/schema/statistics tests without processes")
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    if any(getattr(args, name) is None for name in ("mox", "tokio", "client", "output")):
        parser.error("Require --mox, --tokio, --client and --output unless --self-test is used")
    if args.repetitions < 1 or args.duration <= 0:
        parser.error("Require positive repetitions/duration and nonnegative warmup")
    try:
        connections_list = list(map(int, args.connections.split(",")))
        payloads = list(map(int, args.payloads.split(",")))
    except ValueError:
        parser.error("Connections and payloads must be comma-separated integers")
    if (args.max_connections <= 0 or args.buffer_bytes <= 0 or
            not 1 <= args.port <= 65535):
        parser.error("Require positive server limits and port in 1..65535")
    if any(count <= 0 or count > args.max_connections for count in connections_list):
        parser.error("Connection count outside server admission limit")
    if any(payload <= 0 for payload in payloads):
        parser.error("Payload must be positive")
    if len(set(connections_list)) != len(connections_list) or len(set(payloads)) != len(payloads):
        parser.error("Connections and payloads must not contain duplicate cells")
    args.mox = args.mox.resolve()
    args.tokio = args.tokio.resolve()
    args.client = args.client.resolve()
    args.output.mkdir(parents=True, exist_ok=False)
    cells = [(connections, payload) for connections in connections_list for payload in payloads]
    metadata = {
        "platform": platform.platform(), "machine": platform.machine(),
        "socket_settings": {"bind": "127.0.0.1", "tcp_nodelay": False, "backlog": 128,
                            "max_connections": args.max_connections,
                            "buffer_bytes": args.buffer_bytes},
        "seed": args.seed, "repetitions": args.repetitions,
        "warmup_seconds": args.warmup, "measurement_seconds": args.duration,
        "requested_cells": cells, "mode": "acceptance" if args.acceptance else "smoke",
        "criterion": ACCEPTANCE_CRITERION,
        "scope": "closed-loop TCP ping-pong; hosted-runner observations, not all-platform acceptance",
        "hashes": {},
    }
    metadata_path = args.output / "metadata.json"
    metadata_path.write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")
    records = []
    series_error = None
    try:
        affinity = cpu_pair()
        metadata["affinity_server_client"] = affinity
        for name in ("mox", "tokio", "client"):
            try:
                metadata["hashes"][name] = sha256(getattr(args, name))
            except OSError as error:
                metadata["hashes"][name] = {"error": str(error)}
        revision_command = ["git", "-C", str(Path(__file__).resolve().parents[2]),
                            "rev-parse", "HEAD"]
        for name, command in (("revision", revision_command),
                              ("rust", ["rustc", "-Vv"]), ("zig", ["zig", "version"])):
            metadata[name] = command_output(command, args.output, name)
            if not metadata[name].get("cleanup_complete", True):
                raise RuntimeError(f"Metadata command still alive after cleanup: {name}")
        rng = random.Random(args.seed)
        sequence = 0
        for connections, payload in cells:
            first = rng.choice(["mox", "tokio"])
            for repetition in range(1, args.repetitions + 1):
                order = [first, "tokio" if first == "mox" else "mox"]
                if repetition % 2 == 0:
                    order.reverse()
                for implementation in order:
                    sequence += 1
                    record = trial(args, implementation, connections, payload,
                                   repetition, sequence, affinity)
                    records.append(record)
                    if not record["cleanup_complete"]:
                        raise RuntimeError("Cannot safely continue with a surviving process")
    except BaseException as error:
        series_error = f"{type(error).__name__}: {error}"
        if not isinstance(error, Exception):
            raise
    finally:
        metadata_path.write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")
        exit_code = save_summary(args, records, cells, series_error)
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
