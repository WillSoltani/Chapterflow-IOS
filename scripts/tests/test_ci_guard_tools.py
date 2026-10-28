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
import plistlib
import re
import shutil
import subprocess
import sys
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


# A stand-in for ripgrep that keeps its documented exit status (ripgrep's
# manual, EXIT STATUS): 0 on a match, 1 on none, 2 on an error such as a
# missing path, "unless ripgrep was run with -q/--quiet and a match was
# found". It lets the case below run where rg is not installed.
FAKE_RG = r"""#!__PYTHON__
import re, sys
from pathlib import Path
args = sys.argv[1:]
quiet = files_only = False
globs, rest = [], []
index = 0
while index < len(args):
    arg = args[index]
    if arg in ("-q", "--quiet"):
        quiet = True
    elif arg in ("-l", "--files-with-matches"):
        files_only = True
    elif arg in ("-n", "-c"):
        pass
    elif arg == "--glob":
        index += 1
        globs.append(args[index])
    else:
        rest.append(arg)
    index += 1
pattern = re.compile(rest[0].replace("[[:space:]]", r"\s"))
error = matched = False
for raw in rest[1:]:
    path = Path(raw)
    if not path.exists():
        print(f"rg: {raw}: No such file or directory (os error 2)", file=sys.stderr)
        error = True
        continue
    files = [path] if path.is_file() else sorted(path.rglob("*.swift"))
    for file in files:
        for number, line in enumerate(file.read_text().splitlines(), start=1):
            if pattern.search(line):
                matched = True
                if files_only:
                    print(file)
                    break
                if not quiet:
                    print(f"{file}:{number}:{line}")
if quiet and matched:
    sys.exit(0)
sys.exit(2 if error else (0 if matched else 1))
"""
WIDGET_CLAUSE = "quarantined widgets show an explicit unavailable state"
WIDGET_FILES = (
    "ContinueReadingWidget.swift",
    "StreakWidget.swift",
    "ProgressRingWidget.swift",
    "NextReviewWidget.swift",
)


class IdentityRequireClauseTests(unittest.TestCase):
    """A require clause over several paths must fail when one is missing.

    `rg -q` exits 0 as soon as one path matches, even when another scanned
    path does not exist, so a clause whose file was deleted would still read
    PASS. The script is copied into a fake tree holding only the four widget
    files that one clause scans (every other clause fails there, which is
    not what these cases look at).
    """

    def rg_variants(self, root: Path) -> list[tuple[str, Path]]:
        stand_in = root / "stand-in-bin"
        stand_in.mkdir()
        fake = stand_in / "rg"
        fake.write_text(FAKE_RG.replace("__PYTHON__", sys.executable), encoding="utf-8")
        fake.chmod(0o755)
        variants = [("stand-in rg", stand_in)]
        real = shutil.which("rg")
        if real:
            real_bin = root / "real-bin"
            real_bin.mkdir()
            (real_bin / "rg").symlink_to(real)
            variants.append(("real rg", real_bin))
        return variants

    def run_clause(self, root: Path, bin_dir: Path, present: tuple[str, ...]) -> list[str]:
        repo = root / f"repo-{bin_dir.name}-{len(present)}"
        (repo / "scripts").mkdir(parents=True)
        shutil.copy2(IDENTITY, repo / "scripts" / IDENTITY.name)
        widgets = repo / "ChapterflowWidgets"
        widgets.mkdir()
        for name in present:
            (widgets / name).write_text(
                "var body: some View { WidgetAccountDataUnavailableView() }\n",
                encoding="utf-8",
            )
        result = subprocess.run(
            [BASH, str(repo / "scripts" / IDENTITY.name)],
            cwd=repo,
            env={"PATH": f"{bin_dir}:/usr/bin:/bin", "HOME": str(root), "LC_ALL": "C"},
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=120,
        )
        return [line for line in result.stdout.splitlines() if WIDGET_CLAUSE in line]

    def test_a_require_clause_with_a_missing_path_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for label, bin_dir in self.rg_variants(root):
                with self.subTest(rg=label):
                    all_present = self.run_clause(root, bin_dir, WIDGET_FILES)
                    self.assertEqual(all_present, [f"PASS: {WIDGET_CLAUSE}"])
                    one_missing = self.run_clause(root, bin_dir, WIDGET_FILES[:3])
                    self.assertEqual(
                        one_missing,
                        [f"ERROR: {WIDGET_CLAUSE} (rg exited 2; the search failed)"],
                    )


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



STOREKIT_GUARD = ROOT / "scripts/storekit-config-guard.sh"


def make_bundle(
    root: Path,
    name: str = "ChapterFlow.app",
    *,
    info: dict[str, object] | None = None,
    executable: str | None = "ChapterFlow",
) -> Path:
    """A synthetic built bundle: an Info.plist (binary, as Xcode writes it) and
    the executable it names. `info=None` writes no Info.plist; `executable=None`
    writes no executable file."""

    bundle = root / name
    bundle.mkdir(parents=True)
    if info is not None:
        with (bundle / "Info.plist").open("wb") as stream:
            plistlib.dump(info, stream, fmt=plistlib.FMT_BINARY)
    if executable is not None:
        binary = bundle / executable
        binary.write_bytes(b"\xcf\xfa\xed\xfe synthetic Mach-O")
        binary.chmod(0o755)
    return bundle


class StoreKitBundleGuardTests(unittest.TestCase):
    """Bundle mode of `scripts/storekit-config-guard.sh` certifies only a built
    bundle (V2-20): a directory with an Info.plist and the executable its
    CFBundleExecutable names. An empty directory or a bundle without its
    executable is unknown, not clean, and the message names what is missing."""

    def run_guard(self, *bundles: Path) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [BASH, str(STOREKIT_GUARD), *map(str, bundles)],
            cwd=ROOT,
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=120,
        )

    def test_an_empty_directory_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / "empty.app"
            bundle.mkdir()
            result = self.run_guard(bundle)
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn(f"{bundle}/Info.plist", result.stdout)
            self.assertIn("missing Info.plist", result.stdout)
            self.assertNotIn("✓", result.stdout)

    def test_an_info_plist_without_its_executable_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bundle = make_bundle(
                Path(directory), info={"CFBundleExecutable": "ChapterFlow"}, executable=None
            )
            result = self.run_guard(bundle)
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn(f"missing executable {bundle}/ChapterFlow", result.stdout)
            self.assertIn("CFBundleExecutable", result.stdout)
            self.assertNotIn("✓", result.stdout)

    def test_an_info_plist_that_names_no_executable_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bundle = make_bundle(
                Path(directory), info={"CFBundleIdentifier": "com.chapterflow.ios"}
            )
            result = self.run_guard(bundle)
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn("Info.plist names no CFBundleExecutable", result.stdout)
            self.assertNotIn("✓", result.stdout)

    def test_an_empty_executable_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bundle = make_bundle(
                Path(directory), info={"CFBundleExecutable": "ChapterFlow"}, executable=None
            )
            (bundle / "ChapterFlow").write_bytes(b"")
            result = self.run_guard(bundle)
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn(f"missing executable {bundle}/ChapterFlow", result.stdout)

    def test_a_full_synthetic_bundle_passes(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bundle = make_bundle(Path(directory), info={"CFBundleExecutable": "ChapterFlow"})
            extension = make_bundle(
                bundle / "PlugIns",
                "ChapterflowWidgets.appex",
                info={"CFBundleExecutable": "ChapterflowWidgets"},
                executable="ChapterflowWidgets",
            )
            self.assertTrue(extension.is_dir())
            result = self.run_guard(bundle)
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn(f"✓ no *.storekit in {bundle} (1 nested bundles scanned)", result.stdout)

    def test_a_storekit_file_inside_a_full_bundle_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bundle = make_bundle(Path(directory), info={"CFBundleExecutable": "ChapterFlow"})
            planted = bundle / "PlugIns/ShareExtension.appex/ChapterFlow.storekit"
            planted.parent.mkdir(parents=True)
            planted.write_text("{}", encoding="utf-8")
            result = self.run_guard(bundle)
            self.assertEqual(result.returncode, 1, result.stdout)
            self.assertIn("StoreKit configuration shipped inside", result.stdout)
            self.assertIn(str(planted), result.stdout)

    def test_every_bundle_is_checked_and_one_incomplete_bundle_fails_the_run(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            good = make_bundle(Path(directory) / "a", info={"CFBundleExecutable": "ChapterFlow"})
            empty = Path(directory) / "b" / "empty.app"
            empty.mkdir(parents=True)
            result = self.run_guard(good, empty)
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn(f"✓ no *.storekit in {good}", result.stdout)
            self.assertIn(f"{empty}/Info.plist", result.stdout)


if __name__ == "__main__":
    unittest.main()
