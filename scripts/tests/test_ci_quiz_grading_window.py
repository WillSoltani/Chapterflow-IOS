#!/usr/bin/env python3
"""The quiz-grading stub delay leaves room for the swipe on slow runners.

`QuizReviewHonestyJourneyTests.testSwipeDuringGradingKeepsTheQuizAndShowsTheGrade`
asserts the sheet swipe finishes before the hermetic server could have answered,
i.e. within `gradingDelayMilliseconds` of submit. GitHub run 49878997560
(attempt 4, job "App & UI", head 54cb0c47) measured the swipe finishing 5.04 s
after submit against a 4.0 s delay, so the delay must cover that measurement
with MARGIN to spare (W8-PUSH-CI Step 7). The assertion itself is never
loosened; only this knob is raised.
"""

from __future__ import annotations

import math
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SWIFT_FILE = ROOT / "ChapterFlowUITests/Journeys/QuizReviewHonestyJourneyTests.swift"
CONSTANT = re.compile(
    r"^\s*private\s+static\s+let\s+gradingDelayMilliseconds\s*=\s*([^\s/]+)\s*$",
    re.MULTILINE,
)
# GitHub run 49878997560: the swipe finished 5.0448819398880005 s after submit.
MEASURED_SECONDS = 5.045
MARGIN = 1.5
MINIMUM_MILLISECONDS = math.ceil(MEASURED_SECONDS * MARGIN * 1000)  # 7568


class QuizGradingWindowTests(unittest.TestCase):
    def test_grading_delay_covers_the_measured_swipe_with_margin(self) -> None:
        source = SWIFT_FILE.read_text(encoding="utf-8")
        matches = CONSTANT.findall(source)
        self.assertEqual(
            len(matches), 1, f"expected exactly one gradingDelayMilliseconds, found {matches}"
        )
        raw = matches[0]
        self.assertRegex(raw, r"^[0-9]+$", f"gradingDelayMilliseconds is not an integer: {raw}")
        self.assertEqual(MINIMUM_MILLISECONDS, 7568)
        self.assertGreaterEqual(
            int(raw),
            MINIMUM_MILLISECONDS,
            "gradingDelayMilliseconds must cover the swipe measured on GitHub run "
            f"49878997560 ({MEASURED_SECONDS} s) times {MARGIN}",
        )


if __name__ == "__main__":
    unittest.main()
