"""Deterministic gate tests use synthetic samples; they execute no performance traffic."""

import contextlib
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

SPEC = importlib.util.spec_from_file_location(
    "http_performance", Path(__file__).with_name("run.py")
)
RUNNER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(RUNNER)


def samples():
    return [
        {
            "framework": framework,
            "workload": workload,
            "connections": connections,
            "pipeline": pipeline,
            "round": repetition,
            "exit_code": 0,
            "errors": 0,
            "elapsed_seconds": 10.01,
            "requests": 12000,
            "requests_per_second": 1200 if framework == "mox" else 1000,
            "p50_ns": 100000,
            "p95_ns": 200000,
            "p99_ns": 300000,
        }
        for framework in RUNNER.FRAMEWORKS
        for workload in RUNNER.WORKLOADS
        for connections, pipeline in RUNNER.SCENARIOS
        for repetition in range(5)
    ]


class GateTests(unittest.TestCase):
    def check_gate(self, rows):
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.dict("os.environ", {"GITHUB_STEP_SUMMARY": ""}),
        ):
            passed = RUNNER.report(rows, Path(directory), 5)
            artifact = json.loads((Path(directory) / "gate.json").read_text())
            self.assertEqual(passed, artifact["passed"])
            self.assertEqual(len(artifact["comparisons"]), 24)
            return passed

    def test_diagnostic_run_cannot_pass_acceptance(self):
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.dict("os.environ", {"GITHUB_STEP_SUMMARY": ""}),
        ):
            destination = Path(directory)
            self.assertFalse(RUNNER.report(samples(), destination, 5, diagnostic=True))
            artifact = json.loads((destination / "gate.json").read_text())
            self.assertFalse(artifact["passed"])
            self.assertTrue(artifact["diagnostic"])
            self.assertIn("DIAGNOSTIC ONLY", (destination / "summary.md").read_text())

    def test_duplicating_a_round_cannot_replace_a_missing_round(self):
        rows = samples()
        rows[-1]["round"] = 3
        self.assertFalse(self.check_gate(rows))

    def test_consistent_lead_in_every_scenario_passes(self):
        self.assertTrue(self.check_gate(samples()))

    def test_one_losing_scenario_fails_even_if_others_win(self):
        rows = samples()
        for row in rows:
            if (
                row["framework"] == "mox"
                and row["workload"] == "echo"
                and row["pipeline"] == 16
            ):
                row["requests_per_second"] = 999
        self.assertFalse(self.check_gate(rows))

    def test_missing_failed_short_and_incorrect_samples_fail(self):
        for fault in ("missing", "errors", "exit_code", "elapsed_seconds", "requests"):
            with self.subTest(fault=fault):
                rows = samples()
                if fault == "missing":
                    rows.pop()
                else:
                    rows[-1][fault] = {
                        "errors": 1,
                        "exit_code": 1,
                        "elapsed_seconds": 9.9,
                        "requests": 0,
                    }[fault]
                self.assertFalse(self.check_gate(rows))

    def test_noise_cannot_be_hidden_by_one_large_win(self):
        rows = samples()
        rates = (800, 900, 1200, 1300, 5000)
        for row in rows:
            if row["framework"] == "mox":
                row["requests_per_second"] = rates[row["round"]]
        self.assertFalse(self.check_gate(rows))


class ServerReadinessTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.binary = (self.directory / "mox-bench-axum").resolve()
        self.process = Mock(pid=4321, returncode=0)
        self.process.poll.return_value = None
        self.process.wait.return_value = 0

    def state(self, *, executable=None, affinity=None, listeners=("123",), ring=False):
        descriptors = {"3": "socket:[123]"}
        if ring:
            descriptors["4"] = "anon_inode:[io_uring]"
        return {
            "pid": self.process.pid,
            "executable": executable or str(self.binary),
            "cpu_affinity": [0] if affinity is None else affinity,
            "descriptors": descriptors,
            "listener_inodes": list(listeners),
        }

    @contextlib.contextmanager
    def harness(self, states, marker="READY axum\n", listeners=None):
        snapshots = iter(states)
        last_state = states[-1]
        clock = iter(range(100))

        def start(*args, **kwargs):
            kwargs["stdout"].write(marker)
            kwargs["stdout"].flush()
            return self.process

        with (
            patch.object(RUNNER, "listener_inodes", return_value=set()) as listener_check,
            patch.object(
                RUNNER, "server_state", side_effect=lambda _: dict(next(snapshots, last_state))
            ) as state_check,
            patch.object(RUNNER.subprocess, "Popen", side_effect=start) as spawn,
            patch.object(RUNNER.socket, "create_connection") as connect,
            patch.object(RUNNER.os, "killpg", create=True) as kill,
            patch.object(RUNNER.signal, "SIGKILL", 9, create=True),
            patch.object(
                RUNNER,
                "listener_evidence",
                return_value={"listeners": [], "owners": [], "inspection_errors": []},
            ),
            patch.object(RUNNER.time, "sleep"),
            patch.object(RUNNER.time, "monotonic", side_effect=lambda: next(clock)),
        ):
            if listeners is not None:
                listener_check.side_effect = listeners
            yield spawn, connect, state_check, kill

    def test_waits_for_exec_affinity_and_own_listener_before_connecting(self):
        states = [
            self.state(executable="/usr/bin/taskset", affinity=[1, 3], listeners=()),
            self.state(listeners=()),
            self.state(),
        ]
        with self.harness(states) as (spawn, connect, snapshot, kill):
            with RUNNER.server(self.binary, "axum", 0, self.directory) as process:
                self.assertIs(process, self.process)
                self.assertEqual(snapshot.call_count, 3)
                connect.assert_called_once_with(("127.0.0.1", 8080), timeout=0.2)
                artifact = json.loads((self.directory / "server-state.json").read_text())
                self.assertEqual(artifact["executable"], str(self.binary))
                self.assertEqual(artifact["cpu_affinity"], [0])
                self.assertEqual(artifact["listener_inodes"], ["123"])
                self.assertTrue(artifact["ready_marker"])
            spawn.assert_called_once()
            kill.assert_called_once_with(self.process.pid, RUNNER.signal.SIGTERM)
            self.process.wait.assert_called_once_with(timeout=5)

    def test_existing_listener_fails_without_launch_or_connection(self):
        with self.harness([self.state()], listeners=[{"old"}]) as (spawn, connect, _, _):
            with self.assertRaisesRegex(RuntimeError, "before startup"):
                with RUNNER.server(self.binary, "axum", 0, self.directory):
                    self.fail("Stale server must not be accepted")
            spawn.assert_not_called()
            connect.assert_not_called()

    def test_new_unowned_listener_fails_without_connection_or_retry(self):
        with self.harness([self.state(listeners=("999",))]) as (spawn, connect, _, _):
            with self.assertRaisesRegex(RuntimeError, "not owned by new PID"):
                with RUNNER.server(self.binary, "axum", 0, self.directory):
                    self.fail("Foreign listener must not be accepted")
            spawn.assert_called_once()
            connect.assert_not_called()
            self.process.wait.assert_called_once_with(timeout=5)

    def test_executed_server_with_wrong_affinity_fails(self):
        with self.harness([self.state(affinity=[1, 3])]) as (spawn, connect, _, _):
            with self.assertRaisesRegex(RuntimeError, "incorrect CPU affinity"):
                with RUNNER.server(self.binary, "axum", 0, self.directory):
                    self.fail("Wrong affinity must not be accepted")
            spawn.assert_called_once()
            connect.assert_not_called()

    def test_marker_without_matching_executable_cannot_pass(self):
        state = self.state(executable="/usr/bin/taskset", listeners=())
        with self.harness([state]) as (spawn, connect, _, _):
            with self.assertRaisesRegex(RuntimeError, "startup timeout"):
                with RUNNER.server(self.binary, "axum", 0, self.directory):
                    self.fail("Wrapper must not be accepted")
            spawn.assert_called_once()
            connect.assert_not_called()

    def test_waits_for_marker_from_current_process_before_connecting(self):
        with self.harness([self.state()], marker="") as (_, connect, snapshot, _):
            def snapshot_with_marker(_):
                if snapshot.call_count == 2:
                    (self.directory / "server.log").write_text("READY axum\n")
                return self.state()

            snapshot.side_effect = snapshot_with_marker
            with RUNNER.server(self.binary, "axum", 0, self.directory):
                self.assertEqual(snapshot.call_count, 2)
                connect.assert_called_once()

    def test_readiness_connection_failure_fails_without_restarting(self):
        with self.harness([self.state()]) as (spawn, connect, _, _):
            connect.side_effect = ConnectionRefusedError("listener closed")
            with self.assertRaisesRegex(ConnectionRefusedError, "listener closed"):
                with RUNNER.server(self.binary, "axum", 0, self.directory):
                    self.fail("Failed readiness must not be accepted")
            spawn.assert_called_once()
            connect.assert_called_once()
            self.process.wait.assert_called_once_with(timeout=5)

    def test_owned_listener_without_expected_marker_cannot_pass(self):
        for marker in ("", "READY another-framework\n", "prefix READY axum\n"):
            with self.subTest(marker=marker), self.harness([self.state()], marker) as mocks:
                with self.assertRaisesRegex(RuntimeError, "startup timeout"):
                    with RUNNER.server(self.binary, "axum", 0, self.directory):
                        self.fail("Missing readiness marker must not be accepted")
                mocks[0].assert_called_once()
                mocks[1].assert_not_called()

    def test_fasthttp_requires_own_listener_without_a_log_marker(self):
        with self.harness([self.state()], marker="") as (_, connect, _, _):
            with RUNNER.server(self.binary, "fasthttp", 0, self.directory):
                connect.assert_called_once()

    def test_mox_requires_both_ready_marker_and_live_ring(self):
        for ring in (False, True):
            with self.subTest(ring=ring):
                state = self.state(ring=ring)
                with self.harness([state], "READY backend=uring\n") as mocks:
                    if ring:
                        with RUNNER.server(self.binary, "mox", 0, self.directory):
                            mocks[1].assert_called_once()
                    else:
                        with self.assertRaisesRegex(RuntimeError, "no live io_uring"):
                            with RUNNER.server(self.binary, "mox", 0, self.directory):
                                self.fail("MOX without live ring must not be accepted")
                        mocks[1].assert_not_called()

    def test_child_exit_is_reaped_without_connection_or_restart(self):
        self.process.poll.return_value = 1
        self.process.returncode = 1
        with self.harness([self.state()]) as (spawn, connect, _, kill):
            with self.assertRaisesRegex(RuntimeError, "exited: 1"):
                with RUNNER.server(self.binary, "axum", 0, self.directory):
                    self.fail("Exited child must not be accepted")
            spawn.assert_called_once()
            connect.assert_not_called()
            kill.assert_not_called()
            self.process.wait.assert_called_once_with(timeout=5)

    def test_shutdown_waits_for_kill_before_checking_listener_release(self):
        self.process.wait.side_effect = [RUNNER.subprocess.TimeoutExpired("server", 5), 0]
        with self.harness([self.state()]) as (_, _, _, kill):
            with RUNNER.server(self.binary, "axum", 0, self.directory):
                pass
            self.assertEqual(
                [call.args for call in kill.call_args_list],
                [
                    (self.process.pid, RUNNER.signal.SIGTERM),
                    (self.process.pid, RUNNER.signal.SIGKILL),
                ],
            )
            self.assertEqual(self.process.wait.call_count, 2)

    def test_listener_remaining_after_reap_fails_sample(self):
        with self.harness([self.state()], listeners=[set()] + [{"999"}] * 10):
            with self.assertRaisesRegex(RuntimeError, "remains after server exit"):
                with RUNNER.server(self.binary, "axum", 0, self.directory):
                    pass
            self.process.wait.assert_called_once_with(timeout=5)


class ServerCleanupTests(unittest.TestCase):
    @contextlib.contextmanager
    def harness(self, listeners):
        elapsed = [0.0]
        snapshots = iter(listeners)
        last = listeners[-1]
        process = Mock(pid=4321, returncode=0)
        process.poll.return_value = None
        process.wait.return_value = 0

        def sleep(seconds):
            self.assertGreater(seconds, 0)
            self.assertLessEqual(seconds, 0.05)
            elapsed[0] += seconds

        evidence = {
            "listeners": [
                {"protocol": "tcp", "local_address": "0100007F:1F90", "inode": "999"},
            ],
            "owners": [
                {
                    "pid": 7654,
                    "executable": "/bin/other",
                    "descriptors": {"3": "socket:[999]"},
                },
            ],
            "inspection_errors": [],
        }
        with (
            tempfile.TemporaryDirectory() as temporary,
            patch.object(RUNNER.time, "monotonic", side_effect=lambda: elapsed[0]),
            patch.object(RUNNER.time, "sleep", side_effect=sleep) as sleeper,
            patch.object(RUNNER.os, "killpg", create=True),
            patch.object(RUNNER, "listener_inodes", side_effect=lambda: next(snapshots, last)),
            patch.object(RUNNER, "listener_evidence", return_value=evidence) as inspect,
        ):
            yield process, Path(temporary), elapsed, sleeper, inspect

    def test_immediate_release_needs_no_wait_and_persists_timing(self):
        with self.harness([set()]) as (process, directory, elapsed, sleeper, inspect):
            cleanup = RUNNER.stop_server(process, directory)
            self.assertEqual(cleanup, json.loads((directory / "cleanup.json").read_text()))
            self.assertTrue(cleanup["released"])
            self.assertTrue(cleanup["reaped"])
            self.assertEqual(cleanup["listener_wait_seconds"], 0)
            self.assertEqual(cleanup["final_listener_inodes"], [])
            self.assertEqual(elapsed[0], 0)
            sleeper.assert_not_called()
            inspect.assert_not_called()

    def test_transient_listener_is_retried_after_reap_and_then_accepted(self):
        with self.harness([{"123"}, {"123"}, set()]) as mocks:
            process, directory, elapsed, _, inspect = mocks
            cleanup = RUNNER.stop_server(process, directory)
            process.wait.assert_called_once_with(timeout=5)
            self.assertTrue(cleanup["released"])
            self.assertEqual(cleanup["listener_checks"], 3)
            self.assertAlmostEqual(cleanup["listener_wait_seconds"], 0.1)
            self.assertAlmostEqual(elapsed[0], 0.1)
            inspect.assert_not_called()

    def test_persistent_listener_fails_at_bounded_deadline_and_persists_owner_evidence(self):
        with self.harness([{"999"}]) as mocks:
            process, directory, elapsed, _, inspect = mocks
            with self.assertRaisesRegex(RuntimeError, "remains after server exit.*7654"):
                RUNNER.stop_server(process, directory)
            cleanup = json.loads((directory / "cleanup.json").read_text())
            self.assertFalse(cleanup["released"])
            self.assertTrue(cleanup["reaped"])
            self.assertEqual(cleanup["final_listener_inodes"], ["999"])
            self.assertEqual(cleanup["evidence"], inspect.return_value)
            self.assertEqual(cleanup["elapsed_seconds"], 3)
            self.assertEqual(cleanup["listener_wait_seconds"], 3)
            self.assertEqual(elapsed[0], 3)
            inspect.assert_called_once_with()

    def test_listener_without_process_fd_still_fails(self):
        with self.harness([{"999"}]) as (process, directory, _, _, inspect):
            inspect.return_value["owners"] = []
            with self.assertRaisesRegex(RuntimeError, "remains after server exit"):
                RUNNER.stop_server(process, directory)
            cleanup = json.loads((directory / "cleanup.json").read_text())
            self.assertFalse(cleanup["released"])
            self.assertEqual(cleanup["evidence"]["owners"], [])
            self.assertEqual(cleanup["evidence"]["listeners"][0]["inode"], "999")

    def test_reap_failure_persists_cleanup_error(self):
        with self.harness([set()]) as (process, directory, _, _, _):
            process.wait.side_effect = OSError("cannot reap child")
            with self.assertRaisesRegex(OSError, "cannot reap child"):
                RUNNER.stop_server(process, directory)
            cleanup = json.loads((directory / "cleanup.json").read_text())
            self.assertFalse(cleanup["reaped"])
            self.assertFalse(cleanup["released"])
            self.assertIn("cannot reap child", cleanup["error"])


class ProcStateTests(unittest.TestCase):
    def test_listener_table_checks_ipv4_ipv6_and_ignores_nonlisteners(self):
        header = "sl local_address rem_address st tx_queue rx_queue tr retrnsmt uid inode\n"
        rows = {
            "/proc/net/tcp": header
            + "0: 0100007F:1F90 0:0 0A 0:0 00:0 0 1000 0 123\n"
            + "1: 0100007F:1F90 0:0 01 0:0 00:0 0 1000 0 456\n"
            + "2: 0100007F:1F91 0:0 0A 0:0 00:0 0 1000 0 789\n",
            "/proc/net/tcp6": header
            + "0: 00000000000000000000000000000000:1F90 0:0 0A 0:0 00:0 0 1000 0 999\n",
        }
        with (
            patch.object(Path, "exists", return_value=True),
            patch.object(
                Path,
                "read_text",
                autospec=True,
                side_effect=lambda path: rows[path.as_posix()],
            ),
        ):
            self.assertEqual(RUNNER.listener_inodes(), {"123", "999"})
            self.assertEqual(
                RUNNER.listener_records(),
                [
                    {
                        "protocol": "tcp",
                        "local_address": "0100007F:1F90",
                        "inode": "123",
                        "uid": 1000,
                    },
                    {
                        "protocol": "tcp6",
                        "local_address": "00000000000000000000000000000000:1F90",
                        "inode": "999",
                        "uid": 1000,
                    },
                ],
            )

    def test_timeout_evidence_retains_listener_address_and_matching_owner_only(self):
        listener = {
            "protocol": "tcp6",
            "local_address": "00000000000000000000000000000000:1F90",
            "inode": "999",
            "uid": 1000,
        }
        entries = {
            "/proc": ["/proc/123", "/proc/456", "/proc/net", "/proc/789"],
            "/proc/123/fd": ["/proc/123/fd/3", "/proc/123/fd/4"],
            "/proc/456/fd": ["/proc/456/fd/3"],
            "/proc/789/fd": ["/proc/789/fd/8"],
        }
        links = {
            "/proc/123/fd/3": "socket:[999]",
            "/proc/123/fd/4": "anon_inode:[io_uring]",
            "/proc/123/exe": "/opt/server",
            "/proc/456/fd/3": "socket:[111]",
        }

        def readlink(path):
            if path.as_posix() == "/proc/789/fd/8":
                raise FileNotFoundError("descriptor closed")
            return links[path.as_posix()]

        with (
            patch.object(RUNNER, "listener_records", return_value=[listener]),
            patch.object(
                Path,
                "iterdir",
                autospec=True,
                side_effect=lambda path: iter(map(Path, entries[path.as_posix()])),
            ),
            patch.object(RUNNER.os, "readlink", side_effect=readlink),
        ):
            evidence = RUNNER.listener_evidence()
        self.assertEqual(evidence["listeners"], [listener])
        self.assertEqual(
            evidence["owners"],
            [{"pid": 123, "executable": "/opt/server", "descriptors": {"3": "socket:[999]"}}],
        )
        self.assertEqual(evidence["inspection_errors"], [])

    def test_owner_discovery_preserves_permission_errors_and_exited_process_races(self):
        listener = {"protocol": "tcp", "local_address": "0100007F:1F90", "inode": "999"}

        def entries(path):
            name = path.as_posix()
            if name == "/proc":
                return iter(map(Path, ["/proc/123", "/proc/456", "/proc/789"]))
            if name == "/proc/123/fd":
                raise FileNotFoundError("process exited")
            if name == "/proc/456/fd":
                raise PermissionError("access denied")
            return iter([Path("/proc/789/fd/3")])

        def readlink(path):
            if path.name == "exe":
                raise FileNotFoundError("executable exited")
            return "socket:[999]"

        with (
            patch.object(RUNNER, "listener_records", return_value=[listener]),
            patch.object(Path, "iterdir", autospec=True, side_effect=entries),
            patch.object(RUNNER.os, "readlink", side_effect=readlink),
        ):
            evidence = RUNNER.listener_evidence()
        self.assertEqual(evidence["listeners"], [listener])
        self.assertEqual(evidence["owners"][0]["pid"], 789)
        self.assertIsNone(evidence["owners"][0]["executable"])
        self.assertIn("executable exited", evidence["owners"][0]["executable_error"])
        self.assertEqual(len(evidence["inspection_errors"]), 1)
        self.assertIn("access denied", evidence["inspection_errors"][0]["error"])

    def test_unreadable_process_table_does_not_discard_listener_evidence(self):
        listener = {"protocol": "tcp", "local_address": "0100007F:1F90", "inode": "999"}
        with (
            patch.object(RUNNER, "listener_records", return_value=[listener]),
            patch.object(Path, "iterdir", side_effect=PermissionError("proc denied")),
        ):
            evidence = RUNNER.listener_evidence()
        self.assertEqual(evidence["listeners"], [listener])
        self.assertEqual(evidence["owners"], [])
        self.assertEqual(evidence["inspection_errors"][0]["path"], "/proc")
        self.assertIn("proc denied", evidence["inspection_errors"][0]["error"])

    def test_listener_is_snapshotted_before_process_descriptors(self):
        events = []
        descriptor = Path("/proc/4321/fd/3")

        def listeners():
            events.append("listeners")
            return {"123"}

        def descriptors(_):
            events.append("descriptors")
            return iter([descriptor])

        with (
            patch.object(RUNNER, "listener_inodes", side_effect=listeners),
            patch.object(Path, "iterdir", autospec=True, side_effect=descriptors),
            patch.object(RUNNER.os, "readlink", side_effect=["socket:[123]", "/bin/server"]),
            patch.object(RUNNER.os, "sched_getaffinity", return_value={0}, create=True),
        ):
            state = RUNNER.server_state(4321)
        self.assertEqual(events, ["listeners", "descriptors"])
        self.assertEqual(state["executable"], "/bin/server")
        self.assertTrue(RUNNER.owns_listeners(state))


if __name__ == "__main__":
    unittest.main()
