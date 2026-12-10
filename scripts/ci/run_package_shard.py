#!/usr/bin/env python3
"""Run a validated package shard with per-package timing, bounds and failure logs.

Each package's test phase runs under a finite wall-clock bound (CL-154):

    bound = max(FLOOR_SECONDS, MULTIPLIER * base_seconds)

where ``base_seconds`` is the package's ``p50_seconds`` in the committed
``scripts/ci/package-durations.json``, or ``unmeasured_default_seconds`` for a
package listed in ``unmeasured_packages``. A package the file does not name has
no bound and the shard refuses to start (unknown is not empty).

The build phase first runs ``swift build --build-tests`` on the same scratch
path under its own finite bound, derived from the committed cold-run evidence.
The test phase runs with ``--skip-build``; the shard budget clamps both phases.

``swift test`` starts in a new session (its own process group). When the bound
expires, the runner sends SIGTERM to the whole group, waits KILL_GRACE_SECONDS,
then sends SIGKILL to the group, so neither ``swift-build`` nor ``xctest``
outlives the runner. The output reader runs on its own thread, so a silent hung
child cannot block the deadline. The package is recorded ``timed_out`` with its
bound and elapsed time, and the next package starts. A runner stopped by
SIGTERM, SIGINT or SIGHUP (a cancelled job) kills the running package's group
before it exits; only an uncatchable SIGKILL of the runner itself can orphan it.

``--budget-seconds`` clamps each package's bound to the time left in the shard
(Invariant 4). Once the budget is spent, every package not yet started is
recorded ``timed_out`` with ``timeout_reason: shard_budget_exhausted`` and
``started: false``; it never reads as a pass or as unreported.

Test and demo override: setting ``CF_SHARD_PACKAGE_BOUND_SECONDS`` to a positive
finite number of seconds replaces every package's bound (the budget clamp still
applies). CI never sets it.

Coverage (CL-178, informational only, OD-28): ``--enable-code-coverage`` passes
the flag to every ``swift test`` and requires ``--coverage-dir``. After each
package that ran to completion (passed or failed), the runner asks
``swift test --show-codecov-path`` for the same package and scratch path, under
CODECOV_PATH_BOUND_SECONDS, and copies that codecov JSON to
``<coverage-dir>/<package>.codecov.json``. What it found, or why it found
nothing, is recorded per package under ``coverage`` in the metrics file.
Coverage collection never changes a package's status or the runner's exit code;
``scripts/ci/coverage_report.py`` turns the copies into the report and fails its
own step on a missing or empty codecov JSON. The build phase also receives the coverage flag so it produces instrumented tests.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Sequence

import plan as ci_plan


# Keep the CL-154 test-bound policy from the original combined lane.
MULTIPLIER = 3.0
FLOOR_SECONDS = 600.0
# Time between SIGTERM and SIGKILL to the package's process group.
KILL_GRACE_SECONDS = 10.0
BOUND_OVERRIDE_ENV = "CF_SHARD_PACKAGE_BOUND_SECONDS"
# `swift test --show-codecov-path` only prints a path (it builds nothing); this
# bounds it so a stuck query cannot hold the shard.
CODECOV_PATH_BOUND_SECONDS = 120.0
STATUSES = ("passed", "failed", "timed_out")

# The package process running now, so a cancelled runner takes its group along.
_ACTIVE_PROCESS: subprocess.Popen[str] | None = None


TEST_COUNT_PATTERNS = (
    re.compile(r"Executed\s+(\d+)\s+tests?"),
    re.compile(r"Test run with\s+(\d+)\s+tests?"),
    re.compile(r"\b(\d+)\s+tests? passed\b"),
)


def parse_test_count(output: str) -> int | None:
    values = [
        int(match.group(1))
        for pattern in TEST_COUNT_PATTERNS
        for match in pattern.finditer(output)
    ]
    return max(values) if values else None


def parse_packages(raw: str) -> list[str]:
    try:
        packages = json.loads(raw)
    except json.JSONDecodeError as error:
        raise ci_plan.PlanError(f"packages must be a JSON array: {error}") from error
    if not isinstance(packages, list) or not packages or not all(
        isinstance(package, str) and package for package in packages
    ):
        raise ci_plan.PlanError("packages must be a nonempty string array")
    if len(packages) != len(set(packages)):
        raise ci_plan.PlanError("package shard contains duplicates")
    return packages


def _positive_seconds(raw: object, name: str) -> float:
    if isinstance(raw, bool) or not isinstance(raw, (int, float, str)):
        raise ci_plan.PlanError(f"{name} must be a positive finite number of seconds")
    try:
        value = float(raw)
    except ValueError as error:
        raise ci_plan.PlanError(
            f"{name} must be a positive finite number of seconds, got {raw!r}"
        ) from error
    if not math.isfinite(value) or value <= 0:
        raise ci_plan.PlanError(
            f"{name} must be a positive finite number of seconds, got {raw!r}"
        )
    return value


def load_durations(root: Path) -> dict[str, object]:
    """The committed duration evidence the bounds derive from, validated."""
    path = root / "scripts/ci/package-durations.json"
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ci_plan.PlanError(f"cannot read package duration evidence: {error}") from error
    if not isinstance(payload, dict):
        raise ci_plan.PlanError("package duration evidence must be a JSON object")
    p50 = payload.get("p50_seconds")
    unmeasured = payload.get("unmeasured_packages")
    if not isinstance(p50, dict) or not p50:
        raise ci_plan.PlanError("package duration evidence has no p50_seconds")
    if not isinstance(unmeasured, list) or not all(
        isinstance(name, str) and name for name in unmeasured
    ):
        raise ci_plan.PlanError("package duration evidence has no unmeasured_packages list")
    for name, value in p50.items():
        _positive_seconds(value, f"p50_seconds[{name}]")
    overlap = sorted(set(p50).intersection(unmeasured))
    if overlap:
        raise ci_plan.PlanError(f"packages both measured and unmeasured: {overlap}")
    if unmeasured:
        _positive_seconds(
            payload.get("unmeasured_default_seconds"), "unmeasured_default_seconds"
        )
    return payload


def package_bound_seconds(package: str, durations: dict[str, object]) -> float:
    """MULTIPLIER x the package's committed duration, never below FLOOR_SECONDS."""
    p50 = durations["p50_seconds"]
    assert isinstance(p50, dict)
    if package in p50:
        base = _positive_seconds(p50[package], f"p50_seconds[{package}]")
    elif package in durations["unmeasured_packages"]:  # type: ignore[operator]
        base = _positive_seconds(
            durations.get("unmeasured_default_seconds"), "unmeasured_default_seconds"
        )
    else:
        raise ci_plan.PlanError(
            f"{package} is neither measured nor listed unmeasured in "
            "scripts/ci/package-durations.json; it has no bound"
        )
    return round(max(FLOOR_SECONDS, MULTIPLIER * base), 1)


def build_bound_seconds(durations: dict[str, object]) -> float:
    evidence = durations.get("cold_build_bound")
    if not isinstance(evidence, dict):
        raise ci_plan.PlanError("package durations have no cold_build_bound evidence")
    samples = evidence.get("observed_lower_bound_seconds")
    if not isinstance(samples, dict) or not samples:
        raise ci_plan.PlanError("cold_build_bound has no measured lower bounds")
    measured = max(_positive_seconds(value, name) for name, value in samples.items())
    multiplier = _positive_seconds(evidence.get("headroom_multiplier"), "headroom_multiplier")
    return _positive_seconds(round(measured * multiplier, 1), "build bound")


def bound_override() -> float | None:
    raw = os.environ.get(BOUND_OVERRIDE_ENV)
    if raw is None or raw == "":
        return None
    return _positive_seconds(raw, BOUND_OVERRIDE_ENV)


def _signal_group(pgid: int, signum: int) -> None:
    try:
        os.killpg(pgid, signum)
    except (ProcessLookupError, PermissionError):
        pass


def _stop_group(process: subprocess.Popen[str]) -> None:
    """SIGTERM the package's whole process group, then SIGKILL after a grace."""
    pgid = process.pid
    _signal_group(pgid, signal.SIGTERM)
    try:
        process.wait(timeout=KILL_GRACE_SECONDS)
    except subprocess.TimeoutExpired:
        pass
    # The group id stays reserved while any member lives, so this reaches a
    # grandchild that ignored SIGTERM even after the leader has exited.
    _signal_group(pgid, signal.SIGKILL)
    process.wait()


def _terminate_on_signal(signum: int, _frame: object) -> None:
    """A cancelled runner (SIGTERM/SIGINT/SIGHUP) kills the running package's group."""
    process = _ACTIVE_PROCESS
    if process is not None:
        _signal_group(process.pid, signal.SIGKILL)
    print(
        f"package shard runner stopped by signal {signum}; "
        "the running package's process group was killed",
        file=sys.stderr,
        flush=True,
    )
    raise SystemExit(128 + signum)


def install_signal_handlers() -> None:
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, _terminate_on_signal)


def _read_lines(stream: object, lines: queue.Queue[str | None]) -> None:
    try:
        for line in stream:  # type: ignore[attr-defined]
            lines.put(line)
    finally:
        lines.put(None)


def _result(
    package: str,
    status: str,
    bound: float,
    duration: float,
    log_path: Path,
    *,
    started: bool,
    return_code: int | None,
    test_count: int | None,
    timeout_reason: str | None,
) -> dict[str, object]:
    assert status in STATUSES
    return {
        "package": package,
        "status": status,
        "bound_seconds": bound,
        "duration_seconds": duration,
        "started": started,
        "test_count": test_count,
        "return_code": return_code,
        "timeout_reason": timeout_reason,
        "log": str(log_path),
    }


def unstarted_result(package: str, log_path: Path) -> dict[str, object]:
    """A package the shard budget left no time for: timed out, never a pass."""
    log_path.write_text(
        "package not started: the shard budget was exhausted\n", encoding="utf-8"
    )
    print(f"--- {package}: timed_out (shard budget exhausted; not started) ---", flush=True)
    return _result(
        package,
        "timed_out",
        0.0,
        0.0,
        log_path,
        started=False,
        return_code=None,
        test_count=None,
        timeout_reason="shard_budget_exhausted",
    )


def _codecov_record(
    codecov_json: str | None,
    reported_path: str | None,
    error: str | None,
) -> dict[str, object]:
    return {"codecov_json": codecov_json, "reported_path": reported_path, "error": error}


def collect_codecov(
    root: Path,
    package: str,
    scratch: Path,
    coverage_dir: Path,
    bound_seconds: float,
) -> dict[str, object]:
    """Copy the package's codecov JSON out of the shared scratch path.

    Never raises and never changes the package result: what went wrong is
    recorded as ``error`` for coverage_report.py to report.
    """

    command = [
        "swift",
        "test",
        "--package-path",
        str(root / "Packages" / package),
        "--scratch-path",
        str(scratch),
        "--enable-code-coverage",
        "--show-codecov-path",
    ]
    if bound_seconds <= 0:
        return _codecov_record(None, None, "no time left in the shard budget to collect it")
    try:
        process = subprocess.Popen(
            command,
            cwd=root,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            env=os.environ.copy(),
            start_new_session=True,
        )
    except OSError as error:
        return _codecov_record(None, None, f"swift --show-codecov-path could not start: {error}")
    try:
        output, _ = process.communicate(timeout=bound_seconds)
    except subprocess.TimeoutExpired:
        _signal_group(process.pid, signal.SIGKILL)
        process.communicate()
        return _codecov_record(
            None, None, f"swift --show-codecov-path exceeded its {bound_seconds:.1f}s bound"
        )
    _signal_group(process.pid, signal.SIGKILL)
    if process.returncode != 0:
        return _codecov_record(
            None, None, f"swift --show-codecov-path exited {process.returncode}"
        )
    candidates = [line.strip() for line in output.splitlines() if line.strip().endswith(".json")]
    if not candidates:
        return _codecov_record(None, None, "swift --show-codecov-path printed no JSON path")
    reported = candidates[-1]
    source = Path(reported)
    if not source.is_file():
        return _codecov_record(None, reported, f"codecov JSON missing at {reported}")
    if source.stat().st_size == 0:
        return _codecov_record(None, reported, f"codecov JSON empty at {reported}")
    destination = coverage_dir / f"{package}.codecov.json"
    try:
        shutil.copyfile(source, destination)
    except OSError as error:
        return _codecov_record(None, reported, f"codecov JSON could not be copied: {error}")
    return _codecov_record(str(destination), reported, None)


def run_package(
    root: Path,
    package: str,
    scratch: Path,
    log_path: Path,
    bound_seconds: float,
    timeout_reason: str,
    coverage: bool,
    phase: str,
) -> dict[str, object]:
    command = [
        "swift",
        phase,
        "--package-path",
        str(root / "Packages" / package),
        "--scratch-path",
        str(scratch),
    ]
    if (root / "Packages" / package / "Package.resolved").is_file():
        command.append("--only-use-versions-from-resolved-file")
    if phase == "build":
        command.append("--build-tests")
    else:
        command.extend(("--skip-build", "--parallel"))
    if coverage:
        command.append("--enable-code-coverage")
    started = time.monotonic()
    deadline = started + bound_seconds
    captured: list[str] = []
    timed_out = False
    print(f"--- {phase}: {package} (bound {bound_seconds:.1f}s) ---", flush=True)
    global _ACTIVE_PROCESS
    with log_path.open("w", encoding="utf-8") as log:
        process = _ACTIVE_PROCESS = subprocess.Popen(
            command,
            cwd=root,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
            env=os.environ.copy(),
            start_new_session=True,
        )
        assert process.stdout is not None
        lines: queue.Queue[str | None] = queue.Queue()
        reader = threading.Thread(
            target=_read_lines, args=(process.stdout, lines), daemon=True
        )
        reader.start()
        eof = False
        while not eof:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                timed_out = True
                break
            try:
                line = lines.get(timeout=min(remaining, 1.0))
            except queue.Empty:
                continue
            if line is None:
                eof = True
                break
            print(line, end="", flush=True)
            log.write(line)
            captured.append(line)
        if not timed_out:
            try:
                return_code: int | None = process.wait(
                    timeout=max(deadline - time.monotonic(), 0.001)
                )
            except subprocess.TimeoutExpired:
                timed_out = True
        if timed_out:
            _stop_group(process)
            return_code = process.returncode
        else:
            # Reap any straggler the package left in its group.
            _signal_group(process.pid, signal.SIGKILL)
        reader.join(timeout=5.0)
        while True:
            try:
                line = lines.get_nowait()
            except queue.Empty:
                break
            if line is not None:
                log.write(line)
                captured.append(line)
        _ACTIVE_PROCESS = None
        if timed_out:
            log.write(
                f"\n--- {package}: timed out after its {bound_seconds:.1f}s bound "
                f"({timeout_reason}); process group killed ---\n"
            )
    duration = round(time.monotonic() - started, 1)
    output = "".join(captured)
    if timed_out:
        status = "timed_out"
        test_count = None
    else:
        test_count = parse_test_count(output) if phase == "test" else None
        status = "passed" if return_code == 0 else "failed"
        if status == "passed" and phase == "test" and not test_count:
            status = "failed"
            print(f"{package}: Swift reported no executed tests", file=sys.stderr)
    result = _result(
        package,
        status,
        bound_seconds,
        duration,
        log_path,
        started=True,
        return_code=return_code,
        test_count=test_count,
        timeout_reason=timeout_reason if timed_out else None,
    )
    print(
        f"--- {package} [{phase}]: {status} in {duration:.1f}s (bound {bound_seconds:.1f}s); "
        f"tests={test_count if test_count is not None else 'unreported'} ---",
        flush=True,
    )
    result["phase"] = phase
    return result


def time_left(budget: float | None, started: float, bound: float) -> float:
    if budget is None:
        return bound
    return min(bound, round(budget - (time.monotonic() - started), 1))


def append_summary(results: Sequence[dict[str, object]], shard: str) -> None:
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_path:
        return
    with Path(summary_path).open("a", encoding="utf-8") as stream:
        stream.write(f"### Package shard {shard}\n\n")
        stream.write("| Package | Result | Phase | Duration | Bound | Tests | Timeout reason |\n")
        stream.write("|---|---:|---|---:|---:|---:|---|\n")
        for result in results:
            count = result["test_count"] if result["test_count"] is not None else "unreported"
            reason = result.get("timeout_reason") or ""
            stream.write(
                f"| {result['package']} | {result['status']} | "
                f"{result.get('phase', 'unstarted')} | {result['duration_seconds']}s | {result['bound_seconds']}s | {count} | "
                f"{reason} |\n"
            )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--packages-json", required=True)
    parser.add_argument("--scratch-path", required=True)
    parser.add_argument("--logs-dir", required=True)
    parser.add_argument("--metrics-output", required=True)
    parser.add_argument("--shard", required=True)
    parser.add_argument(
        "--enable-code-coverage",
        action="store_true",
        help=(
            "pass --enable-code-coverage to every swift test and copy each package's "
            "codecov JSON into --coverage-dir (informational; never changes a result)"
        ),
    )
    parser.add_argument(
        "--coverage-dir",
        default=None,
        help="where each package's codecov JSON is copied as <package>.codecov.json",
    )
    parser.add_argument(
        "--budget-seconds",
        type=float,
        default=None,
        help=(
            "wall-clock budget for the whole shard; each package's bound is clamped "
            "to the time left, and packages that get none are recorded timed_out"
        ),
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    arguments = build_parser().parse_args(argv)
    root = ci_plan.repository_root()
    try:
        graph = ci_plan.load_graph(root)
        ci_plan.verify_graph(root, graph)
        allowed = set(ci_plan.testable_packages(root, graph))
        packages = parse_packages(arguments.packages_json)
        invalid = sorted(set(packages) - allowed)
        if invalid:
            raise ci_plan.PlanError(f"shard requested unknown packages: {invalid}")
        durations = load_durations(root)
        build_bound = build_bound_seconds(durations)
        override = bound_override()
        bounds = {
            package: override
            if override is not None
            else package_bound_seconds(package, durations)
            for package in packages
        }
        budget = (
            None
            if arguments.budget_seconds is None
            else _positive_seconds(arguments.budget_seconds, "--budget-seconds")
        )
        coverage = bool(arguments.enable_code_coverage)
        if coverage and not arguments.coverage_dir:
            raise ci_plan.PlanError("--enable-code-coverage requires --coverage-dir")
        if arguments.coverage_dir and not coverage:
            raise ci_plan.PlanError("--coverage-dir requires --enable-code-coverage")
    except ci_plan.PlanError as error:
        print(f"package shard error: {error}", file=sys.stderr)
        return 2

    scratch = Path(arguments.scratch_path)
    logs = Path(arguments.logs_dir)
    metrics = Path(arguments.metrics_output)
    scratch.mkdir(parents=True, exist_ok=True)
    logs.mkdir(parents=True, exist_ok=True)
    metrics.parent.mkdir(parents=True, exist_ok=True)
    coverage_dir = Path(arguments.coverage_dir) if coverage else None
    if coverage_dir is not None:
        coverage_dir.mkdir(parents=True, exist_ok=True)

    install_signal_handlers()
    shard_started = time.monotonic()
    results: list[dict[str, object]] = []
    for package in packages:
        log_path = logs / f"{package}.log"
        build_seconds = time_left(budget, shard_started, build_bound)
        if build_seconds <= 0:
            result = unstarted_result(package, log_path)
        else:
            build = run_package(
                root, package, scratch, logs / f"{package}-build.log",
                build_seconds, "build_bound", coverage, "build",
            )
            test_seconds = time_left(budget, shard_started, bounds[package])
            if build["status"] != "passed":
                result = build
            else:
                if test_seconds <= 0:
                    result = unstarted_result(package, log_path)
                    result["phase"] = "test"
                else:
                    reason = "shard_budget" if test_seconds < bounds[package] else "package_bound"
                    result = run_package(
                        root, package, scratch, log_path, test_seconds, reason, coverage, "test",
                    )
                result["build"] = build
        if coverage_dir is not None:
            if result["status"] == "timed_out" or result.get("phase") == "build":
                # A build failure or timeout could not export coverage.
                result["coverage"] = _codecov_record(None, None, None)
            else:
                collect_bound = CODECOV_PATH_BOUND_SECONDS
                if budget is not None:
                    collect_bound = min(
                        collect_bound, round(budget - (time.monotonic() - shard_started), 1)
                    )
                result["coverage"] = collect_codecov(
                    root, package, scratch, coverage_dir, collect_bound
                )
        results.append(result)

    timed_out = [str(r["package"]) for r in results if r["status"] == "timed_out"]
    failed = [str(r["package"]) for r in results if r["status"] == "failed"]
    payload = {
        "schema_version": 1,
        "shard": arguments.shard,
        "requested_packages": packages,
        "executed_packages": [result["package"] for result in results],
        "results": results,
        "failed_packages": failed,
        "timed_out_packages": timed_out,
        "coverage": {
            "enabled": coverage,
            "dir": str(coverage_dir) if coverage_dir is not None else None,
        },
        "bound_policy": {
            "multiplier": MULTIPLIER,
            "floor_seconds": FLOOR_SECONDS,
            "build_bound_seconds": build_bound,
            "kill_grace_seconds": KILL_GRACE_SECONDS,
            "budget_seconds": budget,
            "override_seconds": override,
        },
        "total_duration_seconds": round(
            time.monotonic() - shard_started, 1
        ),
        "reported_test_count": sum(
            int(result["test_count"])
            for result in results
            if result["test_count"] is not None
        ),
    }
    metrics.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    append_summary(results, arguments.shard)

    if payload["executed_packages"] != packages:
        print("requested and executed package lists differ", file=sys.stderr)
        return 2
    if failed:
        print(f"failed packages: {', '.join(failed)}", file=sys.stderr)
    if timed_out:
        print(f"timed out packages: {', '.join(timed_out)}", file=sys.stderr)
    if failed or timed_out:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
