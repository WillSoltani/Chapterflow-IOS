#!/usr/bin/env python3
"""The pr-v2.yml `app-and-ui` job has enough time to finish its UI lane.

GitHub run 49854341831 (job "App & UI", PR #152, head 69366746) hit the job's
75-minute limit: setup through "Build app for deterministic UI testing" took
24.8 minutes, and "Run UI tests without rebuilding" was cancelled after 50.4
minutes with about 4 of its ~162 cases still to run. The job needs about
MEASURED_MINUTES end to end on the hosted runner, so its `timeout-minutes`
must cover that with MARGIN to spare (W8-PUSH-CI Step 7, CI-environment delta).

The workflow is read with the plain-text parser of `test_ci_guard_inventory.py`
(no YAML library), with its limits.
"""

from __future__ import annotations

import math
from pathlib import Path
import sys
import unittest

TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parents[1]
if str(TESTS) not in sys.path:
    sys.path.insert(0, str(TESTS))
from test_ci_guard_inventory import parse_workflow  # noqa: E402

WORKFLOW = ROOT / ".github/workflows/pr-v2.yml"
JOB_ID = "app-and-ui"
# GitHub run 49854341831: 24.8 min to the UI step + 50.4 min in it, cut with
# ~4 cases left, so about 79 minutes for the whole job.
MEASURED_MINUTES = 79
MARGIN = 1.3


class AppUiBudgetTests(unittest.TestCase):
    def test_app_and_ui_timeout_covers_the_measured_run_with_margin(self) -> None:
        workflow = parse_workflow(WORKFLOW)
        self.assertIn(JOB_ID, workflow.jobs, "pr-v2.yml has no app-and-ui job")
        job = workflow.jobs[JOB_ID]
        names = [value for key, value, _ in job.keys if key == "name"]
        self.assertEqual(names, ["App & UI"])
        timeouts = [value for key, value, _ in job.keys if key == "timeout-minutes"]
        self.assertEqual(len(timeouts), 1, f"app-and-ui timeout-minutes keys: {timeouts}")
        self.assertRegex(timeouts[0], r"^[0-9]+$")
        minutes = int(timeouts[0])
        needed = math.ceil(MEASURED_MINUTES * MARGIN)
        self.assertGreaterEqual(
            minutes,
            needed,
            f"app-and-ui timeout-minutes {minutes} < {needed} "
            f"({MEASURED_MINUTES} measured x {MARGIN}, GitHub run 49854341831)",
        )


if __name__ == "__main__":
    unittest.main()
