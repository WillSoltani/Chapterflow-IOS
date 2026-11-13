#!/usr/bin/env python3
"""V4-02 source scan: wrapped cancellation in Engagement, Social and Paywall.

`URLSession` reports a cancelled task as `URLError(.cancelled)`, not
`CancellationError`. A site that matches only `CancellationError` lets a
cancelled request fall through to its failure branch (W6-ACCOUNT-PRIVACY
invariant 1). Every such site in the Sources of EngagementFeature,
SocialFeature and PaywallFeature uses CoreKit's `Error.isCancellation`
(`Packages/CoreKit/Sources/CoreKit/Concurrency/CancellationPredicate.swift`).

The scan:
- refuses a zero file count (per package): a scan of nothing proves nothing;
- fails on any `catch is CancellationError` or `error is CancellationError`
  outside the explicit allowlist below;
- fails on an allowlist entry whose sites are gone (the entry is then stale);
- requires each converted file to still hold its converted sites, so a site
  "converted" by deleting its catch is caught too.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]

SCANNED_PACKAGES = ("EngagementFeature", "SocialFeature", "PaywallFeature")

FORBIDDEN = re.compile(r"\bcatch\s+is\s+CancellationError\b|\berror\s+is\s+CancellationError\b")
PREDICATE = re.compile(r"\.isCancellation\b")

SIBLING_NOTE = (
    "converted by W6-HONEST-SURFACES (wave 6); INT-W6 deletes these entries after merging both branches"
)

# The four sibling sites (orchestrator ruling, W6-ACCOUNT-PRIVACY brief, Risks):
# W6-HONEST-SURFACES owns these files and converts them. Path -> (count, note).
ALLOWLIST: dict[str, tuple[int, str]] = {
    "Packages/EngagementFeature/Sources/EngagementFeature/FlowPoints/FlowPointsModel.swift": (2, SIBLING_NOTE),
    "Packages/EngagementFeature/Sources/EngagementFeature/SeasonalEvent/SeasonalEventModel.swift": (1, SIBLING_NOTE),
    "Packages/EngagementFeature/Sources/EngagementFeature/DailyGoal/DailyGoalModel.swift": (1, SIBLING_NOTE),
}

# The 24 sites W6-ACCOUNT-PRIVACY converted (V4-02): path -> isCancellation uses.
CONVERTED: dict[str, int] = {
    "Packages/EngagementFeature/Sources/EngagementFeature/Badges/BadgesModel.swift": 1,
    "Packages/EngagementFeature/Sources/EngagementFeature/Journeys/JourneyDetailModel.swift": 1,
    "Packages/EngagementFeature/Sources/EngagementFeature/Journeys/JourneysModel.swift": 1,
    "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsModel.swift": 4,
    "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsRepository.swift": 1,
    "Packages/EngagementFeature/Sources/EngagementFeature/Tier/TierModel.swift": 1,
    "Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairsModel.swift": 1,
    "Packages/SocialFeature/Sources/SocialFeature/Views/Reflections/ReflectionSaveFlow.swift": 2,
    "Packages/SocialFeature/Sources/SocialFeature/Views/Reflections/ReflectionsModel.swift": 3,
    "Packages/SocialFeature/Sources/SocialFeature/Views/Safety/BlockedPeopleModel.swift": 1,
    "Packages/SocialFeature/Sources/SocialFeature/Views/PrivacySettingsModel.swift": 1,
    "Packages/SocialFeature/Sources/SocialFeature/Views/ProfileModel.swift": 1,
    "Packages/PaywallFeature/Sources/PaywallFeature/EntitlementService.swift": 3,
    "Packages/PaywallFeature/Sources/PaywallFeature/StoreKitService+Status.swift": 1,
    "Packages/PaywallFeature/Sources/PaywallFeature/StoreKitService+Verdicts.swift": 1,
    "Packages/PaywallFeature/Sources/PaywallFeature/VerifyFailureClassifier.swift": 1,
}


def code_lines(text: str) -> list[tuple[int, str]]:
    """Numbered lines with `//` comments stripped (doc prose may name the old form)."""
    lines = []
    for number, line in enumerate(text.splitlines(), start=1):
        lines.append((number, line.split("//", 1)[0]))
    return lines


def scan(root: Path) -> tuple[dict[str, int], dict[str, list[int]]]:
    """Swift file counts per package, and forbidden-pattern lines per file."""
    counts: dict[str, int] = {}
    hits: dict[str, list[int]] = {}
    for package in SCANNED_PACKAGES:
        sources = root / "Packages" / package / "Sources"
        files = sorted(sources.rglob("*.swift"))
        counts[package] = len(files)
        for path in files:
            found = [n for n, line in code_lines(path.read_text(encoding="utf-8")) if FORBIDDEN.search(line)]
            if found:
                hits[path.relative_to(root).as_posix()] = found
    return counts, hits


def violations(root: Path) -> list[str]:
    counts, hits = scan(root)
    problems = [f"{package}: scanned 0 Swift files" for package, n in counts.items() if n == 0]
    for path, lines in sorted(hits.items()):
        allowed = ALLOWLIST.get(path)
        if allowed is None:
            problems.append(f"{path}:{','.join(map(str, lines))}: matches only CancellationError; use isCancellation")
        elif len(lines) != allowed[0]:
            problems.append(f"{path}: {len(lines)} sibling site(s), allowlist says {allowed[0]}")
    for path, (expected, _) in sorted(ALLOWLIST.items()):
        if path not in hits:
            problems.append(f"{path}: allowlisted but no longer matches ({expected} expected); delete the entry")
    for path, expected in sorted(CONVERTED.items()):
        file = root / path
        if not file.is_file():
            problems.append(f"{path}: converted file is missing")
            continue
        uses = sum(1 for _, line in code_lines(file.read_text(encoding="utf-8")) if PREDICATE.search(line))
        if uses < expected:
            problems.append(f"{path}: {uses} isCancellation site(s), {expected} converted")
    return problems


class CancellationSitesTests(unittest.TestCase):
    def test_every_site_recognises_wrapped_cancellation(self) -> None:
        self.assertEqual(violations(ROOT), [])

    def test_the_scan_reads_every_package(self) -> None:
        counts, _ = scan(ROOT)
        self.assertEqual(set(counts), set(SCANNED_PACKAGES))
        for package, count in counts.items():
            self.assertGreater(count, 0, f"{package}: a scan of zero files proves nothing")

    def test_the_allowlist_holds_exactly_the_four_sibling_sites(self) -> None:
        self.assertEqual(sum(count for count, _ in ALLOWLIST.values()), 4)
        for path, (_, note) in ALLOWLIST.items():
            self.assertEqual(note, SIBLING_NOTE, path)
        self.assertEqual(sum(CONVERTED.values()), 24)
        self.assertFalse(set(ALLOWLIST) & set(CONVERTED))

    def test_the_scan_catches_a_reverted_site(self) -> None:
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for package in SCANNED_PACKAGES:
                (root / "Packages" / package / "Sources").mkdir(parents=True)
            for path, (count, _) in ALLOWLIST.items():
                target = root / path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("} catch is CancellationError {\n" * count, encoding="utf-8")
            for path, expected in CONVERTED.items():
                target = root / path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("} catch where error.isCancellation {\n" * expected, encoding="utf-8")
            self.assertEqual(violations(root), [])

            badges = root / "Packages/EngagementFeature/Sources/EngagementFeature/Badges/BadgesModel.swift"
            badges.write_text("} catch is CancellationError {\n", encoding="utf-8")
            found = violations(root)
            self.assertTrue(any("BadgesModel.swift:1" in item for item in found), found)
            self.assertTrue(any("0 isCancellation" in item for item in found), found)

            badges.write_text("// was: catch is CancellationError\n} catch where error.isCancellation {\n", encoding="utf-8")
            self.assertEqual(violations(root), [])

            social = root / "Packages/SocialFeature/Sources/SocialFeature/Views/ProfileModel.swift"
            social.write_text("if error is CancellationError || Task.isCancelled { return nil }\n", encoding="utf-8")
            self.assertTrue(any("ProfileModel.swift:1" in item for item in violations(root)))

    def test_the_status_read_reaches_its_classifying_helper(self) -> None:
        source = (ROOT / "Packages/PaywallFeature/Sources/PaywallFeature/StoreKitService+Status.swift").read_text()
        self.assertIn("let statusReadFailed = try await readSubscriptionGroupStatuses {", source)
        self.assertNotRegex(source, r"try\?\s*await\s+readSubscriptionGroupStatuses")

    def test_the_scan_refuses_zero_files(self) -> None:
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            found = violations(Path(tmp))
            for package in SCANNED_PACKAGES:
                self.assertIn(f"{package}: scanned 0 Swift files", found)


if __name__ == "__main__":
    unittest.main()
