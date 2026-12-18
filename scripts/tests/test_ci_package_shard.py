#!/usr/bin/env python3
"""The package shard runner bounds every package and reports every package (CL-154).

These tests run the real `scripts/ci/run_package_shard.py` against the real
package graph with a fake `swift` first on `PATH`. The fake records its pid and
process group, and, for the packages named in `FAKE_SWIFT_HANG`, prints one line,
spawns a child and then goes silent, which is the shape that once blocked the
runner's `for line in process.stdout` loop forever. Every runner process is
started in its own session and bounded with a wall-clock timeout here, so a
runner without the per-package bound fails these tests instead of hanging them.
"""

from __future__ import annotations

import json
import math
import os
import re
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
import unittest.mock
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / "scripts/ci/run_package_shard.py"
WORKFLOW_PATH = ROOT / ".github/workflows/pr-v2.yml"
sys.path.insert(0, str(ROOT / "scripts/ci"))

import plan as ci_plan  # noqa: E402
import run_package_shard  # noqa: E402


FAKE_SWIFT = """#!/bin/bash
# Fake `swift test --package-path <root>/Packages/<name> ...` for the shard runner tests.
package="$(basename "$3")"
if [[ "$1" == build ]]; then
  case "$FAKE_SWIFT_BUILD_MODE" in
    slow) sleep 3 ;;
    hang) sleep 300 ;;
  esac
  printf '%s\\n' built > "$FAKE_SWIFT_STATE_DIR/$package.built"
  exit 0
fi
if [[ -n "$FAKE_SWIFT_BUILD_MODE" ]]; then
  [[ -f "$FAKE_SWIFT_STATE_DIR/$package.built" && " $* " == *" --skip-build "* ]] || exit 67
fi
printf '%s %s\\n' "$$" "$(ps -o pgid= -p $$ | tr -d ' ')" > "$FAKE_SWIFT_STATE_DIR/$package.leader"
case " $FAKE_SWIFT_IGNORE_TERM " in
  *" $package "*) trap '' TERM ;;
esac
case " $FAKE_SWIFT_HANG " in
  *" $package "*)
    echo "fake swift: $package building"
    sleep 300 &
    printf '%s\\n' "$!" > "$FAKE_SWIFT_STATE_DIR/$package.child"
    sleep 300
    ;;
esac
echo "Test run with 3 tests passed"
exit 0
"""

# A runner that never returns is a failure of these tests, not a hang of the suite.
RUNNER_WALL_CLOCK_SECONDS = 90
# The documented test/demo override of every package's bound (see the runner's docstring).
BOUND_OVERRIDE_ENV = "CF_SHARD_PACKAGE_BOUND_SECONDS"
# Invariant 4 (docs/ios/CI_PERFORMANCE_AND_OPTIMIZATION.md §6): the package job's
# shard budget, and the minutes of the 60-minute job it leaves for the other steps.
SHARD_BUDGET_SECONDS = 2700
JOB_TIMEOUT_MINUTES = 60
OTHER_STEPS_SECONDS = 15 * 60
# Records the runner's argv, one argument per line, instead of running packages.
FAKE_PYTHON = """#!/bin/bash
printf '%s\\n' "$@" > "$FAKE_PYTHON_ARGV"
"""


class ShardRun:
    """One bounded run of the real runner with the fake swift on PATH."""

    def __init__(self, directory: Path) -> None:
        self.directory = directory
        self.bin = directory / "bin"
        self.state = directory / "state"
        self.bin.mkdir()
        self.state.mkdir()
        swift = self.bin / "swift"
        swift.write_text(FAKE_SWIFT, encoding="utf-8")
        swift.chmod(0o755)
        self.metrics_path = directory / "metrics.json"
        self.summary_path = directory / "summary.md"
        self.logs = directory / "logs"
        self.runner_pgid: int | None = None

    def start(
        self,
        packages: list[str],
        hang: list[str],
        bound_override: str | None = "2",
        extra_arguments: list[str] | None = None,
        ignore_term: list[str] | None = None,
    ) -> subprocess.Popen[str]:
        env = os.environ.copy()
        env["PATH"] = f"{self.bin}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_SWIFT_STATE_DIR"] = str(self.state)
        env["FAKE_SWIFT_HANG"] = " ".join(hang)
        env["FAKE_SWIFT_IGNORE_TERM"] = " ".join(ignore_term or [])
        env["GITHUB_STEP_SUMMARY"] = str(self.summary_path)
        env.pop(BOUND_OVERRIDE_ENV, None)
        if bound_override is not None:
            env[BOUND_OVERRIDE_ENV] = bound_override
        command = [
            sys.executable,
            str(RUNNER),
            "--packages-json",
            json.dumps(packages),
            "--scratch-path",
            str(self.directory / "spm"),
            "--logs-dir",
            str(self.logs),
            "--metrics-output",
            str(self.metrics_path),
            "--shard",
            "test",
            *(extra_arguments or []),
        ]
        process = subprocess.Popen(
            command,
            cwd=ROOT,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        self.runner_pgid = process.pid
        return process

    def run(
        self,
        packages: list[str],
        hang: list[str],
        bound_override: str | None = "2",
        extra_arguments: list[str] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        process = self.start(packages, hang, bound_override, extra_arguments)
        try:
            stdout, stderr = process.communicate(timeout=RUNNER_WALL_CLOCK_SECONDS)
        except subprocess.TimeoutExpired:
            self.cleanup()
            process.communicate()
            raise AssertionError(
                f"the runner did not return within {RUNNER_WALL_CLOCK_SECONDS}s: "
                "a hung package was not bounded"
            )
        return subprocess.CompletedProcess(process.args, process.returncode, stdout, stderr)

    def recorded(self, package: str, kind: str) -> list[int]:
        path = self.state / f"{package}.{kind}"
        if not path.exists():
            return []
        return [int(value) for value in path.read_text(encoding="utf-8").split()]

    def survivors(self, packages: list[str], settle_seconds: float = 5.0) -> list[str]:
        """Every recorded fake process or group that is still alive after a settle."""
        deadline = time.monotonic() + settle_seconds
        while True:
            alive = []
            for package in packages:
                leader = self.recorded(package, "leader")
                if leader:
                    pid, pgid = leader
                    if pgid == os.getpgrp():
                        alive.append(f"{package}: fake ran in the test's own process group {pgid}")
                    elif _group_alive(pgid):
                        alive.append(f"{package}: process group {pgid} still has members")
                    if _pid_alive(pid):
                        alive.append(f"{package}: leader {pid} alive")
                for child in self.recorded(package, "child"):
                    if _pid_alive(child):
                        alive.append(f"{package}: child {child} alive")
            if not alive or time.monotonic() >= deadline:
                return alive
            time.sleep(0.1)

    def cleanup(self) -> None:
        own_group = os.getpgrp()
        groups = {self.runner_pgid} if self.runner_pgid else set()
        pids: set[int] = set()
        for path in self.state.glob("*.leader"):
            pid, pgid = (int(value) for value in path.read_text(encoding="utf-8").split())
            groups.add(pgid)
            pids.add(pid)
        for path in self.state.glob("*.child"):
            pids.update(int(value) for value in path.read_text(encoding="utf-8").split())
        for group in groups - {own_group}:
            try:
                os.killpg(group, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        for pid in pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass

    def metrics(self) -> dict[str, object]:
        return json.loads(self.metrics_path.read_text(encoding="utf-8"))


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _group_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


class ShardRunnerBoundTests(unittest.TestCase):
    def setUp(self) -> None:
        self._directory = tempfile.TemporaryDirectory()
        self.shard = ShardRun(Path(self._directory.name))
        self.addCleanup(self._directory.cleanup)
        self.addCleanup(self.shard.cleanup)

    def results_by_package(self) -> dict[str, dict[str, object]]:
        return {str(result["package"]): result for result in self.shard.metrics()["results"]}

    def test_a_slow_cold_build_does_not_spend_the_test_bound(self) -> None:
        with unittest.mock.patch.dict(os.environ, {"FAKE_SWIFT_BUILD_MODE": "slow"}):
            run = self.shard.run(["Networking"], hang=[])
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        result = self.results_by_package()["Networking"]
        self.assertEqual(result["phase"], "test")
        self.assertEqual(result["bound_seconds"], 2.0)
        self.assertEqual(result["test_count"], 3)
        self.assertGreater(float(result["build"]["duration_seconds"]), 2.0)

    def test_the_build_phase_has_a_finite_recorded_bound(self) -> None:
        self.assertEqual(self.shard.run(["Networking"], hang=[]).returncode, 0)
        evidence = run_package_shard.load_durations(ROOT)["cold_build_bound"]
        expected = max(evidence["observed_lower_bound_seconds"].values()) * evidence["headroom_multiplier"]
        self.assertTrue(math.isfinite(expected))
        self.assertEqual(self.shard.metrics()["bound_policy"]["build_bound_seconds"], expected)
        self.assertEqual(self.results_by_package()["Networking"]["build"]["bound_seconds"], expected)

    def test_a_build_phase_timeout_is_timed_out_with_tests_unreported(self) -> None:
        with unittest.mock.patch.dict(os.environ, {"FAKE_SWIFT_BUILD_MODE": "hang"}):
            run = self.shard.run(["Networking"], hang=[], extra_arguments=["--budget-seconds", "2"])
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        result = self.results_by_package()["Networking"]
        self.assertEqual(result["phase"], "build")
        self.assertEqual(result["status"], "timed_out")
        self.assertEqual(result["timeout_reason"], "build_bound")
        self.assertIsNone(result["test_count"])
        self.assertLessEqual(result["bound_seconds"], 2.0)
        self.assertEqual(self.shard.recorded("Networking", "leader"), [])

    def test_a_hung_package_is_killed_and_recorded_timed_out(self) -> None:
        started = time.monotonic()
        completed = self.shard.run(["Networking"], hang=["Networking"])
        elapsed = time.monotonic() - started

        self.assertNotEqual(completed.returncode, 0, completed.stderr)
        self.assertNotEqual(completed.returncode, 124, completed.stderr)
        self.assertIn("timed out packages: Networking", completed.stderr)
        result = self.results_by_package()["Networking"]
        self.assertEqual(result["status"], "timed_out")
        self.assertEqual(result["timeout_reason"], "package_bound")
        self.assertEqual(result["bound_seconds"], 2.0)
        self.assertGreaterEqual(float(result["duration_seconds"]), 2.0)
        self.assertTrue(result["started"])
        self.assertIsNone(result["test_count"])
        # Killed on the bound, not after the fake's own 300-second sleep.
        self.assertLess(elapsed, 60.0)
        self.assertIn("fake swift: Networking building", Path(str(result["log"])).read_text())
        # The fake ran in its own process group, and nothing of it survived.
        leader = self.shard.recorded("Networking", "leader")
        self.assertEqual(len(leader), 2, "the fake did not record its pid and group")
        self.assertNotEqual(leader[1], os.getpgrp())
        self.assertEqual(len(self.shard.recorded("Networking", "child")), 1)
        self.assertEqual(self.shard.survivors(["Networking"]), [])

    def test_the_shard_continues_after_a_timeout_and_reports_every_package(self) -> None:
        completed = self.shard.run(["Networking", "Models"], hang=["Networking"])

        self.assertEqual(completed.returncode, 1, completed.stderr)
        metrics = self.shard.metrics()
        self.assertEqual(metrics["requested_packages"], ["Networking", "Models"])
        self.assertEqual(metrics["executed_packages"], ["Networking", "Models"])
        self.assertEqual(
            [(result["package"], result["status"]) for result in metrics["results"]],
            [("Networking", "timed_out"), ("Models", "passed")],
        )
        self.assertEqual(metrics["timed_out_packages"], ["Networking"])
        self.assertEqual(metrics["failed_packages"], [])
        models = self.results_by_package()["Models"]
        self.assertEqual(models["test_count"], 3)
        self.assertEqual(models["return_code"], 0)
        self.assertTrue((self.shard.logs / "Models.log").exists())
        # Exactly one of passed/failed/timed_out per requested package.
        for result in metrics["results"]:
            self.assertIn(result["status"], {"passed", "failed", "timed_out"})
            self.assertGreater(float(result["bound_seconds"]), 0.0)
        summary = self.shard.summary_path.read_text(encoding="utf-8")
        self.assertRegex(summary, r"\| Networking \| timed_out \|")
        self.assertRegex(summary, r"\| Models \| passed \|")
        self.assertEqual(self.shard.survivors(["Networking", "Models"]), [])

    def test_every_package_has_a_finite_bound_from_the_durations_file(self) -> None:
        self.assertEqual(run_package_shard.BOUND_OVERRIDE_ENV, BOUND_OVERRIDE_ENV)
        durations = run_package_shard.load_durations(ROOT)
        graph = ci_plan.load_graph(ROOT)
        packages = ci_plan.testable_packages(ROOT, graph)
        floor = run_package_shard.FLOOR_SECONDS
        multiplier = run_package_shard.MULTIPLIER
        self.assertGreater(multiplier, 1.0)
        self.assertGreaterEqual(floor, 300.0)

        for package in packages:
            bound = run_package_shard.package_bound_seconds(package, durations)
            self.assertTrue(math.isfinite(bound), package)
            self.assertGreaterEqual(bound, floor, package)

        raw = json.loads((ROOT / "scripts/ci/package-durations.json").read_text())
        # Measured: the committed p50 times the multiplier, where that exceeds the floor.
        authkit = run_package_shard.package_bound_seconds("AuthKit", durations)
        self.assertEqual(authkit, max(floor, multiplier * raw["p50_seconds"]["AuthKit"]))
        self.assertGreater(authkit, floor)
        # Unmeasured: the committed default times the multiplier, never zero or unbounded.
        self.assertEqual(sorted(raw["unmeasured_packages"]), ["AppFeature", "SyncEngine"])
        for package in raw["unmeasured_packages"]:
            self.assertEqual(
                run_package_shard.package_bound_seconds(package, durations),
                max(floor, multiplier * raw["unmeasured_default_seconds"]),
            )
        # Floor: a fast package still gets enough time for a cold build.
        self.assertEqual(run_package_shard.package_bound_seconds("Networking", durations), floor)
        # Unknown is not empty: a package the durations file does not name has no bound.
        with self.assertRaises(ci_plan.PlanError):
            run_package_shard.package_bound_seconds("NotAPackage", durations)

    def test_the_shard_budget_clamps_bounds_and_reports_unstarted_packages(self) -> None:
        completed = self.shard.run(
            ["Networking", "Models"],
            hang=["Networking"],
            bound_override="30",
            extra_arguments=["--budget-seconds", "3"],
        )

        self.assertEqual(completed.returncode, 1, completed.stderr)
        results = self.results_by_package()
        self.assertEqual(results["Networking"]["status"], "timed_out")
        self.assertEqual(results["Networking"]["timeout_reason"], "shard_budget")
        self.assertLessEqual(float(results["Networking"]["bound_seconds"]), 3.0)
        self.assertEqual(results["Models"]["status"], "timed_out")
        self.assertEqual(results["Models"]["timeout_reason"], "shard_budget_exhausted")
        self.assertFalse(results["Models"]["started"])
        self.assertEqual(self.shard.recorded("Models", "leader"), [])
        self.assertEqual(self.shard.metrics()["executed_packages"], ["Networking", "Models"])
        self.assertEqual(self.shard.survivors(["Networking"]), [])

    def test_a_group_that_ignores_sigterm_is_killed_after_the_grace(self) -> None:
        completed = self.shard.start(
            ["Networking"], hang=["Networking"], ignore_term=["Networking"]
        )
        try:
            _, stderr = completed.communicate(timeout=RUNNER_WALL_CLOCK_SECONDS)
        except subprocess.TimeoutExpired:
            self.fail("the runner did not return: SIGKILL never followed SIGTERM")
        self.assertEqual(completed.returncode, 1, stderr)
        result = self.results_by_package()["Networking"]
        self.assertEqual(result["status"], "timed_out")
        # SIGTERM was ignored, so the group died only on the SIGKILL after the grace.
        self.assertGreaterEqual(
            float(result["duration_seconds"]), 2.0 + run_package_shard.KILL_GRACE_SECONDS - 0.5
        )
        self.assertEqual(self.shard.survivors(["Networking"]), [])

    def test_a_terminated_runner_takes_the_running_package_group_with_it(self) -> None:
        process = self.shard.start(["Networking"], hang=["Networking"], bound_override="60")
        deadline = time.monotonic() + 30
        while not self.shard.recorded("Networking", "child"):
            self.assertIsNone(process.poll(), "the runner exited before the fake hung")
            self.assertLess(time.monotonic(), deadline, "the fake never started")
            time.sleep(0.1)
        process.send_signal(signal.SIGTERM)
        try:
            _, stderr = process.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            self.fail("the runner did not stop on SIGTERM")
        self.assertEqual(process.returncode, 128 + signal.SIGTERM, stderr)
        self.assertIn("process group was killed", stderr)
        self.assertEqual(self.shard.survivors(["Networking"]), [])

    def test_a_shard_without_a_hang_passes_with_every_package_reported(self) -> None:
        completed = self.shard.run(["Networking", "Models"], hang=[])

        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(
            [(result["package"], result["status"]) for result in self.shard.metrics()["results"]],
            [("Networking", "passed"), ("Models", "passed")],
        )

    def test_an_invalid_bound_override_is_refused_before_any_package_runs(self) -> None:
        for value in ("0", "-1", "abc", "inf", "nan"):
            with self.subTest(value=value):
                completed = self.shard.run(["Networking"], hang=[], bound_override=value)
                self.assertEqual(completed.returncode, 2, completed.stderr)
                self.assertIn(BOUND_OVERRIDE_ENV, completed.stderr)
                self.assertEqual(self.shard.recorded("Networking", "leader"), [])
                self.assertFalse(self.shard.metrics_path.exists())



def package_job() -> str:
    text = WORKFLOW_PATH.read_text(encoding="utf-8")
    marker = "\n  package-tests:\n"
    if text.count(marker) != 1:
        raise AssertionError("job 'package-tests' missing or duplicated")
    body = text.split(marker, 1)[1]
    following = re.search(r"\n  [a-z][a-z0-9-]*:\n", body)
    return body[: following.start()] if following else body


class ShardBudgetWiringTests(unittest.TestCase):
    """Invariant 4 (CL-154): the package job's shard step always passes the budget.

    The job's 60-minute timeout is below the sum of the largest shard's bounds,
    so the remaining-budget clamp is what makes a per-package bound fire before
    GitHub cancels the job. Without `--budget-seconds` the runner has no clamp.
    """

    def run_shard_step(self, coverage: bool) -> list[str]:
        job = package_job()
        marker = "      - name: Run requested package shard\n"
        self.assertEqual(job.count(marker), 1)
        step = job.split(marker, 1)[1].split("\n      - name:", 1)[0]
        script = textwrap.dedent(step.split("        run: |\n", 1)[1])
        with tempfile.TemporaryDirectory() as raw:
            temp = Path(raw)
            bin_dir = temp / "bin"
            bin_dir.mkdir()
            fake = bin_dir / "python3"
            fake.write_text(FAKE_PYTHON, encoding="utf-8")
            fake.chmod(0o755)
            argv_path = temp / "argv.txt"
            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{bin_dir}{os.pathsep}{environment.get('PATH', '')}",
                    "FAKE_PYTHON_ARGV": str(argv_path),
                    "PACKAGES_JSON": '["Networking"]',
                    "SHARD": "s1",
                    "RUNNER_TEMP": str(temp),
                    "PACKAGE_COVERAGE": "true" if coverage else "false",
                }
            )
            completed = subprocess.run(
                ["bash", "-c", script],
                cwd=ROOT,
                env=environment,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=60,
                check=False,
            )
            self.assertEqual(completed.returncode, 0, completed.stdout)
            return argv_path.read_text(encoding="utf-8").splitlines()

    def test_the_package_job_always_passes_the_shard_budget_to_the_runner(self) -> None:
        job = package_job()
        header = job.split("\n    steps:\n", 1)[0]
        self.assertRegex(header, rf"(?m)^    timeout-minutes: {JOB_TIMEOUT_MINUTES}$")
        self.assertLessEqual(SHARD_BUDGET_SECONDS + OTHER_STEPS_SECONDS, JOB_TIMEOUT_MINUTES * 60)
        for coverage in (False, True):
            with self.subTest(coverage=coverage):
                argv = self.run_shard_step(coverage)
                self.assertEqual(argv[0], "scripts/ci/run_package_shard.py")
                self.assertEqual(argv.count("--budget-seconds"), 1, argv)
                budget = argv[argv.index("--budget-seconds") + 1]
                self.assertEqual(budget, str(SHARD_BUDGET_SECONDS))
                self.assertEqual("--enable-code-coverage" in argv, coverage)
        # The value the runner receives is the one it enforces.
        self.assertEqual(
            run_package_shard._positive_seconds(str(SHARD_BUDGET_SECONDS), "--budget-seconds"),
            float(SHARD_BUDGET_SECONDS),
        )


if __name__ == "__main__":
    unittest.main()
