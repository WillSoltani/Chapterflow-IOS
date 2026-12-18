#!/usr/bin/env python3
"""No ratchet baseline may go up against the merge base (V0-07).

Each test builds a throwaway git repository holding copies of the real ratchet
file shapes, commits a base and a head, and runs the repository check the
`repository` job runs (`check_repository.run_checks` over the real merge-base
diff), so the guard is exercised exactly as CI calls it.

The accessibility custom-action inventory is a two-way sync list, outside the
never-rise rule by the owner's ruling (M19). The fixture keeps a copy so the
tests can prove a rise in it passes while a baseline rise beside it still fails.
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))

import check_repository  # noqa: E402


BASELINES = {
    "scripts/concurrency-hatches-baseline.txt": "45\n",
    "scripts/xcui-concurrency-warnings-baseline.txt": "0\n",
    "scripts/design-lint-baseline.txt": (
        "# design-lint baseline — raw-literal counts per pattern (burn-down ratchet).\n"
        "# Regenerate with: scripts/design-lint.sh --update\n"
        "color_red 69\n"
        "color_literal 0\n"
        "font_system_size 135\n"
    ),
    "scripts/release-package-warnings-baseline.txt": (
        "# release-package-warnings baseline — unique Release warnings per local package,\n"
        "# Lower with --update (it refuses to raise); add a new package by hand.\n"
        "AIFeature 51\n"
        "Models 0\n"
    ),
    "scripts/accessibility-custom-actions-inventory.txt": (
        "# WP-AX-02 — custom-action inventory\n"
        "#\n"
        "Packages/AIFeature/Sources/AIFeature/Views/Components/AskMessageView.swift context_menu 1\n"
        "Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookView.swift swipe_actions 1\n"
    ),
}


class RatchetRepository:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.git("init", "-q")
        self.git("config", "user.email", "ci-tests@example.invalid")
        self.git("config", "user.name", "CI Tests")
        (root / "scripts").mkdir()
        (root / "README.md").write_text("# Fixture repository\n", encoding="utf-8")
        for path, content in BASELINES.items():
            self.write(path, content)
        self.base = self.commit("base")

    def git(self, *arguments: str) -> str:
        return subprocess.run(
            ["git", *arguments],
            cwd=self.root,
            check=True,
            text=True,
            stdout=subprocess.PIPE,
        ).stdout.strip()

    def write(self, path: str, content: str) -> None:
        (self.root / path).write_text(content, encoding="utf-8")

    def replace(self, path: str, old: str, new: str) -> None:
        content = (self.root / path).read_text(encoding="utf-8")
        assert old in content, (path, old)
        self.write(path, content.replace(old, new))

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-qm", message)
        return self.git("rev-parse", "HEAD")

    def check(self, head: str) -> list[str]:
        """The repository check as CI runs it; returns its failure lines."""
        diff = check_repository.ci_plan.resolve_git_diff(self.root, self.base, head)
        assert not diff.failed
        try:
            check_repository.run_checks(self.root, diff.paths, diff.merge_base, head)
        except check_repository.CheckFailure as error:
            return str(error).splitlines()
        return []


class RatchetRiseGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self._directory = tempfile.TemporaryDirectory()
        self.addCleanup(self._directory.cleanup)
        self.repo = RatchetRepository(Path(self._directory.name))

    def write_override(self, row: str) -> None:
        (self.repo.root / "scripts/ci").mkdir(exist_ok=True)
        self.repo.write("scripts/ci/ratchet-raises.txt", row + "\n")

    def raise_design_count(self) -> None:
        self.repo.replace("scripts/design-lint-baseline.txt", "color_red 69", "color_red 70")

    def test_an_unlisted_raise_fails(self) -> None:
        self.raise_design_count()
        self.assertIn("ratchet rose: color_red 69 -> 70", "\n".join(self.repo.check(self.repo.commit("raise"))))

    def test_a_malformed_raise_row_fails(self) -> None:
        self.write_override("scripts/design-lint-baseline.txt color_red 70 reviewed")
        self.assertIn("malformed raise row", "\n".join(self.repo.check(self.repo.commit("bad row"))))

    def test_a_raise_row_without_a_reason_fails(self) -> None:
        self.write_override("scripts/design-lint-baseline.txt\tcolor_red\t70\t ")
        self.assertIn("override needs a reason", "\n".join(self.repo.check(self.repo.commit("no reason"))))

    def test_a_stale_raise_row_fails(self) -> None:
        self.write_override("scripts/design-lint-baseline.txt\tcolor_red\t70\treviewed")
        self.assertIn("override matches no rise", "\n".join(self.repo.check(self.repo.commit("stale"))))

    def test_a_raise_row_carried_from_the_merge_base_fails(self) -> None:
        self.write_override("scripts/design-lint-baseline.txt\tcolor_red\t70\treviewed")
        self.repo.base = self.repo.commit("old review")
        self.raise_design_count()
        failures = self.repo.check(self.repo.commit("raise with old review"))
        self.assertIn("already present at the merge base", "\n".join(failures))

    def test_a_reviewed_raise_admits_exactly_its_row(self) -> None:
        self.raise_design_count()
        self.write_override("scripts/design-lint-baseline.txt\tcolor_red\t70\treviewed")
        self.assertEqual(self.repo.check(self.repo.commit("approved")), [])
        self.repo.replace("scripts/design-lint-baseline.txt", "color_red 70", "color_red 71")
        failures = "\n".join(self.repo.check(self.repo.commit("different count")))
        self.assertIn("ratchet rose: color_red 69 -> 71", failures)
        self.assertIn("override matches no rise", failures)

    def test_guard_comments_name_only_enforced_mechanisms(self) -> None:
        guard = (ROOT / "scripts/ci/check_repository.py").read_text()
        self.assertIn("checks the generated yield block", guard)
        self.assertNotIn("force each new site into the matrix worklist", guard)
        self.assertIn("tracked top-level scripts/*baseline*.txt files", guard)
        self.assertNotIn("the baselines and the inventory.", guard)

    def test_a_raised_single_integer_baseline_fails(self) -> None:
        self.repo.write("scripts/concurrency-hatches-baseline.txt", "46\n")
        self.repo.write("scripts/xcui-concurrency-warnings-baseline.txt", "1\n")
        failures = self.repo.check(self.repo.commit("raise"))
        self.assertEqual(
            failures,
            [
                "scripts/concurrency-hatches-baseline.txt: ratchet rose: count 45 -> 46",
                "scripts/xcui-concurrency-warnings-baseline.txt: ratchet rose: count 0 -> 1",
            ],
        )

    def test_a_raised_named_count_fails(self) -> None:
        self.repo.replace("scripts/design-lint-baseline.txt", "color_red 69", "color_red 70")
        self.repo.replace(
            "scripts/release-package-warnings-baseline.txt", "AIFeature 51", "AIFeature 52"
        )
        failures = self.repo.check(self.repo.commit("raise"))
        self.assertEqual(
            failures,
            [
                "scripts/design-lint-baseline.txt: ratchet rose: color_red 69 -> 70",
                "scripts/release-package-warnings-baseline.txt: ratchet rose: AIFeature 51 -> 52",
            ],
        )

    def test_a_raised_inventory_count_or_new_inventory_row_passes(self) -> None:
        path = "scripts/accessibility-custom-actions-inventory.txt"
        self.repo.replace(path, "context_menu 1", "context_menu 2")
        self.repo.write(
            path,
            (self.repo.root / path).read_text(encoding="utf-8")
            + "Packages/ReaderFeature/Sources/ReaderFeature/New.swift pull_to_refresh 1\n",
        )
        self.assertEqual(self.repo.check(self.repo.commit("sync the inventory")), [])

    def test_a_new_key_or_package_line_counts_as_a_rise_from_zero(self) -> None:
        self.repo.replace(
            "scripts/release-package-warnings-baseline.txt", "Models 0\n", "Models 0\nSyncEngine 3\n"
        )
        self.repo.replace(
            "scripts/design-lint-baseline.txt", "color_literal 0\n", "color_literal 0\nnew_pattern 0\n"
        )
        self.repo.replace(
            "scripts/design-lint-baseline.txt", "color_literal 0\n", "color_literal 0\nraw_shadow 2\n"
        )
        path = "scripts/accessibility-custom-actions-inventory.txt"
        self.repo.write(
            path,
            (self.repo.root / path).read_text(encoding="utf-8")
            + "Packages/ReaderFeature/Sources/ReaderFeature/New.swift pull_to_refresh 1\n",
        )
        failures = self.repo.check(self.repo.commit("add keys"))
        self.assertEqual(
            failures,
            [
                "scripts/design-lint-baseline.txt: ratchet rose: raw_shadow 0 -> 2 "
                "(new key, a rise from 0)",
                "scripts/release-package-warnings-baseline.txt: ratchet rose: SyncEngine 0 -> 3 "
                "(new key, a rise from 0)",
            ],
        )

    def test_a_fall_or_no_change_passes(self) -> None:
        self.assertEqual(self.repo.check(self.repo.base), [])
        self.repo.write("scripts/concurrency-hatches-baseline.txt", "44\n")
        self.repo.replace("scripts/design-lint-baseline.txt", "color_red 69", "color_red 12")
        self.repo.replace(
            "scripts/design-lint-baseline.txt", "# Regenerate", "# Reworded comment; regenerate"
        )
        self.repo.replace("scripts/release-package-warnings-baseline.txt", "AIFeature 51\n", "")
        self.repo.replace(
            "scripts/accessibility-custom-actions-inventory.txt", "swipe_actions 1", "swipe_actions 0"
        )
        self.assertEqual(self.repo.check(self.repo.commit("lower")), [])

    def test_a_removed_ratchet_file_fails(self) -> None:
        (self.repo.root / "scripts/xcui-concurrency-warnings-baseline.txt").unlink()
        failures = self.repo.check(self.repo.commit("remove"))
        self.assertIn(
            "scripts/xcui-concurrency-warnings-baseline.txt: ratchet file removed "
            "(it existed at the merge base)",
            failures,
        )

    def test_an_unreadable_head_baseline_fails_closed(self) -> None:
        self.repo.write("scripts/concurrency-hatches-baseline.txt", "forty-six\n")
        self.repo.replace("scripts/design-lint-baseline.txt", "color_literal 0\n", "color_red 1\n")
        failures = self.repo.check(self.repo.commit("garble"))
        self.assertIn(
            "scripts/concurrency-hatches-baseline.txt:1: not a ratchet count line: 'forty-six'",
            failures,
        )
        self.assertIn(
            "scripts/design-lint-baseline.txt:4: duplicate ratchet key 'color_red'", failures
        )

    def test_a_ratchet_file_new_at_head_is_not_compared(self) -> None:
        self.repo.write("scripts/new-ratchet-baseline.txt", "7\n")
        self.assertEqual(self.repo.check(self.repo.commit("new ratchet")), [])

    def test_the_guard_reads_every_ratchet_file_of_this_repository(self) -> None:
        tracked = subprocess.run(
            ["git", "ls-files", "--", "scripts/"],
            cwd=ROOT,
            check=True,
            text=True,
            stdout=subprocess.PIPE,
        ).stdout.split()
        expected = sorted(
            path
            for path in tracked
            if "/" not in path[len("scripts/"):]
            and Path(path).name.endswith(".txt")
            and "baseline" in Path(path).name
        )
        found = check_repository.ratchet_paths(ROOT, "HEAD")
        self.assertEqual(found, expected)
        self.assertNotIn("scripts/accessibility-custom-actions-inventory.txt", found)
        self.assertGreaterEqual(len(found), 4)
        for path in found:
            content = (ROOT / path).read_text(encoding="utf-8")
            self.assertTrue(check_repository.parse_ratchet_counts(path, content), path)


if __name__ == "__main__":
    unittest.main()
