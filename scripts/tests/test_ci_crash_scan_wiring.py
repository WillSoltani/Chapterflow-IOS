#!/usr/bin/env python3
"""The O6.1 crash-signature scanner runs around every package and XCUI lane that CI wires it to.

`scripts/ci/crash_signature_scan.py` (V5-04) only protects a lane whose job marks
a crash-watch window before the lane and scans that window after it, whatever
the lane did. This module pins, for each job in WIRED:

* exactly one "Mark package crash-watch window" step, with no `if:`, writing the
  UTC start time to `$RUNNER_TEMP/chapterflow-package-crash-start`, before every
  listed lane step;
* exactly one "Scan package crash reports for O6.1" step, with
  `if: ${{ always() }}`, after every listed lane step, whose script fails
  (exit 2) when the mark is missing or empty and when the user report directory
  is missing (S99 (ii): the scanner itself skips a missing root), then runs the
  scanner over the window;
* no `continue-on-error` on either step or on the job.

The jobs in WIRED are pr-v2.yml `package-tests` and `app-and-ui`,
nightly-device-lanes.yml `ipad` and `accessibility-matrix`, and contract-drift.yml
`verify-native-contract` (OWNER_DECISIONS S110 W-2, S124 (e)).

For contract-drift.yml `verify-native-contract` it also pins three things the
generic check does not read (`contract_drift_problems`):

* the scan step has `working-directory: ios`, because the job checks the iOS
  repository out under `ios/` and SCAN_RUN names the scanner by a path relative
  to the repository root;
* the job's `runs-on` equals the `runs-on` of pr-v2.yml `package-tests`, read
  from that workflow rather than written here, so the Swift steps run on the
  same runner image as the package tests;
* the step directly after "Check out iOS" (which must check out to `path: ios`)
  is "Set up exact iOS toolchain" with
  `uses: ./ios/.github/actions/setup-ios-ci`, so the Swift steps use the
  Xcode 26 toolchain that action selects and not the image default.

It does not prove that the runner image ships a report directory or that the
selected toolchain compiles the packages; only a GitHub run shows that.

The workflows are read with the plain-text parser of `test_ci_guard_inventory.py`
(no YAML library), with its limits. The probe tests mutate the parsed committed
workflows and assert each mutation is reported, so a removed step, condition,
ordering, guard, working directory, runner or toolchain step cannot pass
unnoticed. The behaviour tests run the committed step scripts with bash and a
stand-in `python3`, from the repository root (which stands in for `ios/` in
Contract Drift); they do not run the scanner against this machine's report
directories.
"""

from __future__ import annotations

import copy
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
if str(TESTS) not in sys.path:
    sys.path.insert(0, str(TESTS))
import crash_signature_scan as scan  # noqa: E402
from test_ci_guard_inventory import Workflow, parse_workflow  # noqa: E402

MARK_NAME = "Mark package crash-watch window"
SCAN_NAME = "Scan package crash reports for O6.1"
ALWAYS = "${{ always() }}"
MARK_FILE = '"$RUNNER_TEMP/chapterflow-package-crash-start"'
MARK_RUN = f"date -u +%Y-%m-%dT%H:%M:%SZ > {MARK_FILE}"
REPORTS_GUARD = 'test -d "$HOME/Library/Logs/DiagnosticReports" || exit 2'
SCAN_RUN = "\n".join(
    (
        f"test -s {MARK_FILE} || exit 2",
        REPORTS_GUARD,
        'python3 scripts/ci/crash_signature_scan.py --since "$(cat '
        f'{MARK_FILE})"',
    )
)
# Workflow path -> job id -> the lane steps the window must enclose.
WIRED: dict[str, dict[str, tuple[str, ...]]] = {
    ".github/workflows/pr-v2.yml": {
        "package-tests": ("Run requested package shard",),
        "app-and-ui": (
            "Test the extension-safe shared sources",
            "Run UI tests without rebuilding",
        ),
    },
    ".github/workflows/nightly-device-lanes.yml": {
        "ipad": ("Run iPad journeys",),
        "accessibility-matrix": (
            "Run standard accessibility matrix",
            "Run reduced accessibility matrix",
        ),
    },
    ".github/workflows/contract-drift.yml": {
        "verify-native-contract": (
            "Consume canonical and compatible fixtures in Models",
            "Verify endpoint requests, errors, inventory, and drift canary",
            "Verify production social authority consumer",
        ),
    },
}
CONTRACT_WORKFLOW = ".github/workflows/contract-drift.yml"
CONTRACT_JOB = "verify-native-contract"
# The job whose runner the Contract Drift job must match.
PACKAGE_RUNNER = (".github/workflows/pr-v2.yml", "package-tests")
CHECKOUT_IOS = "Check out iOS"
SETUP_NAME = "Set up exact iOS toolchain"
SETUP_USES = "./ios/.github/actions/setup-ios-ci"


def committed() -> dict[str, Workflow]:
    return {path: parse_workflow(ROOT / path) for path in WIRED}


def wiring_problems(workflows: dict[str, Workflow]) -> list[str]:
    problems: list[str] = []
    for path, jobs in WIRED.items():
        workflow = workflows[path]
        for job_id, lanes in jobs.items():
            where = f"{path} job {job_id}"
            job = workflow.jobs.get(job_id)
            if job is None:
                problems.append(f"{where}: job missing")
                continue
            if any(key == "continue-on-error" for key, _, _ in job.keys):
                problems.append(f"{where}: continue-on-error on the job")
            names = [step.name for step in job.steps]
            lane_indices = []
            for lane in lanes:
                if names.count(lane) != 1:
                    problems.append(f"{where}: lane step {lane!r} missing or duplicated")
                else:
                    lane_indices.append(names.index(lane))
            found = {}
            for name in (MARK_NAME, SCAN_NAME):
                if names.count(name) != 1:
                    problems.append(f"{where}: step {name!r} missing or duplicated")
                    continue
                index = names.index(name)
                step = job.steps[index]
                found[name] = index
                keys = [key for key, _, _ in step.keys]
                if None in keys:
                    problems.append(f"{where}: {name!r} has a line the parser cannot read")
                if "continue-on-error" in keys:
                    problems.append(f"{where}: continue-on-error on {name!r}")
            if MARK_NAME in found:
                mark = job.steps[found[MARK_NAME]]
                if mark.condition is not None:
                    problems.append(f"{where}: the mark step has a condition that can skip it")
                if mark.run.strip() != MARK_RUN:
                    problems.append(f"{where}: the mark step does not write the window start")
                if lane_indices and found[MARK_NAME] > min(lane_indices):
                    problems.append(f"{where}: the mark step runs after a lane step")
            if SCAN_NAME in found:
                scan_step = job.steps[found[SCAN_NAME]]
                if scan_step.condition != ALWAYS:
                    problems.append(f"{where}: the scan step is not `if: {ALWAYS}`")
                if scan_step.run.strip() != SCAN_RUN:
                    problems.append(
                        f"{where}: the scan step script is not the guarded scanner call"
                    )
                if lane_indices and found[SCAN_NAME] < max(lane_indices):
                    problems.append(f"{where}: the scan step runs before a lane step")
    return problems


def _values(keys, name: str) -> list[str]:
    return [value for key, value, _ in keys if key == name]


def contract_drift_problems(workflows: dict[str, Workflow]) -> list[str]:
    """The Contract Drift pins the generic wiring check does not read."""

    problems: list[str] = []
    where = f"{CONTRACT_WORKFLOW} job {CONTRACT_JOB}"
    job = workflows[CONTRACT_WORKFLOW].jobs.get(CONTRACT_JOB)
    if job is None:
        return [f"{where}: job missing"]
    names = [step.name for step in job.steps]

    if names.count(SCAN_NAME) == 1:
        scan_step = job.steps[names.index(SCAN_NAME)]
        if _values(scan_step.keys, "working-directory") != ["ios"]:
            problems.append(f"{where}: the scan step does not run in working-directory ios")
    else:
        problems.append(f"{where}: step {SCAN_NAME!r} missing or duplicated")

    path, job_id = PACKAGE_RUNNER
    reference = workflows[path].jobs.get(job_id)
    expected = _values(reference.keys, "runs-on") if reference is not None else []
    if len(expected) != 1 or not expected[0]:
        problems.append(f"{path} job {job_id}: no single runs-on to match")
    elif _values(job.keys, "runs-on") != expected:
        problems.append(f"{where}: runs-on is not {expected[0]!r} (the {job_id} runner)")

    if names.count(CHECKOUT_IOS) != 1:
        problems.append(f"{where}: step {CHECKOUT_IOS!r} missing or duplicated")
    else:
        index = names.index(CHECKOUT_IOS)
        if re.search(r"(?m)^          path: ios$", job.steps[index].body) is None:
            problems.append(f"{where}: {CHECKOUT_IOS!r} does not check out to path ios")
        following = job.steps[index + 1] if index + 1 < len(job.steps) else None
        if (
            following is None
            or following.name != SETUP_NAME
            or _values(following.keys, "uses") != [SETUP_USES]
        ):
            problems.append(
                f"{where}: the step after {CHECKOUT_IOS!r} is not {SETUP_NAME!r} "
                f"using {SETUP_USES}"
            )
    if names.count(SETUP_NAME) != 1:
        problems.append(f"{where}: step {SETUP_NAME!r} missing or duplicated")
    return problems


def step_script(path: str, job_id: str, name: str) -> str:
    job = committed()[path].jobs[job_id]
    (step,) = [step for step in job.steps if step.name == name]
    return step.run


def run_bash(script: str, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    # GitHub runs `shell: bash` as `bash --noprofile --norc -eo pipefail {0}`.
    with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False) as handle:
        handle.write(script + "\n")
    try:
        return subprocess.run(
            ["bash", "--noprofile", "--norc", "-eo", "pipefail", handle.name],
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    finally:
        os.unlink(handle.name)


class CrashScanWiringTests(unittest.TestCase):
    def test_every_wired_job_marks_and_scans_around_its_lanes(self) -> None:
        self.assertEqual(wiring_problems(committed()), [])

    def test_the_guarded_directory_is_the_scanners_user_root(self) -> None:
        self.assertEqual(scan.USER_REPORTS, Path("Library/Logs/DiagnosticReports"))
        self.assertIn(f'"$HOME/{scan.USER_REPORTS}"', REPORTS_GUARD)
        self.assertTrue((ROOT / "scripts/ci/crash_signature_scan.py").is_file())


class ContractDriftRunnerTests(unittest.TestCase):
    """Contract Drift scans from `ios/` and runs on the package-test runner
    with the exact iOS toolchain."""

    def test_contract_drift_scan_directory_runner_and_toolchain(self) -> None:
        self.assertEqual(contract_drift_problems(committed()), [])

    def test_the_scan_step_runs_in_the_ios_checkout(self) -> None:
        steps = committed()[CONTRACT_WORKFLOW].jobs[CONTRACT_JOB].steps
        (scan_step,) = [step for step in steps if step.name == SCAN_NAME]
        self.assertEqual(_values(scan_step.keys, "working-directory"), ["ios"])

    def test_the_runner_matches_the_package_tests_runner(self) -> None:
        workflows = committed()
        path, job_id = PACKAGE_RUNNER
        expected = _values(workflows[path].jobs[job_id].keys, "runs-on")
        self.assertEqual(len(expected), 1)
        self.assertEqual(
            _values(workflows[CONTRACT_WORKFLOW].jobs[CONTRACT_JOB].keys, "runs-on"), expected
        )

    def test_the_toolchain_is_set_up_directly_after_the_ios_checkout(self) -> None:
        steps = committed()[CONTRACT_WORKFLOW].jobs[CONTRACT_JOB].steps
        names = [step.name for step in steps]
        self.assertEqual(names.count(CHECKOUT_IOS), 1)
        following = steps[names.index(CHECKOUT_IOS) + 1]
        self.assertEqual(following.name, SETUP_NAME)
        self.assertEqual(_values(following.keys, "uses"), [SETUP_USES])


class ContractDriftRunnerProbeTests(unittest.TestCase):
    """Each revert of one Contract Drift pin is reported on its own."""

    @staticmethod
    def mutated(mutate) -> list[str]:
        workflows = copy.deepcopy(committed())
        mutate(workflows[CONTRACT_WORKFLOW].jobs[CONTRACT_JOB])
        return contract_drift_problems(workflows)

    @staticmethod
    def step(job, name):
        return next(step for step in job.steps if step.name == name)

    def test_a_scan_step_outside_ios_is_reported(self) -> None:
        for replacement in (None, "backend", "."):
            def move(job, replacement=replacement):
                scan_step = self.step(job, SCAN_NAME)
                kept = [key for key in scan_step.keys if key[0] != "working-directory"]
                if replacement is not None:
                    kept.append(("working-directory", replacement, f"working-directory: {replacement}"))
                scan_step.keys = kept
            self.assertTrue(self.mutated(move), replacement)

    def test_another_runner_is_reported(self) -> None:
        for runner in ("macos-15", "macos-latest", "ubuntu-latest"):
            def swap(job, runner=runner):
                job.keys = [
                    ("runs-on", runner, f"runs-on: {runner}") if key[0] == "runs-on" else key
                    for key in job.keys
                ]
            self.assertTrue(self.mutated(swap), runner)

    def test_a_missing_or_moved_toolchain_step_is_reported(self) -> None:
        def drop(job):
            job.steps = [step for step in job.steps if step.name != SETUP_NAME]

        def move_last(job):
            setup = self.step(job, SETUP_NAME)
            job.steps = [step for step in job.steps if step is not setup] + [setup]

        def other_action(job):
            setup = self.step(job, SETUP_NAME)
            setup.keys = [
                ("uses", "./.github/actions/setup-ios-ci", "uses: ./.github/actions/setup-ios-ci")
                if key[0] == "uses" else key
                for key in setup.keys
            ]

        def other_checkout_path(job):
            checkout = self.step(job, CHECKOUT_IOS)
            checkout.body = checkout.body.replace("          path: ios\n", "          path: app\n")

        for mutate in (drop, move_last, other_action, other_checkout_path):
            self.assertTrue(self.mutated(mutate), mutate.__name__)


class CrashScanWiringProbeTests(unittest.TestCase):
    """Each mutation of the committed workflows is reported for every wired job."""

    def mutated(self, path: str, job_id: str, mutate) -> list[str]:
        workflows = copy.deepcopy(committed())
        mutate(workflows[path].jobs[job_id])
        return wiring_problems(workflows)

    @staticmethod
    def each_job() -> list[tuple[str, str]]:
        return [(path, job_id) for path, jobs in WIRED.items() for job_id in jobs]

    @staticmethod
    def step(job, name):
        return next(step for step in job.steps if step.name == name)

    def test_a_removed_mark_or_scan_step_is_reported(self) -> None:
        for path, job_id in self.each_job():
            for name in (MARK_NAME, SCAN_NAME):
                def drop(job, name=name):
                    job.steps = [step for step in job.steps if step.name != name]
                self.assertTrue(self.mutated(path, job_id, drop), (path, job_id, name))

    def test_a_scan_step_without_always_is_reported(self) -> None:
        for path, job_id in self.each_job():
            for condition in (None, "${{ success() }}", "${{ !cancelled() }}"):
                def weaken(job, condition=condition):
                    self.step(job, SCAN_NAME).condition = condition
                self.assertTrue(self.mutated(path, job_id, weaken), (path, job_id, condition))

    def test_a_conditional_mark_step_is_reported(self) -> None:
        for path, job_id in self.each_job():
            def condition(job):
                self.step(job, MARK_NAME).condition = "${{ github.event_name == 'schedule' }}"
            self.assertTrue(self.mutated(path, job_id, condition), (path, job_id))

    def test_a_reordered_window_is_reported(self) -> None:
        for path, job_id in self.each_job():
            def mark_last(job):
                mark = self.step(job, MARK_NAME)
                job.steps = [step for step in job.steps if step is not mark] + [mark]

            def scan_first(job):
                scan_step = self.step(job, SCAN_NAME)
                job.steps = [scan_step] + [step for step in job.steps if step is not scan_step]

            self.assertTrue(self.mutated(path, job_id, mark_last), (path, job_id))
            self.assertTrue(self.mutated(path, job_id, scan_first), (path, job_id))

    def test_a_removed_guard_or_scanner_call_is_reported(self) -> None:
        lines = SCAN_RUN.splitlines()
        for path, job_id in self.each_job():
            for index in range(len(lines)):
                def drop_line(job, index=index):
                    kept = lines[:index] + lines[index + 1 :]
                    self.step(job, SCAN_NAME).run = "\n".join(kept)
                self.assertTrue(self.mutated(path, job_id, drop_line), (path, job_id, lines[index]))

    def test_continue_on_error_is_reported(self) -> None:
        for path, job_id in self.each_job():
            for name in (MARK_NAME, SCAN_NAME):
                def soften(job, name=name):
                    self.step(job, name).keys.append(("continue-on-error", "true", "continue-on-error: true"))
                self.assertTrue(self.mutated(path, job_id, soften), (path, job_id, name))

            def soften_job(job):
                job.keys.append(("continue-on-error", "true", "continue-on-error: true"))
            self.assertTrue(self.mutated(path, job_id, soften_job), (path, job_id))


class CrashScanStepBehaviourTests(unittest.TestCase):
    """The committed step scripts, run with bash and a stand-in `python3`."""

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.runner_temp = self.root / "runner-temp"
        self.home = self.root / "home"
        self.bin = self.root / "bin"
        for directory in (self.runner_temp, self.home, self.bin):
            directory.mkdir()
        self.calls = self.root / "python3-calls"
        stub = self.bin / "python3"
        stub.write_text(
            '#!/bin/bash\nprintf "%s\\n" "$@" >> "$PYTHON3_CALLS"\nexit "${PYTHON3_EXIT:-0}"\n'
        )
        stub.chmod(0o755)
        self.env = {
            **os.environ,
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "RUNNER_TEMP": str(self.runner_temp),
            "HOME": str(self.home),
            "PYTHON3_CALLS": str(self.calls),
        }

    @staticmethod
    def scripts() -> list[tuple[str, str]]:
        return [
            (step_script(path, job_id, MARK_NAME), step_script(path, job_id, SCAN_NAME))
            for path, jobs in WIRED.items()
            for job_id in jobs
        ]

    def reset(self) -> None:
        for path in (self.calls, self.runner_temp / "chapterflow-package-crash-start"):
            if path.exists():
                path.unlink()
        reports = self.home / scan.USER_REPORTS
        if reports.exists():
            reports.rmdir()

    def test_the_mark_writes_a_start_the_scanner_accepts(self) -> None:
        for mark, _ in self.scripts():
            self.reset()
            result = run_bash(mark, self.env)
            self.assertEqual(result.returncode, 0, result.stderr)
            start = (self.runner_temp / "chapterflow-package-crash-start").read_text().strip()
            self.assertIsInstance(scan.timestamp(start), float)

    def test_the_scan_fails_without_a_mark(self) -> None:
        for _, scan_script in self.scripts():
            self.reset()
            (self.home / scan.USER_REPORTS).mkdir(parents=True)
            result = run_bash(scan_script, self.env)
            self.assertEqual(result.returncode, 2)
            self.assertFalse(self.calls.exists(), "the scanner ran without a window")

    def test_the_scan_fails_without_the_user_report_directory(self) -> None:
        for mark, scan_script in self.scripts():
            self.reset()
            self.assertEqual(run_bash(mark, self.env).returncode, 0)
            result = run_bash(scan_script, self.env)
            self.assertEqual(result.returncode, 2)
            self.assertFalse(self.calls.exists(), "the scanner ran without its report root")

    def test_the_scan_runs_the_scanner_over_the_window_and_keeps_its_status(self) -> None:
        for mark, scan_script in self.scripts():
            for status in (0, 1, 2):
                self.reset()
                (self.home / scan.USER_REPORTS).mkdir(parents=True)
                self.assertEqual(run_bash(mark, self.env).returncode, 0)
                start = (self.runner_temp / "chapterflow-package-crash-start").read_text().strip()
                result = run_bash(scan_script, {**self.env, "PYTHON3_EXIT": str(status)})
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(
                    self.calls.read_text().splitlines(),
                    ["scripts/ci/crash_signature_scan.py", "--since", start],
                )


if __name__ == "__main__":
    unittest.main()
