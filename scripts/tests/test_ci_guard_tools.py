#!/usr/bin/env python3
"""A guard that cannot run its search tool must fail, not pass.

`scripts/verify-wp-id-01a-identity-boundaries.sh` and `scripts/refresh-fixtures.sh`
search with ripgrep. Without `rg` on PATH each must stop with exit 69 and one
message naming `rg`, before any clause reports PASS. And an `rg` that fails
(exit status 2 or more) must fail the identity-boundary clause it serves,
never read as "no match".

The scripts run with a PATH built here: every other tool they need before the
`rg` check, and no `rg` (or a stand-in `rg` with a fixed exit status).
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
IDENTITY = ROOT / "scripts/verify-wp-id-01a-identity-boundaries.sh"
REFRESH = ROOT / "scripts/refresh-fixtures.sh"
BASH = shutil.which("bash") or "/bin/bash"
MISSING_TOOL_EXIT = 69
# Every command refresh-fixtures.sh requires before and after `rg`, plus what
# both scripts call on the way to the check.
OTHER_TOOLS = ("dirname", "cmp", "git", "jq", "npm", "python3", "shasum")
RG_FAILED = re.compile(r"^ERROR: .+ \(rg exited 2; the search failed\)$", re.MULTILINE)
FILE_CLAUSE_PASS = "PASS: mutable UserIdBox identity bridge is absent"


def tool_directory(root: Path, rg_exit: int | None) -> Path:
    """A PATH directory with every other tool, and either no rg or a stand-in."""

    bin_dir = root / "bin"
    bin_dir.mkdir()
    for tool in OTHER_TOOLS:
        real = shutil.which(tool)
        target = bin_dir / tool
        if real:
            target.symlink_to(real)
        else:
            # Only its presence is checked before the rg precondition.
            target.write_text(f"#!/bin/sh\necho 'stand-in {tool}' >&2\nexit 127\n")
            target.chmod(0o755)
    if rg_exit is not None:
        fake = bin_dir / "rg"
        fake.write_text(f"#!/bin/sh\necho 'rg: stand-in failure' >&2\nexit {rg_exit}\n")
        fake.chmod(0o755)
    return bin_dir


def run_guard(script: Path, bin_dir: Path, root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    environment = {
        "PATH": str(bin_dir),
        "HOME": str(root),
        "LC_ALL": "C",
        # refresh-fixtures.sh must never reach a real backend checkout here.
        "CHAPTERFLOW_BACKEND_REPO": str(root / "no-backend-checkout"),
    }
    return subprocess.run(
        [BASH, str(script), *args],
        cwd=ROOT,
        env=environment,
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        timeout=120,
    )


def rg_clause_count() -> int:
    source = IDENTITY.read_text(encoding="utf-8")
    return len(re.findall(r"(?m)^(?:reject|require)_pattern \\$", source))


class RipgrepGuardTests(unittest.TestCase):
    def test_rg_guards_fail_closed_without_rg(self) -> None:
        for script, args in ((IDENTITY, ()), (REFRESH, ("--check",))):
            with self.subTest(script=script.name), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                bin_dir = tool_directory(root, rg_exit=None)
                self.assertIsNone(shutil.which("rg", path=str(bin_dir)))
                result = run_guard(script, bin_dir, root, *args)
                self.assertEqual(result.returncode, MISSING_TOOL_EXIT, result.stdout)
                self.assertRegex(result.stdout, r"required command not found: rg\b")
                self.assertNotIn("PASS:", result.stdout)
                self.assertNotIn("ERROR:", result.stdout)

    def test_identity_guard_fails_when_rg_itself_fails(self) -> None:
        clauses = rg_clause_count()
        self.assertGreater(clauses, 10)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            result = run_guard(IDENTITY, tool_directory(root, rg_exit=2), root)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(len(RG_FAILED.findall(result.stdout)), clauses, result.stdout)
        passes = [line for line in result.stdout.splitlines() if line.startswith("PASS:")]
        # The one clause that checks a file path, not a search, may still pass.
        self.assertEqual(passes, [FILE_CLAUSE_PASS])

    def test_identity_guard_reads_rg_exit_1_as_no_match(self) -> None:
        # Control for the case above: a script that failed every clause
        # whatever rg said would pass it, so exit 1 must still mean "no match".
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            result = run_guard(IDENTITY, tool_directory(root, rg_exit=1), root)
        source = IDENTITY.read_text(encoding="utf-8")
        rejects = len(re.findall(r"(?m)^reject_pattern \\$", source))
        requires = len(re.findall(r"(?m)^require_pattern \\$", source))
        output = result.stdout
        self.assertEqual(RG_FAILED.findall(output), [])
        self.assertEqual(
            len([line for line in output.splitlines() if line.startswith("PASS:")]),
            rejects + 1,
        )
        self.assertEqual(
            len([line for line in output.splitlines() if line.startswith("ERROR:")]),
            requires,
        )
        self.assertEqual(result.returncode, 1 if requires else 0)


if __name__ == "__main__":
    unittest.main()
