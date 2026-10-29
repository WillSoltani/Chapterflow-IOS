#!/usr/bin/env python3
"""Turn the package shard's codecov JSONs into one coverage report (CL-178).

Coverage is informational (OD-28: "code coverage is reported but is not a
ratchet"). This script has no threshold and no baseline, and its exit status
never depends on a percentage.

Inputs are what ``scripts/ci/run_package_shard.py --enable-code-coverage``
writes: one or more shard metrics files (``--metrics``, repeatable) and the
directory holding ``<package>.codecov.json`` copies (``--coverage-dir``). The
report has exactly one row per package in ``scripts/ci/package-graph.json``:

- a measured line percentage: the executable lines of the package's own
  ``Packages/<package>/Sources/`` files covered by its own test run (test files,
  dependencies compiled into the run and generated runners are excluded); or
- ``not measured: <reason>``: the package is not in these shards, it timed out,
  or its tests failed before a codecov JSON was exported.

App and extension targets get no rows: app/UI coverage is not enabled in any
lane, and the report says so.

Exit status: 0 = report written; 1 = report written, but a package that ran to
completion has a missing, empty or unusable codecov JSON (a coverage-generation
error, which fails this step and no package result); 2 = unusable input.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path
from typing import Sequence

import plan as ci_plan


SCHEMA_VERSION = 1
APP_TARGETS_REASON = (
    "not measured: app/UI coverage is not enabled in any lane, so the 7 app and "
    "extension targets in `xcodebuild -list` have no rows"
)


class ReportError(Exception):
    """Unusable input (exit 2)."""


def load_json(path: Path, what: str) -> object:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise ReportError(f"cannot read {what} {path}: {error}") from error


def load_shards(paths: Sequence[Path]) -> tuple[list[str], dict[str, tuple[str, dict[str, object]]], list[str]]:
    """Shard names, {package: (shard, result)} and coverage-off errors."""

    shards: list[str] = []
    results: dict[str, tuple[str, dict[str, object]]] = {}
    errors: list[str] = []
    for path in paths:
        payload = load_json(path, "shard metrics")
        if not isinstance(payload, dict) or not isinstance(payload.get("results"), list):
            raise ReportError(f"shard metrics {path} has no results list")
        shard = str(payload.get("shard") or path.stem)
        shards.append(shard)
        coverage = payload.get("coverage")
        if not isinstance(coverage, dict) or coverage.get("enabled") is not True:
            errors.append(f"shard {shard} ran without --enable-code-coverage ({path})")
        for result in payload["results"]:
            if not isinstance(result, dict) or not isinstance(result.get("package"), str):
                raise ReportError(f"shard metrics {path} has a malformed result")
            package = result["package"]
            if package in results:
                raise ReportError(
                    f"{package} is in more than one shard ({results[package][0]}, {shard})"
                )
            results[package] = (shard, result)
    return shards, results, errors


def package_lines(codecov: object, sources_dir: Path) -> tuple[int, int, int]:
    """(source files, executable lines, covered lines) under ``sources_dir``."""

    if not isinstance(codecov, dict):
        raise ValueError("codecov JSON is not an object")
    data = codecov.get("data")
    if not isinstance(data, list) or not data:
        raise ValueError("codecov JSON has no data")
    prefix = os.path.realpath(sources_dir) + os.sep
    files = count = covered = 0
    for export in data:
        if not isinstance(export, dict) or not isinstance(export.get("files"), list):
            raise ValueError("codecov JSON data has no files list")
        for entry in export["files"]:
            filename = entry.get("filename") if isinstance(entry, dict) else None
            if not isinstance(filename, str):
                raise ValueError("codecov JSON has a file without a filename")
            if not os.path.realpath(filename).startswith(prefix):
                continue
            lines = (entry.get("summary") or {}).get("lines")
            if (
                not isinstance(lines, dict)
                or not isinstance(lines.get("count"), int)
                or not isinstance(lines.get("covered"), int)
            ):
                raise ValueError(f"codecov JSON has no line summary for {filename}")
            files += 1
            count += lines["count"]
            covered += lines["covered"]
    if files == 0:
        raise ValueError(f"codecov JSON covers no file under {sources_dir}")
    if count == 0:
        raise ValueError(f"codecov JSON counts no executable line under {sources_dir}")
    return files, count, covered


def unmeasured(package: str, test_status: str, shard: str | None, reason: str) -> dict[str, object]:
    return {
        "package": package,
        "measured": False,
        "line_percent": None,
        "lines_covered": None,
        "lines_total": None,
        "source_files": None,
        "test_status": test_status,
        "shard": shard,
        "reason": f"not measured: {reason}",
    }


def package_row(
    root: Path,
    package: str,
    entry: tuple[str, dict[str, object]] | None,
    coverage_dir: Path,
    shards: Sequence[str],
    errors: list[str],
) -> dict[str, object]:
    if entry is None:
        return unmeasured(package, "not_in_shard", None, f"not in this shard ({', '.join(shards)})")
    shard, result = entry
    status = str(result.get("status"))
    if status == "timed_out":
        return unmeasured(package, status, shard, "package timed out")
    collection = result.get("coverage") if isinstance(result.get("coverage"), dict) else {}
    collection_error = collection.get("error") if isinstance(collection, dict) else None
    path = coverage_dir / f"{package}.codecov.json"
    if status == "failed" and not path.is_file():
        detail = f" ({collection_error})" if collection_error else ""
        return unmeasured(
            package, status, shard, f"package tests failed; no codecov JSON was exported{detail}"
        )
    if status not in ("passed", "failed"):
        errors.append(f"{package}: unknown package status {status!r} in shard {shard}")
        return unmeasured(package, status, shard, f"unknown package status {status!r}")

    problem: str | None = None
    if not path.is_file():
        problem = f"codecov JSON missing ({collection_error or path})"
    elif path.stat().st_size == 0:
        problem = f"codecov JSON empty ({path})"
    else:
        try:
            files, count, covered = package_lines(
                json.loads(path.read_text(encoding="utf-8")),
                root / "Packages" / package / "Sources",
            )
        except (OSError, UnicodeDecodeError, json.JSONDecodeError, ValueError) as error:
            problem = f"codecov JSON unusable ({error})"
    if problem is not None:
        errors.append(f"{package}: {problem}")
        return unmeasured(package, status, shard, problem)
    return {
        "package": package,
        "measured": True,
        "line_percent": round(100.0 * covered / count, 1),
        "lines_covered": covered,
        "lines_total": count,
        "source_files": files,
        "test_status": status,
        "shard": shard,
        "reason": None,
    }


def render_markdown(payload: dict[str, object]) -> str:
    shards = ", ".join(payload["shards"])  # type: ignore[arg-type]
    lines = [
        f"### Package code coverage — {shards}",
        "",
        "Informational only (OD-28): no threshold, no baseline, and no step fails on a value. "
        "Line coverage of each package's own `Sources/` files from its own `swift test` run.",
        "",
        "| Package | Line coverage | Lines covered / executable | Source files | Tests | Shard |",
        "|---|---:|---:|---:|---|---|",
    ]
    for row in payload["packages"]:  # type: ignore[union-attr]
        if row["measured"]:
            coverage = f"{row['line_percent']:.1f}%"
            lines_cell = f"{row['lines_covered']} / {row['lines_total']}"
            files_cell = str(row["source_files"])
        else:
            coverage, lines_cell, files_cell = str(row["reason"]), "", ""
        lines.append(
            f"| {row['package']} | {coverage} | {lines_cell} | {files_cell} | "
            f"{row['test_status']} | {row['shard'] or ''} |"
        )
    measured = sum(1 for row in payload["packages"] if row["measured"])  # type: ignore[union-attr]
    lines += [
        "",
        f"{measured} of {len(payload['packages'])} packages measured.",  # type: ignore[arg-type]
        "",
        f"App and extension targets: {payload['app_targets']['reason']}.",  # type: ignore[index]
    ]
    errors = payload["errors"]
    if errors:
        lines += ["", "**Coverage-generation errors (this step fails; package results are unaffected):**", ""]
        lines += [f"- {error}" for error in errors]  # type: ignore[union-attr]
    return "\n".join(lines) + "\n"


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Write the package code coverage report (markdown and JSON) from shard "
            "metrics and codecov JSONs. Informational only (OD-28)."
        )
    )
    parser.add_argument("--metrics", action="append", required=True, type=Path, help="a shard metrics file (repeatable)")
    parser.add_argument("--coverage-dir", required=True, type=Path, help="the directory of <package>.codecov.json copies")
    parser.add_argument("--markdown-output", required=True, type=Path)
    parser.add_argument("--json-output", required=True, type=Path)
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    arguments = build_parser().parse_args(argv)
    root = ci_plan.repository_root()
    try:
        packages = sorted(ci_plan.load_graph(root))
        shards, results, errors = load_shards(arguments.metrics)
        unknown = sorted(set(results) - set(packages))
        if unknown:
            raise ReportError(f"shard metrics name packages outside the package graph: {unknown}")
    except (ci_plan.PlanError, ReportError) as error:
        print(f"coverage report error: {error}", file=sys.stderr)
        return 2

    rows = [
        package_row(root, package, results.get(package), arguments.coverage_dir, shards, errors)
        for package in packages
    ]
    payload: dict[str, object] = {
        "schema_version": SCHEMA_VERSION,
        "informational": True,
        "shards": shards,
        "packages": rows,
        "app_targets": {"measured": False, "reason": APP_TARGETS_REASON},
        "errors": errors,
    }
    for path in (arguments.markdown_output, arguments.json_output):
        path.parent.mkdir(parents=True, exist_ok=True)
    arguments.json_output.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    arguments.markdown_output.write_text(render_markdown(payload), encoding="utf-8")
    measured = sum(1 for row in rows if row["measured"])
    print(f"coverage report: {measured} of {len(rows)} packages measured -> {arguments.markdown_output}")
    if errors:
        for error in errors:
            print(f"coverage-generation error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
