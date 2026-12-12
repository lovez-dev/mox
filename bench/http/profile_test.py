"""Deterministic profiling checks; no server, perf session or timed traffic runs."""

import contextlib
import importlib.util
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

SPEC = importlib.util.spec_from_file_location(
    "http_cpu_profile", Path(__file__).with_name("profile.py")
)
PROFILE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PROFILE)


def valid_load(seconds=10):
    return {"exit_code": 0, "errors": 0, "requests": 1000, "elapsed_seconds": seconds}


class ProfileTests(unittest.TestCase):
    def test_rejects_execution_outside_actions_before_starting_traffic(self):
        with (
            patch.dict(os.environ, {}, clear=True),
            patch("sys.argv", ["profile.py"]),
            patch.object(PROFILE, "collect") as collect,
            self.assertRaises(SystemExit) as failure,
        ):
            PROFILE.main()
        self.assertEqual(failure.exception.code, 2)
        collect.assert_not_called()

    def test_failed_setup_produces_explicit_diagnostic_artifact(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            with (
                patch.dict(os.environ, {
                    "GITHUB_ACTIONS": "true", "GITHUB_RUN_ID": "123",
                    "PROFILE_SETUP_OUTCOME": "failure",
                }, clear=True),
                patch("sys.argv", ["profile.py", "--output", temporary]),
                patch.object(PROFILE, "collect") as collect,
            ):
                self.assertEqual(PROFILE.main(), 1)
            result = json.loads((directory / "profile.json").read_text())
            self.assertFalse(result["success"])
            self.assertFalse(result["acceptance_sample"])
            self.assertIn("setup failed", result["error"])
            self.assertIn("FAIL", (directory / "summary.md").read_text())
            collect.assert_not_called()

    def test_summary_records_selected_connection_count(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            result = {"success": True, "connections": 1}
            with patch.dict(os.environ, {}, clear=True):
                PROFILE.write_summary(directory, result)
            self.assertIn("1 connections / pipeline 1", (directory / "summary.md").read_text())
            self.assertEqual(json.loads((directory / "profile.json").read_text())["connections"], 1)

    def test_discovers_package_perf_when_kernel_wrapper_is_unusable(self):
        results = [
            {"exit_code": 255, "stderr": "perf not found for this kernel"},
            {"exit_code": 0, "stdout": "perf version 6.8"},
        ]
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            with (
                patch.object(PROFILE.shutil, "which", return_value="/usr/bin/perf"),
                patch.object(Path, "glob", return_value=[Path("/usr/lib/linux-tools/6.8/perf")]),
                patch.object(PROFILE.benchmark, "command", side_effect=results) as command,
            ):
                self.assertEqual(
                    PROFILE.select_perf(directory), str(Path("/usr/lib/linux-tools/6.8/perf"))
                )
            self.assertEqual(command.call_count, 2)
            self.assertEqual(len(json.loads((directory / "perf-discovery.json").read_text())), 2)

    def test_load_requires_complete_duration_and_response_validation(self):
        PROFILE.require_valid_load(valid_load(), 10)
        for invalid in (
            {"exit_code": 1}, {"errors": 1}, {"requests": 0}, {"elapsed_seconds": 9.99},
        ):
            with self.subTest(invalid=invalid), self.assertRaises(RuntimeError):
                PROFILE.require_valid_load({**valid_load(), **invalid}, 10)

    def test_rejects_foreign_listener_wrong_affinity_and_missing_uring(self):
        binary = Path("/bin/mox").resolve()
        state = {
            "executable": str(binary), "cpu_affinity": [2],
            "listener_inodes": ["123"],
            "descriptors": {"3": "socket:[123]", "4": "anon_inode:[io_uring]"},
        }
        with patch.object(PROFILE.benchmark, "server_state", return_value=state):
            self.assertEqual(PROFILE.verify_target(123, binary, 2), state)
        for changed in (
            {"executable": "/bin/other"}, {"cpu_affinity": [3]},
            {"descriptors": {"3": "socket:[999]", "4": "anon_inode:[io_uring]"}},
            {"descriptors": {"3": "socket:[123]"}},
        ):
            with (
                self.subTest(changed=changed),
                patch.object(PROFILE.benchmark, "server_state", return_value={**state, **changed}),
                self.assertRaises(RuntimeError),
            ):
                PROFILE.verify_target(123, binary, 2)

    def test_requires_acknowledged_recorder_before_traffic(self):
        process = Mock()
        process.poll.return_value = None
        with (
            patch.object(PROFILE.os, "write") as write,
            patch.object(PROFILE.select, "select", return_value=([], [], [])),
            patch.object(PROFILE.os, "read") as read,
            self.assertRaisesRegex(RuntimeError, "did not acknowledge"),
        ):
            PROFILE.control_recording(process, 10, 11, "enable")
        write.assert_called_once_with(10, b"enable\n")
        read.assert_not_called()

    def test_accepts_newline_and_nul_terminated_fragmented_ack_frames(self):
        for frames in (b"ack\nack\n", b"ack\n\0ack\n\0"):
            with self.subTest(frames=frames):
                control_read, control_write = os.pipe()
                ack_read, ack_write = os.pipe()
                process = Mock()
                process.poll.return_value = None
                try:
                    os.write(ack_write, frames)
                    with patch.object(
                        PROFILE.select, "select", return_value=([ack_read], [], [])
                    ):
                        first = PROFILE.control_recording(
                            process, control_write, ack_read, "enable"
                        )
                        second = PROFILE.control_recording(
                            process, control_write, ack_read, "disable"
                        )
                    self.assertEqual(first, b"ack\n")
                    self.assertEqual(second, b"\0ack\n" if b"\0" in frames else b"ack\n")
                    self.assertEqual(os.read(control_read, 64), b"enable\ndisable\n")
                finally:
                    for descriptor in (control_read, control_write, ack_read, ack_write):
                        os.close(descriptor)

    def test_rejects_malformed_eof_and_incomplete_acknowledgements(self):
        for chunks in ((b"a", b"c", b"k", b""), (b"a", b"c", b"k", b"!"), (b"",)):
            with self.subTest(chunks=chunks):
                process = Mock()
                process.poll.return_value = None
                with (
                    patch.object(PROFILE.os, "write"),
                    patch.object(PROFILE.select, "select", return_value=([11], [], [])),
                    patch.object(PROFILE.os, "read", side_effect=chunks),
                    self.assertRaisesRegex(RuntimeError, "did not acknowledge"),
                ):
                    PROFILE.control_recording(process, 10, 11, "enable")

    def test_partial_acknowledgement_uses_a_single_deadline(self):
        process = Mock()
        process.poll.return_value = None
        with (
            patch.object(PROFILE.os, "write"),
            patch.object(PROFILE.time, "monotonic", side_effect=[0, 0, 0, 4, 4, 5]),
            patch.object(PROFILE.select, "select", return_value=([11], [], [])) as select_ack,
            patch.object(PROFILE.os, "read", side_effect=[b"a", b"c"]),
            self.assertRaisesRegex(RuntimeError, "did not acknowledge"),
        ):
            PROFILE.control_recording(process, 10, 11, "enable")
        self.assertEqual([call.args[-1] for call in select_ack.call_args_list], [5, 1])

    def test_exited_recorder_cannot_acknowledge_enable(self):
        process = Mock(returncode=1)
        process.poll.return_value = 1
        with (
            patch.object(PROFILE.os, "write") as write,
            self.assertRaisesRegex(RuntimeError, "perf exited before enable"),
        ):
            PROFILE.control_recording(process, 10, 11, "enable")
        write.assert_not_called()

    def test_failed_response_validation_stops_recorder_and_releases_server(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            server_context = Mock()
            server_context.__enter__ = Mock(return_value=Mock(pid=4321))
            server_context.__exit__ = Mock(return_value=False)
            recorder = Mock(returncode=None)
            recorder.poll.return_value = None
            recorder.wait.return_value = 0
            with (
                patch.object(PROFILE.benchmark, "cpu_layout", return_value=(2, [3], [])),
                patch.object(PROFILE.os, "sched_setaffinity", create=True),
                patch.object(PROFILE.benchmark, "server", return_value=server_context),
                patch.object(PROFILE.benchmark, "load", side_effect=[
                    valid_load(2), {**valid_load(), "errors": 1},
                ]) as load,
                patch.object(PROFILE, "verify_target", return_value={}),
                patch.object(PROFILE.subprocess, "Popen", return_value=recorder),
                patch.object(PROFILE, "control_recording", return_value=b"ack\n"),
                self.assertRaisesRegex(RuntimeError, "response/duration validation"),
            ):
                PROFILE.collect("perf", Path("mox"), Path("loadgen"), directory, {"connections": 1})
            self.assertEqual(
                [(call.args[4], call.args[5], call.args[6], call.args[7]) for call in load.call_args_list],
                [("plain", 1, 1, 2), ("plain", 1, 1, 10)],
            )
            recorder.send_signal.assert_called_once()
            recorder.wait.assert_called_once_with(timeout=10)
            server_context.__exit__.assert_called_once()
            measured = json.loads((directory / "profile-load.json").read_text())
            self.assertEqual(measured["errors"], 1)

    def test_control_pipes_remain_open_until_recorder_is_reaped_on_every_exit_path(self):
        for outcome in ("success", "handshake", "traffic", "flush_timeout", "spawn"):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                descriptors = []
                pipe = os.pipe
                events = []
                recorder = Mock(returncode=None)
                recorder.poll.return_value = None

                def open_pipe():
                    pair = pipe()
                    descriptors.extend(pair)
                    return pair

                def acknowledge(process, control_fd, ack_fd, action):
                    events.append(action)
                    if outcome == "handshake":
                        raise RuntimeError("perf did not acknowledge enable")
                    return b"ack\n"

                def traffic(*args):
                    stage = args[3]
                    events.append(stage)
                    if stage == "warmup":
                        return valid_load(2)
                    return {**valid_load(), "errors": int(outcome == "traffic")}

                def reap(timeout):
                    # A closed control descriptor could send POLLHUP before perf flushes.
                    for descriptor in descriptors:
                        os.fstat(descriptor)
                    events.append("reap")
                    if outcome == "flush_timeout" and timeout == 10:
                        raise PROFILE.subprocess.TimeoutExpired("perf", timeout)
                    return 0

                recorder.wait.side_effect = reap
                with (
                    patch.object(PROFILE.benchmark, "cpu_layout", return_value=(2, [3], [])),
                    patch.object(PROFILE.os, "sched_setaffinity", create=True),
                    patch.object(PROFILE.os, "pipe", side_effect=open_pipe),
                    patch.object(
                        PROFILE.benchmark, "server",
                        return_value=contextlib.nullcontext(Mock(pid=4321)),
                    ),
                    patch.object(PROFILE.benchmark, "load", side_effect=traffic),
                    patch.object(PROFILE, "verify_target", return_value={}),
                    patch.object(PROFILE, "control_recording", side_effect=acknowledge),
                    patch.object(
                        PROFILE.subprocess, "Popen", return_value=recorder,
                        side_effect=OSError("spawn failed") if outcome == "spawn" else None,
                    ),
                    patch.object(PROFILE.benchmark, "command", return_value={
                        "exit_code": 0, "stdout": "# Samples: 12 of event 'cpu-clock'\n",
                        "stderr": "", "command": ["perf", "report"],
                    }),
                ):
                    if outcome == "success":
                        result = {}
                        PROFILE.collect("perf", Path("mox"), Path("loadgen"), directory, result)
                        self.assertEqual(
                            events, ["warmup", "enable", "profile-load", "disable", "reap"]
                        )
                        self.assertEqual(result["control_acknowledgements"], {
                            "enable": "61636b0a", "disable": "61636b0a",
                        })
                    else:
                        with self.assertRaises((RuntimeError, OSError)):
                            PROFILE.collect("perf", Path("mox"), Path("loadgen"), directory, {})
                    if outcome in ("handshake", "spawn"):
                        self.assertNotIn("profile-load", events)
                    if outcome == "flush_timeout":
                        recorder.kill.assert_called_once()
                    for descriptor in descriptors:
                        with self.assertRaises(OSError):
                            os.fstat(descriptor)

    def test_profile_attaches_only_to_verified_pid_and_keeps_samples_separate(self):
        for report_text, succeeds in (("# Samples: 1K of event 'cpu-clock'\n", True),
                                      ("# Samples: 0 of event 'cpu-clock'\n", False)):
            with self.subTest(report_text=report_text), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                server = Mock(pid=4321)
                recorder = Mock(returncode=None)
                recorder.poll.return_value = None
                recorder.wait.return_value = 0
                result = {}
                with (
                    patch.object(PROFILE.benchmark, "cpu_layout", return_value=(2, [3], [])),
                    patch.object(PROFILE.os, "sched_setaffinity", create=True),
                    patch.object(
                        PROFILE.benchmark, "server", return_value=contextlib.nullcontext(server)
                    ),
                    patch.object(
                        PROFILE.benchmark, "load", side_effect=[valid_load(2), valid_load()]
                    ) as load,
                    patch.object(PROFILE, "verify_target", return_value={}) as verify,
                    patch.object(PROFILE.subprocess, "Popen", return_value=recorder) as popen,
                    patch.object(PROFILE, "control_recording", return_value=b"ack\n") as control,
                    patch.object(PROFILE.benchmark, "command", return_value={
                        "exit_code": 0, "stdout": report_text, "stderr": "",
                        "command": ["perf", "report"],
                    }),
                ):
                    if succeeds:
                        PROFILE.collect("perf", Path("mox"), Path("loadgen"), directory, result)
                    else:
                        with self.assertRaisesRegex(RuntimeError, "no samples"):
                            PROFILE.collect("perf", Path("mox"), Path("loadgen"), directory, result)
                record_args = popen.call_args.args[0]
                self.assertEqual(record_args[record_args.index("-p") + 1], "4321")
                self.assertIn("--delay=-1", record_args)
                self.assertEqual(control.call_args_list[0].args[-1], "enable")
                self.assertEqual(control.call_args_list[1].args[-1], "disable")
                self.assertEqual(verify.call_count, 2)
                self.assertEqual(load.call_args_list[1].args[4:], ("plain", 64, 1, 10))
                recorder.send_signal.assert_called_once()
                self.assertTrue((directory / "perf-report.txt").exists())
                self.assertFalse((directory / "samples.jsonl").exists())
                self.assertFalse((directory / "gate.json").exists())


@contextlib.contextmanager
def mocked_collection(directory, recorder, report, *, load=None, acknowledge=None):
    """Replace external processes and traffic while retaining collection validation."""
    with (
        patch.object(PROFILE.benchmark, "cpu_layout", return_value=(2, [3], [])),
        patch.object(PROFILE.os, "sched_setaffinity", create=True),
        patch.object(
            PROFILE.benchmark, "server",
            return_value=contextlib.nullcontext(Mock(pid=4321)),
        ),
        patch.object(
            PROFILE.benchmark, "load", side_effect=[valid_load(2), load or valid_load()]
        ),
        patch.object(PROFILE, "verify_target", return_value={}),
        patch.object(PROFILE.subprocess, "Popen", return_value=recorder),
        patch.object(
            PROFILE, "control_recording", return_value=b"ack\n", side_effect=acknowledge
        ),
        patch.object(PROFILE.benchmark, "command", return_value=report) as command,
    ):
        yield command


class RecorderExitTests(unittest.TestCase):
    def test_exit_status_and_parseable_nonempty_report_are_both_required(self):
        valid_report = "# Samples: 1,990 of event 'cpu-clock'\n"
        cases = [
            ("clean", 0, True, None, 0, valid_report, None),
            ("clean_without_signal", 0, False, None, 0, valid_report, None),
            ("exit_during_send", -PROFILE.signal.SIGINT, True, None, 0, valid_report, "record"),
            ("intentional_sigint", -PROFILE.signal.SIGINT, True, None, 0, valid_report, None),
            ("scaled_samples", -PROFILE.signal.SIGINT, True, None, 0,
             "# Samples: 1.99K of event 'cpu-clock'\n", None),
            ("foreign_sigint", -PROFILE.signal.SIGINT, False, None, 0, valid_report, "record"),
            ("lost_signal_race", -PROFILE.signal.SIGINT, True, ProcessLookupError(),
             0, valid_report, "record"),
            ("other_signal", -PROFILE.signal.SIGTERM, True, None, 0, valid_report, "record"),
            ("nonzero", 1, True, None, 0, valid_report, "record"),
            ("shell_sigint", 130, True, None, 0, valid_report, "record"),
            ("report_failed", -PROFILE.signal.SIGINT, True, None, 1, valid_report, "report"),
            ("report_empty", -PROFILE.signal.SIGINT, True, None, 0, "", "report"),
            ("no_samples", -PROFILE.signal.SIGINT, True, None, 0,
             "# Samples: 0 of event 'cpu-clock'\n", "report"),
            ("malformed_count", -PROFILE.signal.SIGINT, True, None, 0,
             "# Samples: 1..9 of event 'cpu-clock'\n", "report"),
            ("malformed_grouping", -PROFILE.signal.SIGINT, True, None, 0,
             "# Samples: 1,99 of event 'cpu-clock'\n", "report"),
            ("malformed_suffix", -PROFILE.signal.SIGINT, True, None, 0,
             "# Samples: 1990garbage\n", "report"),
        ]
        for name, status, live, signal_error, report_status, report_text, failure in cases:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                recorder = Mock(returncode=None)
                recorder.poll.return_value = None if live else status
                recorder.send_signal.side_effect = signal_error
                if name == "exit_during_send":
                    def exit_during_send(_):
                        recorder.returncode = status

                    recorder.send_signal.side_effect = exit_during_send
                recorder.wait.return_value = status
                report = {
                    "exit_code": report_status, "stdout": report_text, "stderr": "",
                    "command": ["perf", "report"],
                }
                result = {}
                with mocked_collection(directory, recorder, report) as command:
                    if failure:
                        with self.assertRaisesRegex(RuntimeError, f"perf {failure} failed"):
                            PROFILE.collect("perf", Path("mox"), Path("loadgen"), directory, result)
                    else:
                        PROFILE.collect("perf", Path("mox"), Path("loadgen"), directory, result)
                self.assertEqual(result["record_exit_code"], status)
                self.assertEqual(
                    result["record_sigint_sent"],
                    live and signal_error is None and name != "exit_during_send",
                )
                if live:
                    recorder.send_signal.assert_called_once_with(PROFILE.signal.SIGINT)
                else:
                    recorder.send_signal.assert_not_called()
                if failure == "record":
                    command.assert_not_called()
                else:
                    command.assert_called_once()
                    self.assertEqual((directory / "perf-report.txt").read_text(), report_text)

    def test_sigint_does_not_mask_invalid_traffic_disable_failure_or_flush_timeout(self):
        for stage in ("traffic", "disable", "timeout"):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory() as temporary:
                recorder = Mock(returncode=None)
                recorder.poll.return_value = None
                recorder.wait.return_value = -PROFILE.signal.SIGINT
                if stage == "timeout":
                    recorder.wait.side_effect = [
                        PROFILE.subprocess.TimeoutExpired("perf", 10), -9,
                    ]

                def acknowledge(process, control_fd, ack_fd, action):
                    if stage == "disable" and action == "disable":
                        raise RuntimeError("perf did not acknowledge disable")
                    return b"ack\n"

                load = {**valid_load(), "errors": int(stage == "traffic")}
                expected_error = {
                    "traffic": "response/duration validation",
                    "disable": "did not acknowledge disable",
                    "timeout": "failed to flush",
                }[stage]
                with (
                    mocked_collection(
                        Path(temporary), recorder, {}, load=load, acknowledge=acknowledge
                    ) as command,
                    self.assertRaisesRegex(RuntimeError, expected_error),
                ):
                    PROFILE.collect("perf", Path("mox"), Path("loadgen"), Path(temporary), {})
                recorder.send_signal.assert_called_once_with(PROFILE.signal.SIGINT)
                command.assert_not_called()
                if stage == "timeout":
                    recorder.kill.assert_called_once()
                    self.assertEqual(
                        recorder.wait.call_args_list, [call(timeout=10), call(timeout=5)]
                    )


if __name__ == "__main__":
    unittest.main()
