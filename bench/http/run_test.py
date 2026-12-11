"""Deterministic gate tests use synthetic samples; they execute no performance traffic."""

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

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


if __name__ == "__main__":
    unittest.main()
