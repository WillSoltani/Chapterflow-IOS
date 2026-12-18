#!/usr/bin/env python3

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))

import check_repository  # noqa: E402
import run_package_shard  # noqa: E402


class WorkflowSecurityTests(unittest.TestCase):
    DEVELOPMENT_WORKFLOWS = (
        ".github/workflows/pr-v2.yml",
        ".github/workflows/contract-drift.yml",
        ".github/workflows/pr.yml",
    )
    IMMUTABLE_ACTION = re.compile(r"^[0-9a-f]{40}$")
    VERSION_COMMENT = re.compile(r"^v[0-9]+(?:\.[0-9]+){1,2}$")

    @classmethod
    def setUpClass(cls) -> None:
        cls.sources = {
            path: (ROOT / path).read_text(encoding="utf-8")
            for path in cls.DEVELOPMENT_WORKFLOWS
        }

    @staticmethod
    def checkout_step_blocks(source: str) -> list[str]:
        lines = source.splitlines()
        blocks: list[str] = []
        for index, line in enumerate(lines):
            if "uses: actions/checkout@" not in line:
                continue
            start = index
            step_indent = None
            while start >= 0:
                match = re.match(r"^(\s*)-\s+(?:name|uses):", lines[start])
                if match:
                    step_indent = len(match.group(1))
                    break
                start -= 1
            if step_indent is None:
                raise AssertionError("checkout is not inside a recognizable workflow step")
            end = start + 1
            while end < len(lines):
                match = re.match(r"^(\s*)-\s+(?:name|uses):", lines[end])
                if match and len(match.group(1)) == step_indent:
                    break
                end += 1
            blocks.append("\n".join(lines[start:end]))
        return blocks

    def test_fork_and_same_repo_threat_models(self) -> None:
        self.assertEqual(
            set(self.sources),
            {
                ".github/workflows/pr-v2.yml",
                ".github/workflows/contract-drift.yml",
                ".github/workflows/pr.yml",
            },
        )
        combined = "\n".join(self.sources.values())
        for path, source in self.sources.items():
            with self.subTest(path=path, control="permissions"):
                self.assertRegex(source, r"(?m)^permissions:\n  contents: read$")
                self.assertNotRegex(source, r"(?m)^\s*[a-z-]+:\s+write$")
                self.assertNotIn("write-all", source)
            with self.subTest(path=path, control="token-and-runner"):
                self.assertNotIn("secrets.", source)
                self.assertNotIn("self-hosted", source)
                self.assertNotRegex(source, r"(?m)^\s*runs-on:\s*\[.*self-hosted")
            with self.subTest(path=path, control="privileged-trigger"):
                for trigger in (
                    "pull_request_target:",
                    "workflow_run:",
                    "issue_comment:",
                    "repository_dispatch:",
                ):
                    self.assertNotIn(trigger, source)
            with self.subTest(path=path, control="expression-injection"):
                self.assertNotRegex(
                    source,
                    r"\$\{\{\s*github\.event\.(?:pull_request\.)?"
                    r"(?:title|body|head\.label|head\.ref)\s*\}\}",
                )

        required = self.sources[".github/workflows/pr-v2.yml"]
        self.assertRegex(
            required,
            r"types: \[opened, synchronize, reopened, labeled, unlabeled\]",
        )
        self.assertIn("merge_group:\n    types: [checks_requested]", required)
        pull_request_section = required.split("  pull_request:\n", 1)[1].split(
            "  push:\n", 1
        )[0]
        self.assertNotIn("paths:", pull_request_section)
        self.assertIn("'CI / Required'", required)
        self.assertIn(
            "needs: [plan, contract-semantics, lint, package-tests, app-and-ui, "
            "release-build, scheduled-guards]",
            required,
        )
        self.assertIn("if: ${{ always() }}", required)
        self.assertIn("github.event_name != 'pull_request'", required)
        self.assertIn("github.event_name != 'merge_group'", required)
        self.assertIn("actions/cache/restore@", required)
        self.assertIn("actions/cache/save@", required)
        self.assertNotIn("actions/cache@", required)
        self.assertNotIn("actions/download-artifact", combined)
        self.assertEqual(combined.count("if-no-files-found: error"), 6)
        for diagnostic in (
            "ci-plan-diagnostic.txt",
            "lint-diagnostic.txt",
            "package-diagnostic-${SHARD}.txt",
            "app-ui-diagnostic.txt",
            "release-diagnostic.txt",
            "scheduled-guards-diagnostic.txt",
        ):
            self.assertIn(diagnostic, required)
        for release_coupling in ("release.yml", "TestFlight", "App Store", "ASC_KEY_ID"):
            self.assertNotIn(release_coupling, combined)

        legacy = self.sources[".github/workflows/pr.yml"]
        self.assertIn("on:\n  workflow_dispatch:", legacy)
        self.assertNotIn("pull_request:", legacy)

    def test_action_refs_and_credentials(self) -> None:
        external_actions = 0
        checkouts = 0
        for path, source in self.sources.items():
            for line_number, line in enumerate(source.splitlines(), start=1):
                match = re.search(r"\buses:\s*(\S+)(?:\s+#\s*(\S+))?\s*$", line)
                if not match:
                    continue
                action, comment = match.groups()
                if action.startswith("./"):
                    continue
                external_actions += 1
                self.assertIn("@", action, f"{path}:{line_number}")
                _, reference = action.rsplit("@", 1)
                self.assertRegex(reference, self.IMMUTABLE_ACTION, f"{path}:{line_number}")
                self.assertIsNotNone(comment, f"missing version comment at {path}:{line_number}")
                self.assertRegex(
                    comment or "", self.VERSION_COMMENT, f"{path}:{line_number}"
                )
            blocks = self.checkout_step_blocks(source)
            checkouts += len(blocks)
            for block in blocks:
                self.assertIn("persist-credentials: false", block, path)

        self.assertGreater(external_actions, 0)
        self.assertGreater(checkouts, 0)


class RepositoryCheckTests(unittest.TestCase):
    def initialize_git_repository(self, root: Path) -> str:
        subprocess.run(["git", "init", "-q"], cwd=root, check=True)
        subprocess.run(
            ["git", "config", "user.email", "ci-tests@example.invalid"],
            cwd=root,
            check=True,
        )
        subprocess.run(
            ["git", "config", "user.name", "CI Tests"],
            cwd=root,
            check=True,
        )
        (root / "README.md").write_text("# Fixture repository\n", encoding="utf-8")
        return self.commit_all(root, "baseline")

    def commit_all(self, root: Path, message: str) -> str:
        subprocess.run(["git", "add", "-A"], cwd=root, check=True)
        subprocess.run(["git", "commit", "-qm", message], cwd=root, check=True)
        return subprocess.run(
            ["git", "rev-parse", "HEAD"],
            cwd=root,
            check=True,
            text=True,
            stdout=subprocess.PIPE,
        ).stdout.strip()

    def run_real_git_checks(self, root: Path, base: str, head: str) -> None:
        diff = check_repository.ci_plan.resolve_git_diff(root, base, head)
        self.assertFalse(diff.failed)
        check_repository.run_checks(root, diff.paths, diff.merge_base, head)

    def test_markdown_fences(self) -> None:
        self.assertEqual(
            check_repository.check_markdown_fences(
                Path("ok.md"), "```swift\nlet value = 1\n```\n"
            ),
            [],
        )
        self.assertTrue(
            check_repository.check_markdown_fences(
                Path("bad.md"), "```swift\nlet value = 1\n"
            )
        )
        self.assertTrue(
            check_repository.check_markdown_fences(
                Path("bad-close.md"),
                "```swift\nlet value = 1\n```not-a-valid-close\n",
            )
        )
        self.assertTrue(
            check_repository.check_markdown_fences(
                Path("bad-tilde-close.md"),
                "~~~swift\nlet value = 1\n~~~not-a-valid-close\n",
            )
        )
        self.assertTrue(
            check_repository.check_markdown_fences(
                Path("nested-list.md"),
                "- item\n\n    ```swift\n    let value = 1\n",
            )
        )
        self.assertEqual(
            check_repository.check_markdown_fences(
                Path("long-close.md"), "```swift\nlet value = 1\n````\n"
            ),
            [],
        )

    def test_local_markdown_links(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "docs").mkdir()
            (root / "docs/source.md").write_text("source", encoding="utf-8")
            (root / "target.md").write_text("target", encoding="utf-8")
            self.assertEqual(
                check_repository.check_markdown_links(
                    root, "docs/source.md", "[target](../target.md)"
                ),
                [],
            )
            self.assertTrue(
                check_repository.check_markdown_links(
                    root, "docs/source.md", "[missing](../missing.md)"
                )
            )
            self.assertEqual(
                check_repository.check_markdown_links(
                    root,
                    "docs/source.md",
                    "[target][id]\n\n[id]: <../target.md> \"Target\"\n",
                ),
                [],
            )
            self.assertTrue(
                check_repository.check_markdown_links(
                    root,
                    "docs/source.md",
                    "[missing][id]\n\n[id]: ../missing.md\n",
                )
            )
            self.assertTrue(
                check_repository.check_markdown_links(
                    root,
                    "docs/source.md",
                    "[missing][id]\n\n[id]:\n  ../missing.md\n",
                )
            )

            (root / "docs/source.md").write_text(
                "[target][id]\n\n[id]:\n  ../target.md\n", encoding="utf-8"
            )
            incoming = check_repository.check_incoming_links_to_deleted(
                root,
                ["target.md"],
                ["docs/source.md"],
            )
            self.assertTrue(incoming)

            # Code is not a link. `^[…](inflect: true)` is Foundation's
            # inflection markup, which docs/LOCALIZATION.md has to quote.
            for code in (
                "`^[\\(n) card](inflect: true)`",
                "```swift\nText(\"^[\\(n) card](inflect: true)\")\n```\n",
                "~~~\n[missing](../missing.md)\n~~~\n",
            ):
                self.assertEqual(
                    check_repository.check_markdown_links(root, "docs/source.md", code),
                    [],
                    code,
                )
            # …and a real link outside code still fails.
            self.assertTrue(
                check_repository.check_markdown_links(
                    root,
                    "docs/source.md",
                    "```\nfenced\n```\n[missing](../missing.md)\n",
                )
            )

    def test_added_secret_patterns(self) -> None:
        self.assertEqual(
            check_repository.check_added_secrets(
                "+API_KEY = YOUR_PLACEHOLDER_KEY\n"
            ),
            [],
        )
        fake_key = "AKIA" + "A" * 16
        failures = check_repository.check_added_secrets(f"+token={fake_key}\n")
        self.assertTrue(failures)
        disguised = check_repository.check_added_secrets(
            f"+token={fake_key}  # example placeholder\n"
        )
        self.assertTrue(disguised)
        temporary_key = "ASIA" + "A" * 16
        fine_grained = "github_" + "pat_" + "A" * 30
        self.assertTrue(
            check_repository.check_added_secrets(f"+token={temporary_key}\n")
        )
        self.assertTrue(
            check_repository.check_added_secrets(f"+token={fine_grained}\n")
        )

    def test_conflict_markers(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bad.txt").write_text(
                "<<<<<<< HEAD\nleft\n=======\nright\n>>>>>>> branch\n",
                encoding="utf-8",
            )
            self.assertEqual(
                len(check_repository.check_conflict_markers(root, ["bad.txt"])),
                3,
            )

            (root / "plain.txt").write_text(
                "<<<<<<<\nleft\n=======\nright\n>>>>>>>\n",
                encoding="utf-8",
            )
            self.assertEqual(
                len(check_repository.check_conflict_markers(root, ["plain.txt"])),
                3,
            )

    def test_package_test_count_parser(self) -> None:
        self.assertEqual(
            run_package_shard.parse_test_count(
                "Executed 12 tests, with 0 failures\nTest run with 14 tests passed"
            ),
            14,
        )
        self.assertIsNone(run_package_shard.parse_test_count("no test summary"))

    def test_generated_artifacts_are_rejected(self) -> None:
        failures = check_repository.check_generated_artifacts(
            [
                "scripts/ci/__pycache__/plan.cpython-313.pyc",
                "DerivedData/build.log",
                "results/Test.xcresult/Info.plist",
                "artifacts/ChapterFlow.ipa",
                "artifacts/ChapterFlow.xcarchive/Info.plist",
                "artifacts/ChapterFlow.app.dSYM/Contents/Info.plist",
                "artifacts/ChapterFlow.dSYM.zip",
                "artifacts/ChapterFlow.app/Info.plist",
            ]
        )
        self.assertEqual(len(failures), 8)
        self.assertEqual(
            check_repository.check_generated_artifacts(["scripts/ci/plan.py"]),
            [],
        )

    def test_deleted_generated_artifacts_are_not_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            deleted = "scripts/ci/__pycache__/deleted.pyc"
            present = "scripts/ci/__pycache__/present.pyc"
            broken_symlink = "scripts/ci/__pycache__/broken.pyc"
            (root / present).parent.mkdir(parents=True)
            (root / present).write_bytes(b"generated")
            (root / broken_symlink).symlink_to("missing-target")

            self.assertEqual(
                check_repository.check_present_generated_artifacts(root, [deleted]),
                [],
            )
            self.assertEqual(
                len(
                    check_repository.check_present_generated_artifacts(
                        root, [deleted, present, broken_symlink]
                    )
                ),
                2,
            )

    def test_real_git_reference_link_regressions_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            base = self.initialize_git_repository(root)
            (root / "docs").mkdir()
            (root / "docs/source.md").write_text(
                "[missing][id]\n\n[id]:\n  ../missing.md\n",
                encoding="utf-8",
            )
            head = self.commit_all(root, "add broken reference link")
            with self.assertRaises(check_repository.CheckFailure):
                self.run_real_git_checks(root, base, head)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.initialize_git_repository(root)
            (root / "docs").mkdir()
            (root / "target.md").write_text("target\n", encoding="utf-8")
            (root / "docs/source.md").write_text(
                "[target][id]\n\n[id]:\n  ../target.md\n",
                encoding="utf-8",
            )
            base = self.commit_all(root, "add reference target")
            (root / "target.md").unlink()
            head = self.commit_all(root, "delete reference target")
            with self.assertRaises(check_repository.CheckFailure):
                self.run_real_git_checks(root, base, head)

    def test_real_git_malformed_fence_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            base = self.initialize_git_repository(root)
            (root / "bad.md").write_text(
                "```swift\nlet value = 1\n```not-a-valid-close\n",
                encoding="utf-8",
            )
            head = self.commit_all(root, "add malformed fence")
            with self.assertRaises(check_repository.CheckFailure):
                self.run_real_git_checks(root, base, head)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            base = self.initialize_git_repository(root)
            (root / "nested-list.md").write_text(
                "- item\n\n    ```swift\n    let value = 1\n",
                encoding="utf-8",
            )
            head = self.commit_all(root, "add unclosed nested-list fence")
            with self.assertRaises(check_repository.CheckFailure):
                self.run_real_git_checks(root, base, head)

    def test_real_git_xcode_artifacts_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            base = self.initialize_git_repository(root)
            artifacts = root / "artifacts"
            (artifacts / "ChapterFlow.xcarchive").mkdir(parents=True)
            (artifacts / "ChapterFlow.ipa").write_bytes(b"ipa")
            (artifacts / "ChapterFlow.xcarchive/Info.plist").write_text(
                "archive\n", encoding="utf-8"
            )
            head = self.commit_all(root, "add generated Xcode artifacts")
            with self.assertRaises(check_repository.CheckFailure):
                self.run_real_git_checks(root, base, head)


ARCHIVE = ROOT / "docs/archive/codex-upgrade-program"
SUPERSESSION_MAP = ARCHIVE / "SUPERSEDED.md"
# Ids that name different work in the Codex program and in the S-Tier plan
# (`ChapterFlow-S-Tier-Plan/revisions/v0*/work-packages/<id>`). The plan tree is
# outside this repository, so the collision list is fixed here.
COLLIDING_IDS = (
    "WP-ACCOUNT-02",
    "WP-AUTH-02",
    "WP-CONTRACT-02",
    "WP-ENGAGE-01",
    "WP-EXT-01",
    "WP-JOURNEY-01",
)
MAP_TARGET = re.compile(
    r"\bW\d-[A-Z0-9-]+|\bOD-\d+|\bv05 WP-[A-Z0-9-]+|no open issue in the 2026-09-26 audit",
    re.IGNORECASE,
)


def codex_package_ids() -> list[str]:
    ids = []
    for path in sorted(ARCHIVE.glob("workstreams/*/WP-*/package.json")):
        package = json.loads(path.read_text(encoding="utf-8"))
        if package.get("id") != path.parent.name:
            raise AssertionError(f"{path}: id {package.get('id')!r} != directory")
        ids.append(package["id"])
    return ids


def codex_state_ids(prefix: str) -> list[str]:
    source = (ARCHIVE / "CURRENT_STATE.md").read_text(encoding="utf-8")
    pattern = r"`(F-[A-Z][A-Z0-9-]*)`" if prefix == "F" else r"`(D-[A-Z]+-\d+)`"
    return sorted(set(re.findall(pattern, source)))


def supersession_rows() -> dict[str, list[str]]:
    """First cell -> cells, for every table row of the map."""

    rows: dict[str, list[str]] = {}
    for line in SUPERSESSION_MAP.read_text(encoding="utf-8").splitlines():
        if not line.startswith("|") or re.match(r"^\|[-| ]+\|$", line):
            continue
        cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
        if cells[0] in rows:
            raise AssertionError(f"duplicate supersession row: {cells[0]}")
        rows[cells[0]] = cells
    return rows


class CodexArchiveTests(unittest.TestCase):
    def test_codex_archive_supersession_map_is_exhaustive(self) -> None:
        packages = codex_package_ids()
        findings = codex_state_ids("F")
        decisions = codex_state_ids("D")
        # The archive is frozen history, so an enumerator that finds fewer
        # ids has broken, and must not let an empty set pass.
        self.assertEqual((len(packages), len(findings), len(decisions)), (24, 8, 5))

        rows = supersession_rows()
        expected = {f"Codex {pid}" for pid in packages} | set(findings) | set(decisions)
        mapped = {
            key
            for key in rows
            if re.fullmatch(r"Codex WP-[A-Z0-9-]+|F-[A-Z][A-Z0-9-]*|D-[A-Z]+-\d+", key)
        }
        self.assertEqual(sorted(expected - mapped), [], "ids missing from SUPERSEDED.md")
        self.assertEqual(sorted(mapped - expected), [], "SUPERSEDED.md maps unknown ids")
        for key in sorted(expected):
            with self.subTest(row=key):
                self.assertRegex(
                    rows[key][-1],
                    MAP_TARGET,
                    "each row must name a wave package, an OD, a v05 package, "
                    "or 'no open issue in the 2026-09-26 audit'",
                )

        text = re.sub(r"\s+", " ", SUPERSESSION_MAP.read_text(encoding="utf-8"))
        for identifier in COLLIDING_IDS:
            with self.subTest(colliding=identifier):
                self.assertIn(f"Codex {identifier}", text)
                bare = re.findall(
                    rf"(?<!Codex )(?<!v05 )(?<![\w-]){re.escape(identifier)}(?![\w-])",
                    text,
                )
                self.assertEqual(bare, [], f"{identifier} without a Codex/v05 prefix")

    def test_no_live_reference_to_upgrade_tree(self) -> None:
        listed = subprocess.run(
            ["git", "ls-files", "--", "upgrade"],
            cwd=ROOT,
            check=True,
            text=True,
            stdout=subprocess.PIPE,
        ).stdout
        self.assertEqual(listed, "", "the Codex program is tracked outside the archive")
        self.assertFalse((ROOT / "upgrade").exists())

        # Every file under scripts/ and .github/ (workflows, composite actions),
        # tracked or not. The archive lives under docs/, outside this scan.
        live = sorted(
            path
            for directory in ("scripts", ".github")
            for path in (ROOT / directory).rglob("*")
            if path.is_file() and "__pycache__" not in path.parts
        )
        names = {path.relative_to(ROOT).as_posix() for path in live}
        # The scan must reach what it claims to guard.
        for required in (
            ".github/workflows/pr-v2.yml",
            ".github/actions/setup-ios-ci/action.yml",
            "scripts/ci/plan.py",
            "scripts/ci/required_gate.py",
            "scripts/concurrency-ratchet.sh",
            "scripts/lib/lane-guards.sh",
            "scripts/contracts/test_compare_native_contract_surface.py",
            "scripts/tests/test_ci_checks.py",
        ):
            self.assertIn(required, names)
        # Built from pieces so this file, which the scan also reads, does not
        # match its own pattern.
        tree = "up" + "grade/"
        runner = "run" + "_evidence"
        reference = re.compile(
            rf"(?<![\w.-]){re.escape(tree)}"
            rf"|scripts/validation/{runner}\.py"
            rf"|test_up{'grade'}_evidence_runner"
        )
        hits = [
            f"{path.relative_to(ROOT)}:{number}: {line.strip()}"
            for path in live
            for number, line in enumerate(
                path.read_text(encoding="utf-8", errors="replace").splitlines(), start=1
            )
            if reference.search(line)
        ]
        self.assertEqual(hits, [], "files under scripts/ or .github/ reference the archived Codex program")


# `pr.yml` named together with a claim that only the authoritative workflow may
# make, unless the same sentence or table row calls it the legacy fallback.
# The legacy workflow by file name, or by the display name it had while it was
# the required gate (README.md named it that way).
LEGACY_WORKFLOW = re.compile(r"(?<![\w-])pr\.yml\b|PR — Build, Test & Lint")
AUTHORITY_CLAIM = re.compile(
    r"required|authoritative|build & test|every (?:pr\b|pull request)"
    r"|on (?:a |every )?pull requests?|runs on (?:every )?prs?\b|merge gate",
    re.IGNORECASE,
)
LEGACY_WORDING = re.compile(
    r"legacy|fallback|manual[- ]only|manual dispatch|dispatched by hand", re.IGNORECASE
)


def markdown_claim_units(text: str) -> list[tuple[int, str]]:
    """Table rows, and sentences of prose paragraphs, with their first line."""

    units: list[tuple[int, str]] = []
    paragraph: list[str] = []
    start: int | None = None

    def flush() -> None:
        nonlocal paragraph, start
        if paragraph and start is not None:
            joined = " ".join(paragraph)
            for sentence in re.split(r"(?<=[.!?])\s+(?=[A-Z`(*\[])", joined):
                units.append((start, sentence))
        paragraph, start = [], None

    for number, line in enumerate(text.splitlines(), start=1):
        stripped = line.strip().lstrip(">").strip()
        if stripped.startswith("|"):
            flush()
            units.append((number, stripped))
            continue
        if not stripped or stripped.startswith("```"):
            flush()
            continue
        if re.match(r"^(#+ |- |\* |\d+\. )", stripped):
            flush()
        if start is None:
            start = number
        paragraph.append(stripped)
    flush()
    return units


# The two documents that tell a reader what CI / Required does, and the
# paragraphs in them about Native Contract Semantics. A red-state disclosure
# is a paragraph that names the job and the verifier's failure; the trigger
# list is the paragraph that starts with TRIGGER_LIST_LEAD and holds in both
# states, so it must not carry the failure text.
CONTRACT_SEMANTICS_DOCUMENTS = ("AGENTS.md", "docs/ios/SIGNING-AND-RELEASE.md")
CONTRACT_SEMANTICS_FAILURE = "inventory generator changed"
TRIGGER_LIST_LEAD = "When Native Contract Semantics runs"
# A positive control, not documentation: one red-state disclosure paragraph,
# used as the red state only once a committed document carries none
# (root grant S119).
RED_STATE_CONTROL = (
    f"Native Contract Semantics fails with `{CONTRACT_SEMANTICS_FAILURE}`, so "
    "`CI / Required` is red until `contracts/native-ios/v1` is re-pinned."
)


def _raw_paragraphs(text: str) -> list[str]:
    return re.split(r"\n\s*\n", text)


def _flatten(paragraph: str) -> str:
    """One paragraph as a single line, blockquote markers removed."""

    return re.sub(r"\s+", " ", re.sub(r"(?m)^\s*>\s?", "", paragraph)).strip()


def _is_failure_disclosure(paragraph: str) -> bool:
    flat = _flatten(paragraph)
    return "Native Contract Semantics" in flat and CONTRACT_SEMANTICS_FAILURE in flat


def disclosure_problems(text: str, verifier_failing: bool) -> list[str]:
    """While the verifier fails, a disclosure paragraph must name
    CI / Required and contracts/native-ios/v1; once it passes, none may
    remain."""

    disclosures = [
        _flatten(paragraph)
        for paragraph in _raw_paragraphs(text)
        if _is_failure_disclosure(paragraph)
    ]
    if verifier_failing:
        if any(
            "CI / Required" in block and "contracts/native-ios/v1" in block
            for block in disclosures
        ):
            return []
        return [
            "does not disclose that the required Native Contract Semantics job "
            "fails, keeping CI / Required red until contracts/native-ios/v1 is "
            "re-pinned"
        ]
    return ["still says Native Contract Semantics fails"] if disclosures else []


def trigger_list_problems(text: str, required_phrases: tuple[str, ...]) -> list[str]:
    """The paragraph that starts with TRIGGER_LIST_LEAD exists, names every
    phrase in `required_phrases`, and carries no red-state text, so it
    survives the removal of the disclosure once the verifier passes."""

    lists = [
        _flatten(paragraph)
        for paragraph in _raw_paragraphs(text)
        if _flatten(paragraph).startswith(TRIGGER_LIST_LEAD)
    ]
    if not lists:
        return [f"lost the paragraph starting {TRIGGER_LIST_LEAD!r}"]
    problems = []
    for block in lists:
        missing = [phrase for phrase in required_phrases if phrase not in block]
        if missing:
            problems.append(f"trigger list leaves out {missing}")
        if CONTRACT_SEMANTICS_FAILURE in block:
            problems.append("trigger list carries the red-state failure text")
    return problems


def without_failure_disclosures(text: str) -> str:
    """The document as it would read once the verifier passes and the
    red-state disclosure paragraphs are deleted."""

    return "\n\n".join(
        paragraph
        for paragraph in _raw_paragraphs(text)
        if not _is_failure_disclosure(paragraph)
    )


def contract_semantics_trigger_phrases() -> tuple[str, ...]:
    import plan  # noqa: PLC0415 (scripts/ci is on sys.path above)

    forced_modes = sorted(mode for mode in plan.SUPPORTED_MODES if mode != "affected")
    return (
        "`run_contract_semantics`",
        "every force-full plan",
        "push to `main`",
        "merge-queue",
        "nightly",
        "`ci-full`",
        *(f"`{mode}`" for mode in forced_modes),
        "unclassified",
        "`scripts/ci/plan.py`",
    )


class DocumentationTruthTests(unittest.TestCase):
    def test_no_doc_names_legacy_workflow_as_required_gate(self) -> None:
        documents = sorted(
            path
            for path in (ROOT / "docs").rglob("*.md")
            if path.relative_to(ROOT / "docs").parts[0] != "archive"
        ) + [ROOT / "AGENTS.md", ROOT / "README.md"]
        self.assertGreater(len(documents), 20)
        offending = [
            f"{path.relative_to(ROOT)}:{number}: {unit[:200]}"
            for path in documents
            for number, unit in markdown_claim_units(path.read_text(encoding="utf-8"))
            if LEGACY_WORKFLOW.search(unit)
            and AUTHORITY_CLAIM.search(unit)
            and not LEGACY_WORDING.search(unit)
        ]
        self.assertEqual(offending, [], "docs call the manual pr.yml fallback a gate")

        signing = (ROOT / "docs/ios/SIGNING-AND-RELEASE.md").read_text(encoding="utf-8")
        self.assertIn("Require exactly one status check: `CI / Required`.", signing)
        self.assertEqual(
            re.findall(r"(?m)^\s*-\s*`(?:Build & Test|Lint)`\s*$", signing),
            [],
            "the runbook still lists legacy pr.yml jobs as required checks",
        )

        agents = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
        self.assertIn("### CI: \"CI — Required\" is authoritative", agents)

        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        ci_section = readme.split("\n## CI\n", 1)
        self.assertEqual(len(ci_section), 2, "README.md lost its CI section")
        ci_section = ci_section[1].split("\n## ", 1)[0]
        self.assertIn("`CI / Required`", ci_section)
        self.assertIn("`.github/workflows/pr-v2.yml`", ci_section)
        self.assertIn("AGENTS.md", ci_section)

    def test_agents_ci_table_has_a_row_for_every_required_workflow_job(self) -> None:
        # AGENTS.md section 16 describes CI — Required job by job; a job the
        # table leaves out (Lint and Native Contract Semantics once were) is a
        # gate the reader does not know exists.
        workflow = (ROOT / ".github/workflows/pr-v2.yml").read_text(encoding="utf-8")
        jobs = re.findall(r"(?m)^  ([A-Za-z0-9_-]+):\n    name: (.+)$", workflow)
        self.assertGreaterEqual(len(jobs), 8, "pr-v2.yml job parse looks empty")
        expected = {}
        for job_id, name in jobs:
            display = re.sub(r"\s*\(\$\{\{.*\}\}\)$", "", name).strip()
            if display.startswith("${{"):
                # The aggregator's name is an expression; on pull requests
                # and in the merge queue it renders as this check.
                self.assertIn("'CI / Required'", display)
                display = "CI / Required"
            expected[job_id] = display

        agents = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
        table = agents.split("| Job in `pr-v2.yml` |", 1)
        self.assertEqual(len(table), 2, "AGENTS.md section 16 lost its job table")
        first_cells = []
        for line in table[1].splitlines()[1:]:
            if not line.startswith("|"):
                break
            if re.match(r"^\|[-| ]+\|$", line):
                continue
            first_cells.append(line.strip("|").split("|", 1)[0].strip())
        for job_id, display in expected.items():
            with self.subTest(job=job_id):
                self.assertTrue(
                    any(cell.startswith(display) for cell in first_cells),
                    f"AGENTS.md section 16 has no row for job {job_id} ({display})",
                )

    def test_docs_disclose_native_contract_semantics_state(self) -> None:
        # The required Native Contract Semantics job runs exactly this command.
        # While it fails, the two documents that tell a reader what
        # CI / Required does must say so; once it passes they must stop saying
        # it fails.
        result = subprocess.run(
            [
                sys.executable,
                "scripts/contracts/verify_ios_incremental_contract_drift.py",
                "--layer",
                "worktree",
            ],
            cwd=ROOT,
            env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1", "PYTHONHASHSEED": "0"},
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=300,
        )
        if "historical iOS source revision does not exist" in result.stdout:
            # A checkout without the repository's history (a throwaway
            # export) cannot run the verifier at all; CI checks out with
            # fetch-depth 0, so the Plan job always gets a real verdict.
            self.skipTest("the contract verifier needs the full git history")
        failing = result.returncode != 0
        if failing:
            self.assertIn(CONTRACT_SEMANTICS_FAILURE, result.stdout)
        for document in CONTRACT_SEMANTICS_DOCUMENTS:
            text = (ROOT / document).read_text(encoding="utf-8")
            with self.subTest(document=document, verifier_failing=failing):
                self.assertEqual(disclosure_problems(text, failing), [], document)

    def test_contract_semantics_trigger_lists_cover_every_force_full_plan(self) -> None:
        # The disclosure paragraphs once said the job runs on push, merge
        # queue, nightly and full runs, W8's PR "and any pull request that
        # changes product Swift source". The planner selects it on every
        # force-full plan, so a PR touching only a workflow, an unclassified
        # script or a ChapterFlow/ asset, a ci-full label or a benchmark or
        # clean dispatch also runs it. The paragraph that lists the triggers
        # (it starts with TRIGGER_LIST_LEAD and holds in the red and the green
        # state) must name every force-full source and point at the planner.
        import plan  # noqa: PLC0415 (scripts/ci is on sys.path above)

        graph = plan.load_graph(ROOT)

        def selects(paths: list[str], **overrides: object) -> bool:
            arguments = {
                "event": "pull_request",
                "mode": "affected",
                "labels": [],
                **overrides,
            }
            result = plan.create_plan(
                root=ROOT,
                graph=graph,
                changed_files=paths,
                base_sha="a" * 40,
                head_sha="b" * 40,
                merge_base="a" * 40,
                package_override=[],
                ui_override="auto",
                max_shards=2,
                **arguments,
            )
            return bool(result["run_contract_semantics"])

        non_swift_pull_requests = (
            ".github/workflows/pr-v2.yml",
            "scripts/design-lint.sh",
            "ChapterFlow/Assets.xcassets/Contents.json",
            "Packages/CoreKit/Package.swift",
        )
        for path in non_swift_pull_requests:
            with self.subTest(path=path):
                self.assertTrue(selects([path]), f"{path} no longer forces the job")
        self.assertFalse(selects(["docs/README.md"]), "docs-only control selects it")
        self.assertTrue(selects(["docs/README.md"], labels=["ci-full"]))
        forced_modes = [mode for mode in plan.SUPPORTED_MODES if mode != "affected"]
        self.assertEqual(sorted(forced_modes), ["benchmark", "clean", "full"])
        for mode in forced_modes:
            with self.subTest(mode=mode):
                self.assertTrue(
                    selects(["docs/README.md"], event="workflow_dispatch", mode=mode)
                )

        for document in CONTRACT_SEMANTICS_DOCUMENTS:
            text = (ROOT / document).read_text(encoding="utf-8")
            with self.subTest(document=document):
                self.assertEqual(
                    trigger_list_problems(text, contract_semantics_trigger_phrases()),
                    [],
                    f"{document}: the paragraph listing when Native Contract "
                    "Semantics runs",
                )

    def test_contract_semantics_docs_hold_in_red_and_green_states(self) -> None:
        # The disclosure test and the trigger-list test must both pass in the
        # red state (verifier fails, disclosure present) and in the green
        # state (verifier passes, disclosure paragraphs deleted). While the
        # committed document carries a disclosure, both states come from the
        # committed text, not from running the verifier. Once it carries none,
        # the red state is the committed text plus RED_STATE_CONTROL: the red
        # half is then a synthetic positive control of the helpers and the
        # constant and says nothing about the document's wording, and
        # test_docs_disclose_native_contract_semantics_state is the check of
        # the documents against the verifier (root grant S119).
        phrases = contract_semantics_trigger_phrases()
        for document in CONTRACT_SEMANTICS_DOCUMENTS:
            committed = (ROOT / document).read_text(encoding="utf-8")
            if any(_is_failure_disclosure(p) for p in _raw_paragraphs(committed)):
                red = committed
            else:
                red = committed.rstrip("\n") + "\n\n" + RED_STATE_CONTROL + "\n"
            green = without_failure_disclosures(red)
            with self.subTest(document=document, state="red"):
                self.assertEqual(disclosure_problems(red, verifier_failing=True), [])
                self.assertEqual(trigger_list_problems(red, phrases), [])
            with self.subTest(document=document, state="green"):
                self.assertNotEqual(green, red, "no disclosure paragraph to delete")
                self.assertEqual(disclosure_problems(green, verifier_failing=False), [])
                self.assertEqual(trigger_list_problems(green, phrases), [])
            with self.subTest(document=document, state="mismatched"):
                # Deleting the disclosure while the verifier still fails, or
                # keeping it once it passes, is caught.
                self.assertNotEqual(disclosure_problems(green, verifier_failing=True), [])
                self.assertNotEqual(disclosure_problems(red, verifier_failing=False), [])

    def test_concurrency_doc_claims_no_mode_the_ratchet_lacks(self) -> None:
        # docs/concurrency-hatches.md once said the baseline is "lowered only
        # with --update"; the script has no such mode (the baseline is a hand
        # edit it prints, and nothing but review stops a raise).
        script = (ROOT / "scripts/concurrency-ratchet.sh").read_text(encoding="utf-8")
        modes = set(re.findall(r'"\$\{1:-\}" == "(--[a-z-]+)"', script))
        self.assertIn("--print", modes, "concurrency-ratchet.sh mode parse looks empty")
        doc = (ROOT / "docs/concurrency-hatches.md").read_text(encoding="utf-8")
        claimed = {
            mode
            for _, unit in markdown_claim_units(doc)
            if "baseline" in unit.lower()
            for mode in re.findall(r"`(--[a-z-]+)`", unit)
        }
        self.assertEqual(sorted(claimed - modes), [], "doc names a ratchet mode the script lacks")

    def test_agents_baseline_is_the_integration_line(self) -> None:
        # OD-01: the v05 integration line is the line of truth, so section 2
        # must not send a session to a fresh origin/main as its baseline.
        agents = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
        section = agents.split("## 2. Current checkpoint", 1)[1].split("### Line of truth", 1)[0]
        units = [unit for _, unit in markdown_claim_units(section)]
        self.assertTrue(
            any("s-tier-v05-integration" in unit and "baseline" in unit for unit in units),
            "AGENTS.md section 2 does not name the integration line as the baseline",
        )
        for unit in units:
            if "origin/main" in unit:
                with self.subTest(unit=unit[:120]):
                    self.assertIn("merged", unit)

    def test_agents_md_lists_every_local_package(self) -> None:
        agents = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
        match = re.search(
            r"The 19 local packages under `Packages/`:\n\n```text\n(.*?)```",
            agents,
            re.DOTALL,
        )
        self.assertIsNotNone(match, "AGENTS.md section 16 lost its package list")
        listed = set(match.group(1).split())
        packages = {path.parent.name for path in (ROOT / "Packages").glob("*/Package.swift")}
        self.assertEqual(len(packages), 19)
        self.assertEqual(listed, packages)
        self.assertIn("swift test --package-path SharedExtensionKit --parallel", agents)


if __name__ == "__main__":
    unittest.main()
