#!/usr/bin/env python3
"""Guard tools that must fail rather than pass without measuring.

A guard that cannot run its search tool must fail, not pass.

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


WARNINGS_LANE = ROOT / "scripts/release-package-warnings.sh"
# A stand-in xcodebuild. The lane runs it from the package directory; it
# prints one compile command per module under Sources/ (with
# -suppress-warnings when the package holds a `suppressed` marker), then every
# line of `warnings.txt` as the compiler would, located at an absolute path
# under the package (a line starting with "/" or "@" is printed as is).
FAKE_XCODEBUILD = """#!/bin/bash
set -euo pipefail
root="$(pwd -P)"
extra=""
[[ -f suppressed ]] && extra=" -suppress-warnings"
for module in Sources/*/; do
    name="$(basename "$module")"
    echo "SwiftCompile normal arm64 Compiling ${name}"
    echo "    builtin-Swift-Compilation -- /usr/bin/swiftc -module-name ${name}${extra} -c"
done
if [[ -f warnings.txt ]]; then
    while IFS= read -r line; do
        case "$line" in
            /* | @*) echo "$line" ;;
            *) echo "${root}/${line}" ;;
        esac
    done < warnings.txt
fi
echo "** BUILD SUCCEEDED **"
"""


class ReleasePackageWarningLaneTests(unittest.TestCase):
    """The lane's counting, run against a stand-in xcodebuild in a fake tree.

    Nothing else exercises how the lane parses a build log, so a parser change
    that counted nothing would read as "IMPROVED" and exit 0. These cases fix
    the parse: planted located warnings are counted per package, exactly and
    once each, and a count above the baseline fails the lane naming the
    package.
    """

    def make_tree(self, root: Path, baseline: dict[str, int]) -> Path:
        repo = root / "repo"
        (repo / "scripts").mkdir(parents=True)
        shutil.copy2(WARNINGS_LANE, repo / "scripts" / WARNINGS_LANE.name)
        (repo / "scripts/release-package-warnings-baseline.txt").write_text(
            "# test baseline\n"
            + "".join(f"{name} {count}\n" for name, count in baseline.items()),
            encoding="utf-8",
        )
        for name in baseline:
            source = repo / "Packages" / name / "Sources" / name
            source.mkdir(parents=True)
            (source / f"{name}.swift").write_text("public let x = 1\n", encoding="utf-8")
            (repo / "Packages" / name / "Package.swift").write_text(
                "// swift-tools-version: 6.0\n", encoding="utf-8"
            )
        bin_dir = root / "bin"
        bin_dir.mkdir()
        fake = bin_dir / "xcodebuild"
        fake.write_text(FAKE_XCODEBUILD, encoding="utf-8")
        fake.chmod(0o755)
        (root / "tmp").mkdir()
        return repo

    def plant(self, repo: Path, package: str, *lines: str) -> None:
        with (repo / "Packages" / package / "warnings.txt").open("a", encoding="utf-8") as out:
            for line in lines:
                out.write(line + "\n")

    def run_lane(self, repo: Path) -> subprocess.CompletedProcess[str]:
        root = repo.parent
        return subprocess.run(
            [BASH, str(repo / "scripts" / WARNINGS_LANE.name)],
            cwd=repo,
            env={
                "PATH": f"{root / 'bin'}:/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME": str(root),
                "TMPDIR": str(root / "tmp"),
                "LC_ALL": "C",
            },
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=120,
        )

    def test_planted_located_warnings_are_counted_per_package(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = self.make_tree(Path(directory), {"Alpha": 2, "Beta": 0})
            planted = "Sources/Alpha/Alpha.swift:1:12: warning: planted one"
            self.plant(
                repo,
                "Alpha",
                planted,
                planted,  # an identical line is one warning
                "Sources/Alpha/Alpha.swift:1:1: warning: planted two",
                "Sources/Alpha/Alpha.swift: warning: no location, not counted",
            )
            result = self.run_lane(repo)
        output = result.stdout
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("measured Alpha: 2 warning(s)", output)
        self.assertIn("measured Beta: 0 warning(s)", output)
        self.assertRegex(output, r"(?m)^  ok +Alpha: 2$")
        self.assertNotIn("IMPROVED", output)

    def test_a_planted_warning_above_the_baseline_fails_naming_its_package(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = self.make_tree(Path(directory), {"Alpha": 2, "Beta": 0})
            self.plant(
                repo,
                "Alpha",
                "Sources/Alpha/Alpha.swift:1:12: warning: planted one",
                "Sources/Alpha/Alpha.swift:1:1: warning: planted two",
            )
            self.plant(repo, "Beta", "Sources/Beta/Beta.swift:1:5: warning: W0-RECONCILE planted")
            result = self.run_lane(repo)
        output = result.stdout
        self.assertEqual(result.returncode, 1, output)
        self.assertIn("measured Beta: 1 warning(s)", output)
        self.assertRegex(output, r"(?m)^  FAIL +Beta: 1 \(baseline 0\) — new Release warnings$")
        self.assertRegex(output, r"(?m)^  ok +Alpha: 2$")

    def test_macro_buffer_warnings_count_and_unattributable_ones_fail(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = self.make_tree(Path(directory), {"Alpha": 1})
            self.plant(
                repo,
                "Alpha",
                "@__swiftmacro_5Alpha7Preview_.swift:3:9: warning: planted in a macro buffer",
            )
            counted = self.run_lane(repo)
            self.plant(repo, "Alpha", "/elsewhere/Other.swift:2:3: warning: not Alpha's")
            foreign = self.run_lane(repo)
        self.assertEqual(counted.returncode, 0, counted.stdout)
        self.assertIn("measured Alpha: 1 warning(s)", counted.stdout)
        self.assertNotEqual(foreign.returncode, 0, foreign.stdout)
        self.assertIn("located warnings outside the package", foreign.stdout)

    def test_a_module_compiled_only_with_suppressed_warnings_is_not_a_zero(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = self.make_tree(Path(directory), {"Alpha": 3})
            (repo / "Packages/Alpha/suppressed").write_text("", encoding="utf-8")
            result = self.run_lane(repo)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("not compiled with warnings visible", result.stdout)
        self.assertNotIn("IMPROVED", result.stdout)
        self.assertNotIn("measured Alpha", result.stdout)


if __name__ == "__main__":
    unittest.main()
