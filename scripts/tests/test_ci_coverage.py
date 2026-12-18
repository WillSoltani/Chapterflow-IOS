#!/usr/bin/env python3
"""The package lane reports code coverage and never gates on it (CL-178, OD-28).

OD-28: "code coverage is reported but is not a ratchet." These tests pin three
things:

- the package job of `.github/workflows/pr-v2.yml` turns coverage on for the
  scheduled run and for `full`/`benchmark` dispatches, passes the flag through
  `scripts/ci/run_package_shard.py`, writes the report into the step summary and
  uploads it as an artifact;
- `scripts/ci/coverage_report.py` gives every package in
  `scripts/ci/package-graph.json` exactly one row, measured or "not measured:
  <reason>", and fails (the report step, not the package step) when a package
  that passed has a missing or empty codecov JSON;
- nothing fails on a coverage value: no threshold option, no baseline file, no
  workflow line shaped like a coverage comparison, only the four known steps in
  any workflow name code coverage, the two coverage run steps have exactly the
  exit-status sources listed in COVERAGE_STEP_EXIT_SOURCES, the committed
  report step exits 0 across a sweep of values from 0% to 100%, the shard
  runner's exit code and statuses do not move with the codecov percentage, and
  no coverage baseline or threshold file exists in the working tree.

The runner tests use a fake `swift` first on `PATH`; no Swift build runs here.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = ROOT / ".github/workflows/pr-v2.yml"
REPORT = ROOT / "scripts/ci/coverage_report.py"
RUNNER = ROOT / "scripts/ci/run_package_shard.py"
sys.path.insert(0, str(ROOT / "scripts/ci"))

import plan as ci_plan  # noqa: E402


GRAPH_PACKAGES = sorted(ci_plan.load_graph(ROOT))
PINNED_UPLOAD = re.compile(r"uses: actions/upload-artifact@[0-9a-f]{40} # v\d")
COVERAGE_CONDITION = (
    "${{ (github.event_name == 'schedule' || (github.event_name == 'workflow_dispatch' "
    "&& (inputs.mode == 'full' || inputs.mode == 'benchmark'))) && 'true' || 'false' }}"
)
# A comparison of a coverage value with a number, a threshold option or a
# baseline: what a gate on coverage would have to contain. It includes shell
# numeric tests (`-lt`, `(( x < n ))`, `[[ x < n ]]`) on a coverage-named value.
COVERAGE_NAME = r"(cover\w*|pct|percent\w*|ratio)"
GATE_PATTERN = re.compile(
    r"(?i)(fail[-_]under|threshold|min(imum)?[-_ ]?coverage|coverage[-_ ]?baseline|"
    r"line_percent|percent\s*[<>]=?|[<>]=?\s*\d+(\.\d+)?\s*%|"
    rf"\b{COVERAGE_NAME}\b\W{{0,3}}\s*(-(lt|le|gt|ge)\b|[<>]=?)|"
    rf"(-(lt|le|gt|ge)\b|[<>]=?)\s*\W{{0,3}}{COVERAGE_NAME}\b)"
)
# Text that names code coverage material. Every workflow step that contains it
# must be one of COVERAGE_STEPS (contract "coverage" counts and the word
# "discover" do not match).
CODE_COVERAGE_TOKEN = re.compile(
    r"(?i)codecov|xccov|llvm-cov|code[-_ ]?coverage|enableCodeCoverage|"
    r"package[-_]coverage|coverage[-_](dir|report)"
)
COVERAGE_STEPS = {
    ("pr-v2.yml", "Run requested package shard"),
    ("pr-v2.yml", "Write package coverage report"),
    ("pr-v2.yml", "Upload package coverage report"),
    ("pr-v2.yml", "Upload package logs on failure"),
}
# Any shell construct that can decide a step's exit status.
EXIT_CONTROL = re.compile(
    r"\b(if|elif|exit|return|test|false|while|until|case|set|python3?|jq|awk|bc|perl|node|ruby)\b|"
    r"\(\(|\[\[|\|\||&&|\bstatus=|-(lt|le|gt|ge|eq|ne)\b"
)
# The complete list of exit-status sources in the two coverage run steps. The
# report step's status comes from coverage_report.py's rc and the empty-output
# check only; the shard step's from the runner.
COVERAGE_STEP_EXIT_SOURCES = {
    "Run requested package shard": [
        "set -euo pipefail",
        'if [[ "$PACKAGE_COVERAGE" == true ]]; then',
        'python3 scripts/ci/run_package_shard.py "${args[@]}"',
    ],
    "Write package coverage report": [
        "set -euo pipefail",
        "status=0",
        "python3 scripts/ci/coverage_report.py \\",
        '--json-output "$RUNNER_TEMP/package-coverage-report-${SHARD}.json" || status=$?',
        'if [[ -s "$report" ]]; then',
        'if [[ ! -s "$output" ]]; then',
        "status=1",
        'exit "$status"',
    ],
}


def workflow_text() -> str:
    return WORKFLOW_PATH.read_text(encoding="utf-8")


def job_block(job_id: str) -> str:
    text = workflow_text()
    marker = f"\n  {job_id}:\n"
    if text.count(marker) != 1:
        raise AssertionError(f"job {job_id!r} missing or duplicated")
    body = text.split(marker, 1)[1]
    following = re.search(r"\n  [a-z][a-z0-9-]*:\n", body)
    return body[: following.start()] if following else body


def step_block(job: str, step_name: str) -> str:
    marker = f"      - name: {step_name}\n"
    if job.count(marker) != 1:
        raise AssertionError(f"step {step_name!r} missing or duplicated")
    return job.split(marker, 1)[1].split("\n      - name:", 1)[0]


def step_names(job: str) -> list[str]:
    return re.findall(r"(?m)^      - name: (.+)$", job)


def workflow_steps(text: str) -> list[tuple[str, str]]:
    """Every step of a workflow as (name, text), in order, for any indentation."""

    lines = text.splitlines()
    steps: list[tuple[str, str]] = []
    index = 0
    while index < len(lines):
        header = re.match(r"^(\s*)steps:\s*$", lines[index])
        index += 1
        if not header:
            continue
        current: list[str] | None = None
        item_indent: int | None = None
        while index < len(lines):
            line = lines[index]
            if line.strip() and len(line) - len(line.lstrip()) <= len(header.group(1)):
                break
            item = re.match(r"^(\s*)- ", line)
            if item and (item_indent is None or len(item.group(1)) == item_indent):
                item_indent = len(item.group(1))
                if current is not None:
                    steps.append(_named_step(current))
                current = [line]
            elif current is not None:
                current.append(line)
            index += 1
        if current is not None:
            steps.append(_named_step(current))
    return steps


def _named_step(lines: list[str]) -> tuple[str, str]:
    body = "\n".join(lines)
    name = re.search(r"(?m)^\s*-?\s*name:\s*(.+?)\s*$", body)
    return (name.group(1) if name else "<unnamed>", body)


def run_script(step: str) -> str:
    return textwrap.dedent(step.split("        run: |\n", 1)[1])


def exit_sources(script: str) -> list[str]:
    """The non-comment lines of a run script that can decide its exit status."""

    return [
        line.strip()
        for line in script.splitlines()
        if line.strip() and not line.strip().startswith("#") and EXIT_CONTROL.search(line)
    ]


def evaluate_coverage_condition(event: str, mode: str) -> bool:
    """The job's PACKAGE_COVERAGE expression, evaluated for one event and mode."""

    return event == "schedule" or (
        event == "workflow_dispatch" and mode in ("full", "benchmark")
    )


def codecov_payload(files: list[tuple[str, int, int]]) -> dict[str, object]:
    """An llvm-cov export: (absolute filename, executable lines, covered lines)."""

    return {
        "type": "llvm.coverage.json.export",
        "version": "2.0.1",
        "data": [
            {
                "files": [
                    {
                        "filename": filename,
                        "summary": {
                            "lines": {
                                "count": count,
                                "covered": covered,
                                "percent": (100.0 * covered / count) if count else 0.0,
                            }
                        },
                    }
                    for filename, count, covered in files
                ],
                "totals": {},
            }
        ],
    }


def sources(package: str, name: str) -> str:
    return str(ROOT / "Packages" / package / "Sources" / package / name)


def metrics_payload(shard: str, statuses: dict[str, str], enabled: bool = True) -> dict[str, object]:
    return {
        "schema_version": 1,
        "shard": shard,
        "requested_packages": list(statuses),
        "executed_packages": list(statuses),
        "coverage": {"enabled": enabled},
        "results": [
            {"package": package, "status": status, "started": status != "unstarted"}
            for package, status in statuses.items()
        ],
    }


class ReportRun:
    """One run of the real report script over fixture metrics and codecov files."""

    def __init__(self, directory: Path) -> None:
        self.directory = directory
        self.coverage = directory / "coverage"
        self.coverage.mkdir()
        self.markdown = directory / "report.md"
        self.json_path = directory / "report.json"
        self.metrics: list[Path] = []

    def add_metrics(self, payload: dict[str, object]) -> None:
        path = self.directory / f"metrics-{len(self.metrics)}.json"
        path.write_text(json.dumps(payload), encoding="utf-8")
        self.metrics.append(path)

    def add_codecov(self, package: str, payload: dict[str, object] | None, raw: bytes | None = None) -> None:
        path = self.coverage / f"{package}.codecov.json"
        path.write_bytes(raw if raw is not None else json.dumps(payload).encode("utf-8"))

    def run(self) -> subprocess.CompletedProcess[str]:
        command = [sys.executable, str(REPORT)]
        for path in self.metrics:
            command += ["--metrics", str(path)]
        command += [
            "--coverage-dir",
            str(self.coverage),
            "--markdown-output",
            str(self.markdown),
            "--json-output",
            str(self.json_path),
        ]
        environment = os.environ.copy()
        environment.pop("GITHUB_STEP_SUMMARY", None)
        return subprocess.run(
            command,
            cwd=ROOT,
            env=environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=120,
            check=False,
        )

    def rows(self) -> dict[str, dict[str, object]]:
        payload = json.loads(self.json_path.read_text(encoding="utf-8"))
        rows = payload["packages"]
        names = [row["package"] for row in rows]
        if len(names) != len(set(names)):
            raise AssertionError(f"duplicate package rows: {names}")
        return {str(row["package"]): row for row in rows}


FAKE_SWIFT = """#!/bin/bash
# Fake Swift for the coverage pass-through tests. Build succeeds without
# exporting coverage; the test invocation writes its codecov JSON.
action="$1"
args="$*"
package=""
scratch=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --package-path) package="$(basename "$2")"; shift 2 ;;
    --scratch-path) scratch="$2"; shift 2 ;;
    *) shift ;;
  esac
done
codecov="$scratch/arm64-apple-macosx/debug/codecov/$package.json"
printf '%s\\n' "$args" >> "$FAKE_SWIFT_STATE_DIR/$package.calls"
if [[ "$action" == build ]]; then exit 0; fi
case " $args " in
  *" --show-codecov-path "*) echo "$codecov"; exit 0 ;;
esac
case " $args " in
  *" --enable-code-coverage "*)
    if [[ " $FAKE_SWIFT_NO_CODECOV " != *" $package "* ]]; then
      mkdir -p "$(dirname "$codecov")"
      if [[ -n "${FAKE_SWIFT_CODECOV_PERCENT-}" ]]; then
        p="$FAKE_SWIFT_CODECOV_PERCENT"
        printf '{"type":"llvm.coverage.json.export","data":[{"files":[{"filename":"A.swift","summary":{"lines":{"count":100,"covered":%s,"percent":%s}}}],"totals":{"lines":{"count":100,"covered":%s,"percent":%s},"functions":{"count":10,"covered":0,"percent":%s},"regions":{"count":10,"covered":0,"percent":%s}}}]}' "$p" "$p" "$p" "$p" "$p" "$p" > "$codecov"
      else
        printf '{"type":"llvm.coverage.json.export","data":[{"files":[]}]}' > "$codecov"
      fi
    fi
    ;;
esac
if [[ " $FAKE_SWIFT_FAIL " == *" $package "* ]]; then
  echo "Test run with 3 tests in 1 suite failed after 0.1 seconds with 1 issue"
  exit 1
fi
echo "Test run with 3 tests passed"
exit 0
"""


def run_runner(
    directory: Path,
    packages: list[str],
    extra: list[str],
    no_codecov: list[str] | None = None,
    codecov_percent: int | None = None,
    failing: list[str] | None = None,
) -> subprocess.CompletedProcess[str]:
    bin_dir = directory / "bin"
    state = directory / "state"
    bin_dir.mkdir(exist_ok=True)
    state.mkdir(exist_ok=True)
    swift = bin_dir / "swift"
    swift.write_text(FAKE_SWIFT, encoding="utf-8")
    swift.chmod(0o755)
    environment = os.environ.copy()
    environment["PATH"] = f"{bin_dir}{os.pathsep}{environment.get('PATH', '')}"
    environment["FAKE_SWIFT_STATE_DIR"] = str(state)
    environment["FAKE_SWIFT_NO_CODECOV"] = " ".join(no_codecov or [])
    environment["FAKE_SWIFT_FAIL"] = " ".join(failing or [])
    environment.pop("FAKE_SWIFT_CODECOV_PERCENT", None)
    if codecov_percent is not None:
        environment["FAKE_SWIFT_CODECOV_PERCENT"] = str(codecov_percent)
    environment.pop("GITHUB_STEP_SUMMARY", None)
    environment.pop("CF_SHARD_PACKAGE_BOUND_SECONDS", None)
    return subprocess.run(
        [
            sys.executable,
            str(RUNNER),
            "--packages-json",
            json.dumps(packages),
            "--scratch-path",
            str(directory / "spm"),
            "--logs-dir",
            str(directory / "logs"),
            "--metrics-output",
            str(directory / "metrics.json"),
            "--shard",
            "test",
            *extra,
        ],
        cwd=ROOT,
        env=environment,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=120,
        check=False,
    )


class CoverageLaneTests(unittest.TestCase):
    def test_package_lane_enables_coverage_and_uploads_the_report(self) -> None:
        job = job_block("package-tests")
        header = job.split("\n    steps:\n", 1)[0]
        # Coverage is on for the scheduled run and for full/benchmark dispatches
        # only; pull requests, pushes and the merge queue keep the plain lane.
        self.assertIn(f"      PACKAGE_COVERAGE: {COVERAGE_CONDITION}", header)
        for event, mode, wanted in (
            ("schedule", "affected", True),
            ("workflow_dispatch", "full", True),
            ("workflow_dispatch", "benchmark", True),
            ("workflow_dispatch", "affected", False),
            ("workflow_dispatch", "clean", False),
            ("pull_request", "affected", False),
            ("push", "affected", False),
            ("merge_group", "affected", False),
        ):
            with self.subTest(event=event, mode=mode):
                self.assertEqual(evaluate_coverage_condition(event, mode), wanted)
        self.assertRegex(header, r"(?m)^    timeout-minutes: 60$")

        shard = step_block(job, "Run requested package shard")
        self.assertIn("python3 scripts/ci/run_package_shard.py", shard)
        self.assertIn('if [[ "$PACKAGE_COVERAGE" == true ]]; then', shard)
        self.assertIn(
            'args+=(--enable-code-coverage --coverage-dir "$RUNNER_TEMP/package-coverage-${SHARD}")',
            shard,
        )
        self.assertIn("--budget-seconds 2700", shard)
        self.assertIn('python3 scripts/ci/run_package_shard.py "${args[@]}"', shard)

        names = step_names(job)
        report_name = "Write package coverage report"
        upload_name = "Upload package coverage report"
        self.assertIn(report_name, names)
        self.assertIn(upload_name, names)
        self.assertLess(names.index("Run requested package shard"), names.index(report_name))
        self.assertLess(names.index(report_name), names.index(upload_name))

        report = step_block(job, report_name)
        self.assertIn("        id: coverage-report\n", report)
        self.assertIn(
            "        if: ${{ always() && env.PACKAGE_COVERAGE == 'true' && "
            "(steps.packages.outcome == 'success' || steps.packages.outcome == 'failure') }}",
            report,
        )
        for fragment in (
            "python3 scripts/ci/coverage_report.py",
            '--metrics "$RUNNER_TEMP/package-metrics-${SHARD}.json"',
            '--coverage-dir "$RUNNER_TEMP/package-coverage-${SHARD}"',
            '--markdown-output "$RUNNER_TEMP/package-coverage-report-${SHARD}.md"',
            '--json-output "$RUNNER_TEMP/package-coverage-report-${SHARD}.json"',
            '>> "$GITHUB_STEP_SUMMARY"',
            'if [[ ! -s "$output" ]]; then',
            'exit "$status"',
        ):
            self.assertIn(fragment, report)
        # The step itself refuses a missing or empty markdown or JSON output, so
        # the upload, which runs only after it succeeds, never uploads an empty
        # report (test_ci_checks pins the six `if-no-files-found: error`
        # diagnostics uploads; this one guards its files in the step instead).
        self.assertIn(
            'for output in "$report" "$RUNNER_TEMP/package-coverage-report-${SHARD}.json"; do',
            report,
        )
        self.assertNotIn("continue-on-error", report)

        upload = step_block(job, upload_name)
        self.assertRegex(upload, PINNED_UPLOAD)
        self.assertIn(
            "        if: ${{ always() && steps.coverage-report.outcome == 'success' }}", upload
        )
        self.assertIn(
            "name: package-coverage-${{ matrix.shard }}-${{ github.run_id }}-${{ github.run_attempt }}",
            upload,
        )
        self.assertIn("${{ runner.temp }}/package-coverage-report-${{ matrix.shard }}.md", upload)
        self.assertIn("${{ runner.temp }}/package-coverage-report-${{ matrix.shard }}.json", upload)
        self.assertRegex(upload, r"(?m)^          if-no-files-found: (error|warn)$")

        diagnostics = step_block(job, "Upload package logs on failure")
        self.assertIn("        if: ${{ failure() || cancelled() }}", diagnostics)
        self.assertIn("${{ runner.temp }}/package-coverage-${{ matrix.shard }}", diagnostics)

        # The coverage job is not a new required check: the aggregate's needs are unchanged.
        required = job_block("required").split("\n    steps:\n", 1)[0]
        self.assertIn(
            "    needs: [plan, contract-semantics, lint, package-tests, app-and-ui, "
            "release-build, scheduled-guards]",
            required,
        )
        self.assertNotIn("coverage", required)

    def test_the_report_step_fails_on_a_generation_error_and_still_summarizes(self) -> None:
        # The committed step script, run as the job runs it: a good shard exits 0
        # and appends the report to the step summary; a package that passed with
        # no codecov JSON fails the step, and the summary still shows the report.
        step = step_block(job_block("package-tests"), "Write package coverage report")
        script = textwrap.dedent(step.split("        run: |\n", 1)[1])
        for missing in (False, True):
            with self.subTest(missing=missing), tempfile.TemporaryDirectory() as raw:
                temp = Path(raw)
                (temp / "package-metrics-s1.json").write_text(
                    json.dumps(metrics_payload("s1", {"Networking": "passed"})), encoding="utf-8"
                )
                coverage = temp / "package-coverage-s1"
                coverage.mkdir()
                if not missing:
                    (coverage / "Networking.codecov.json").write_text(
                        json.dumps(codecov_payload([(sources("Networking", "A.swift"), 10, 4)])),
                        encoding="utf-8",
                    )
                summary = temp / "summary.md"
                environment = os.environ.copy()
                environment.update(
                    {"RUNNER_TEMP": str(temp), "SHARD": "s1", "GITHUB_STEP_SUMMARY": str(summary)}
                )
                result = subprocess.run(
                    ["bash", "-c", script],
                    cwd=ROOT,
                    env=environment,
                    text=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    timeout=120,
                    check=False,
                )
                self.assertEqual(result.returncode, 1 if missing else 0, result.stdout)
                written = summary.read_text(encoding="utf-8")
                self.assertIn("### Package code coverage — s1", written)
                self.assertIn(
                    "| Networking | not measured: " if missing else "| Networking | 40.0% |", written
                )
                for output in ("package-coverage-report-s1.md", "package-coverage-report-s1.json"):
                    self.assertTrue((temp / output).stat().st_size > 0)

    def test_runner_passes_coverage_through_and_collects_the_codecov_json(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            directory = Path(raw)
            coverage_dir = directory / "coverage"
            completed = run_runner(
                directory,
                ["Networking", "Models"],
                ["--enable-code-coverage", "--coverage-dir", str(coverage_dir)],
                no_codecov=["Models"],
            )
            # A package whose codecov JSON is missing still passes: coverage
            # collection never changes a package result or the runner's exit.
            self.assertEqual(completed.returncode, 0, completed.stderr)
            metrics = json.loads((directory / "metrics.json").read_text(encoding="utf-8"))
            self.assertEqual(metrics["coverage"]["enabled"], True)
            results = {result["package"]: result for result in metrics["results"]}
            self.assertEqual(results["Networking"]["status"], "passed")
            self.assertEqual(results["Models"]["status"], "passed")
            for package in ("Networking", "Models"):
                calls = (directory / "state" / f"{package}.calls").read_text(encoding="utf-8")
                build_call, test_call, path_call = calls.splitlines()
                self.assertEqual(build_call.split()[0], "build")
                self.assertIn("--build-tests", build_call.split())
                self.assertIn("--enable-code-coverage", build_call.split())
                self.assertEqual(test_call.split()[0], "test")
                self.assertIn("--skip-build", test_call.split())
                self.assertIn("--enable-code-coverage", test_call.split())
                self.assertIn("--parallel", test_call.split())
                self.assertEqual(path_call.split()[0], "test")
                self.assertIn("--enable-code-coverage", path_call.split())
                self.assertIn("--show-codecov-path", path_call.split())
                for call in (build_call, test_call, path_call):
                    self.assertIn(f"--scratch-path {directory / 'spm'}", call)
            self.assertTrue((coverage_dir / "Networking.codecov.json").stat().st_size > 0)
            self.assertFalse((coverage_dir / "Models.codecov.json").exists())
            self.assertIsNone(results["Networking"]["coverage"]["error"])
            self.assertIn("missing", str(results["Models"]["coverage"]["error"]))

        with tempfile.TemporaryDirectory() as raw:
            directory = Path(raw)
            completed = run_runner(directory, ["Networking"], [])
            self.assertEqual(completed.returncode, 0, completed.stderr)
            metrics = json.loads((directory / "metrics.json").read_text(encoding="utf-8"))
            self.assertEqual(metrics["coverage"]["enabled"], False)
            calls = (directory / "state" / "Networking.calls").read_text(encoding="utf-8")
            self.assertEqual(len(calls.splitlines()), 2, calls)
            build_call, test_call = calls.splitlines()
            self.assertEqual(build_call.split()[0], "build")
            self.assertIn("--build-tests", build_call.split())
            self.assertEqual(test_call.split()[0], "test")
            self.assertIn("--skip-build", test_call.split())
            self.assertNotIn("--enable-code-coverage", calls)

        with tempfile.TemporaryDirectory() as raw:
            completed = run_runner(Path(raw), ["Networking"], ["--enable-code-coverage"])
            self.assertEqual(completed.returncode, 2, completed.stderr)
            self.assertIn("--coverage-dir", completed.stderr)

    def test_report_has_a_row_for_every_package_and_target(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            run = ReportRun(Path(raw))
            run.add_metrics(
                metrics_payload(
                    "shard-1",
                    {
                        "Networking": "passed",
                        "Models": "passed",
                        "AuthKit": "timed_out",
                        "CoreKit": "failed",
                    },
                )
            )
            run.add_codecov(
                "Networking",
                codecov_payload(
                    [
                        (sources("Networking", "Client.swift"), 80, 60),
                        (sources("Networking", "Endpoint.swift"), 20, 10),
                        # A dependency compiled into the test run is not Networking's.
                        (sources("CoreKit", "AppError.swift"), 50, 50),
                        (str(ROOT / "Packages/Networking/Tests/NetworkingTests/T.swift"), 40, 40),
                    ]
                ),
            )
            # Models passed but has no codecov JSON: its row says so, and the
            # report step fails instead of uploading a report without it.
            completed = run.run()
            self.assertEqual(completed.returncode, 1, completed.stdout + completed.stderr)
            self.assertIn("Models", completed.stderr)
            rows = run.rows()
            self.assertEqual(sorted(rows), GRAPH_PACKAGES)
            self.assertEqual(len(GRAPH_PACKAGES), 19)

            networking = rows["Networking"]
            self.assertTrue(networking["measured"])
            self.assertEqual(networking["lines_total"], 100)
            self.assertEqual(networking["lines_covered"], 70)
            self.assertEqual(networking["line_percent"], 70.0)
            self.assertEqual(networking["source_files"], 2)

            self.assertFalse(rows["Models"]["measured"])
            self.assertIsNone(rows["Models"]["line_percent"])
            self.assertRegex(str(rows["Models"]["reason"]), r"^not measured: .*codecov JSON")
            self.assertEqual(rows["AuthKit"]["reason"], "not measured: package timed out")
            self.assertRegex(str(rows["CoreKit"]["reason"]), r"^not measured: package tests failed")
            for package in set(GRAPH_PACKAGES) - {"Networking", "Models", "AuthKit", "CoreKit"}:
                with self.subTest(package=package):
                    self.assertFalse(rows[package]["measured"])
                    self.assertEqual(
                        rows[package]["reason"], "not measured: not in this shard (shard-1)"
                    )

            markdown = run.markdown.read_text(encoding="utf-8")
            table_rows = re.findall(r"(?m)^\| ([A-Za-z]+) \|", markdown)
            self.assertEqual(sorted(set(table_rows) - {"Package"}), GRAPH_PACKAGES)
            self.assertEqual(len([name for name in table_rows if name != "Package"]), 19)
            self.assertIn("| Networking | 70.0% |", markdown)
            self.assertIn("| Models | not measured: ", markdown)
            # App and extension targets get no rows while app/UI coverage is off,
            # and the report says so instead of implying it covers them.
            payload = json.loads(run.json_path.read_text(encoding="utf-8"))
            self.assertEqual(payload["app_targets"]["measured"], False)
            self.assertIn("app/UI coverage is not enabled", payload["app_targets"]["reason"])
            self.assertIn("app/UI coverage is not enabled", markdown)
            self.assertTrue(payload["errors"])

    def test_a_missing_or_empty_codecov_json_fails_the_report_step(self) -> None:
        for label, raw in (
            ("empty", b""),
            ("malformed", b"{not json"),
            ("no files", json.dumps({"type": "llvm.coverage.json.export", "data": []}).encode()),
            (
                "no package sources",
                json.dumps(codecov_payload([(sources("CoreKit", "AppError.swift"), 5, 5)])).encode(),
            ),
        ):
            with self.subTest(label=label), tempfile.TemporaryDirectory() as directory:
                run = ReportRun(Path(directory))
                run.add_metrics(metrics_payload("shard-1", {"Networking": "passed"}))
                run.add_codecov("Networking", None, raw=raw)
                completed = run.run()
                self.assertEqual(completed.returncode, 1, completed.stdout + completed.stderr)
                self.assertIn("Networking", completed.stderr)
                rows = run.rows()
                self.assertEqual(sorted(rows), GRAPH_PACKAGES)
                self.assertFalse(rows["Networking"]["measured"])
                self.assertTrue(str(rows["Networking"]["reason"]).startswith("not measured: "))

        with tempfile.TemporaryDirectory() as directory:
            run = ReportRun(Path(directory))
            run.add_metrics(metrics_payload("shard-1", {"Networking": "passed"}, enabled=False))
            completed = run.run()
            self.assertEqual(completed.returncode, 1, completed.stdout + completed.stderr)
            self.assertIn("without --enable-code-coverage", completed.stderr)

    def test_two_shards_aggregate_into_one_row_per_package(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            run = ReportRun(Path(directory))
            run.add_metrics(metrics_payload("shard-1", {"Networking": "passed"}))
            run.add_metrics(metrics_payload("shard-2", {"SyncEngine": "passed"}))
            run.add_codecov("Networking", codecov_payload([(sources("Networking", "A.swift"), 4, 1)]))
            run.add_codecov("SyncEngine", codecov_payload([(sources("SyncEngine", "B.swift"), 8, 8)]))
            completed = run.run()
            self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
            rows = run.rows()
            self.assertEqual(sorted(rows), GRAPH_PACKAGES)
            self.assertEqual(rows["Networking"]["line_percent"], 25.0)
            self.assertEqual(rows["SyncEngine"]["line_percent"], 100.0)
            self.assertEqual(
                rows["Models"]["reason"], "not measured: not in this shard (shard-1, shard-2)"
            )

            run.add_metrics(metrics_payload("shard-3", {"Networking": "passed"}))
            completed = run.run()
            self.assertEqual(completed.returncode, 2, completed.stdout + completed.stderr)
            self.assertIn("more than one shard", completed.stderr)

    def test_no_step_fails_on_a_coverage_value(self) -> None:
        # Behaviour: the report's exit status does not depend on any percentage.
        for covered in (0, 1, 50, 100):
            with self.subTest(covered=covered), tempfile.TemporaryDirectory() as directory:
                run = ReportRun(Path(directory))
                run.add_metrics(metrics_payload("shard-1", {"Networking": "passed"}))
                run.add_codecov(
                    "Networking", codecov_payload([(sources("Networking", "A.swift"), 100, covered)])
                )
                completed = run.run()
                self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
                self.assertEqual(run.rows()["Networking"]["line_percent"], float(covered))

        # The script offers no threshold, and its source compares no percentage.
        help_text = subprocess.run(
            [sys.executable, str(REPORT), "--help"],
            cwd=ROOT,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=60,
            check=True,
        ).stdout
        self.assertNotRegex(help_text, r"(?i)fail[-_]under|threshold|minimum|baseline")
        source = REPORT.read_text(encoding="utf-8")
        self.assertNotRegex(
            source, r"(?i)(percent|covered|ratio)\w*\s*[<>]=?\s*[0-9]|[0-9]\s*[<>]=?\s*\w*(percent|ratio)"
        )

        # No workflow line has the shape of a coverage gate, and nothing is allowed to fail softly.
        for workflow in sorted((ROOT / ".github/workflows").glob("*.yml")):
            for number, line in enumerate(workflow.read_text(encoding="utf-8").splitlines(), 1):
                with self.subTest(workflow=workflow.name, line=number):
                    self.assertNotRegex(line, GATE_PATTERN)
        job = job_block("package-tests")
        for name in ("Write package coverage report", "Upload package coverage report"):
            self.assertNotIn("continue-on-error", step_block(job, name))

    def test_only_the_known_steps_touch_coverage_and_their_exit_sources_are_pinned(self) -> None:
        # Exhaustive over the workflows: a step that names code coverage is one of
        # COVERAGE_STEPS, so no other step can read a coverage value.
        touching: set[tuple[str, str]] = set()
        for workflow in sorted((ROOT / ".github/workflows").glob("*.yml")):
            for name, body in workflow_steps(workflow.read_text(encoding="utf-8")):
                if CODE_COVERAGE_TOKEN.search(body):
                    touching.add((workflow.name, name))
        self.assertEqual(touching, COVERAGE_STEPS)

        # In the two run steps, every line that can decide the exit status is
        # listed: the report step fails only through coverage_report.py's rc or
        # a missing output, and the shard step only through the runner. A shell
        # test, arithmetic, inline interpreter or extra `status=` is a new
        # source, so this fails on it whatever the comparison looks like.
        job = job_block("package-tests")
        for name, expected in COVERAGE_STEP_EXIT_SOURCES.items():
            with self.subTest(step=name):
                self.assertEqual(exit_sources(run_script(step_block(job, name))), expected)
        for name in ("Upload package coverage report", "Upload package logs on failure"):
            with self.subTest(step=name):
                self.assertNotIn("        run:", step_block(job, name))

    def test_the_report_step_exits_zero_for_every_coverage_value(self) -> None:
        # Behaviour of the committed step script across a sweep of values, two
        # packages at once: the exit status never moves with a percentage.
        script = run_script(step_block(job_block("package-tests"), "Write package coverage report"))
        for networking, models in ((0, 0), (1, 59), (59, 60), (60, 99), (100, 100), (100, 0)):
            with self.subTest(networking=networking, models=models), tempfile.TemporaryDirectory() as raw:
                temp = Path(raw)
                (temp / "package-metrics-s1.json").write_text(
                    json.dumps(metrics_payload("s1", {"Networking": "passed", "Models": "passed"})),
                    encoding="utf-8",
                )
                coverage = temp / "package-coverage-s1"
                coverage.mkdir()
                for package, covered in (("Networking", networking), ("Models", models)):
                    (coverage / f"{package}.codecov.json").write_text(
                        json.dumps(codecov_payload([(sources(package, "A.swift"), 100, covered)])),
                        encoding="utf-8",
                    )
                summary = temp / "summary.md"
                environment = os.environ.copy()
                environment.update(
                    {"RUNNER_TEMP": str(temp), "SHARD": "s1", "GITHUB_STEP_SUMMARY": str(summary)}
                )
                result = subprocess.run(
                    ["bash", "-c", script],
                    cwd=ROOT,
                    env=environment,
                    text=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    timeout=120,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stdout)
                written = summary.read_text(encoding="utf-8")
                self.assertIn(f"| Networking | {float(networking):.1f}% |", written)
                self.assertIn(f"| Models | {float(models):.1f}% |", written)

    def test_the_runner_exit_and_statuses_do_not_move_with_coverage(self) -> None:
        # Invariant 9 for the shard runner: the same packages give the same exit
        # code, statuses and coverage records whatever percentage the codecov
        # JSON carries (file, totals, functions and regions all set to it).
        for failing, expected_rc in (([], 0), (["Models"], 1)):
            for percent in (0, 10, 59, 60, 99, 100):
                with self.subTest(failing=failing, percent=percent), tempfile.TemporaryDirectory() as raw:
                    directory = Path(raw)
                    coverage_dir = directory / "coverage"
                    completed = run_runner(
                        directory,
                        ["Networking", "Models"],
                        ["--enable-code-coverage", "--coverage-dir", str(coverage_dir)],
                        codecov_percent=percent,
                        failing=failing,
                    )
                    self.assertEqual(completed.returncode, expected_rc, completed.stderr)
                    metrics = json.loads((directory / "metrics.json").read_text(encoding="utf-8"))
                    results = {result["package"]: result for result in metrics["results"]}
                    self.assertEqual(results["Networking"]["status"], "passed")
                    self.assertEqual(
                        results["Models"]["status"], "failed" if failing else "passed"
                    )
                    self.assertEqual(metrics["failed_packages"], failing)
                    for package in ("Networking", "Models"):
                        self.assertIsNone(results[package]["coverage"]["error"])
                        # The planted value reached the runner untouched.
                        copied = json.loads(
                            (coverage_dir / f"{package}.codecov.json").read_text(encoding="utf-8")
                        )
                        self.assertEqual(copied["data"][0]["totals"]["lines"]["percent"], percent)
                    self.assertNotIn("coverage", completed.stderr.lower())

        # The runner reads no coverage value: its only JSON parses are the
        # --packages-json argument and package-durations.json, and its source
        # names no percentage, totals, threshold or baseline.
        source = RUNNER.read_text(encoding="utf-8")
        self.assertEqual(
            re.findall(r"json\.loads?\([^\n]*", source),
            ["json.loads(raw)", 'json.loads(path.read_text(encoding="utf-8"))'],
        )
        self.assertNotRegex(
            source,
            r"(?i)\b(\w*percent\w*|totals|covered|ratio|threshold|baseline|fail[-_]under|"
            r"min(imum)?[-_ ]?coverage)\b",
        )

    def test_no_coverage_baseline_or_threshold_file_exists(self) -> None:
        # OD-28: coverage is not a ratchet, so no baseline, threshold, floor or
        # ratchet file for it exists anywhere in the working tree (tracked or
        # untracked and not ignored). Under scripts/, .github/ and the repository
        # root, the only coverage-named files are the report and its tests.
        listed = subprocess.run(
            ["git", "ls-files", "--cached", "--others", "--exclude-standard"],
            cwd=ROOT, text=True, stdout=subprocess.PIPE, check=True,
        ).stdout.splitlines()
        present = [path for path in listed if (ROOT / path).exists()]
        gate_words = r"(baseline|threshold|floor|ratchet|minimum|fail[-_]?under)"
        self.assertEqual(
            [
                path for path in present
                if re.search(rf"(?i)(cover|codecov).*{gate_words}|{gate_words}.*(cover|codecov)", path)
            ],
            [],
        )
        ci_paths = [
            path for path in present
            if path.startswith(("scripts/", ".github/")) or "/" not in path
        ]
        self.assertEqual(
            sorted(path for path in ci_paths if re.search(r"(?i)cover|codecov", path)),
            [
                "scripts/ci/coverage_report.py",
                "scripts/tests/test_ci_contract_fixture_coverage.py",
                "scripts/tests/test_ci_coverage.py",
            ],
        )


if __name__ == "__main__":
    unittest.main()
