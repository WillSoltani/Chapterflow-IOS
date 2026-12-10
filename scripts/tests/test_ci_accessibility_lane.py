#!/usr/bin/env python3
"""Guard tests for the WP-AX-02 accessibility lane.

A lane is a claim, and these are the tests that stop it lying about itself.
Three failure modes, each pinned here so removing the guard turns a test red
rather than turning the lane quietly green:

  (a) THE LANE HANGS.  ``scripts/accessibility-matrix.sh --repeat`` with the
      value omitted used to `shift 2` a one-element list, fail to shift, and
      spin on the same argument forever: no output, no exit, 100 % of a core.
      Every abuse case below runs under a wall clock, and a timeout here is a
      test failure with that name on it.
  (b) THE LANE EXITS 0 HAVING CERTIFIED NOTHING.  ``--repeat --reduced`` used
      to swallow ``--reduced`` as the count, hand it to ``seq``, iterate zero
      times and exit 0 after a full build.
  (c) THE LANE CLAIMS A WIDER SCOPE THAN IT MEASURES.  The custom-action gate
      derives its worklist from a closed list of patterns over a closed list of
      roots; ``docs/ACCESSIBILITY-MATRIX.md`` must state that derivation
      verbatim, so the bound cannot drift away from the code.
  (d) THE CERTIFICATE'S ARITHMETIC DISAGREES WITH ITSELF.  The page said "the
      six mechanism families" over a gate running eleven patterns, and reported
      AX-02-F5's incidence at one revision as two different numbers in two
      sections. A certification whose own numbers contradict each other
      certifies nothing, so the counts are generated from the record and each
      measured incidence is stated in exactly one place.

Discovered by the CI unit-test step (`test_ci_*.py`), so these run on every PR.
"""

from __future__ import annotations

import re
import subprocess
import tempfile
import time
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
MATRIX = ROOT / "scripts/accessibility-matrix.sh"
GATE = ROOT / "scripts/accessibility-custom-actions.sh"
GUARDS = ROOT / "scripts/lib/lane-guards.sh"
INVENTORY = ROOT / "scripts/accessibility-custom-actions-inventory.txt"
DOC = ROOT / "docs/ACCESSIBILITY-MATRIX.md"

DOC_PATTERN_BLOCK = re.compile(
    r"<!-- BEGIN GENERATED: scripts/accessibility-custom-actions\.sh --patterns -->\n"
    r"```text\n(?P<body>.*?)```\n"
    r"<!-- END GENERATED -->",
    re.DOTALL,
)

DOC_YIELD_BLOCK = re.compile(
    r"<!-- BEGIN GENERATED: inventory yield by mechanism -->\n"
    r"```text\n(?P<body>.*?)```\n"
    r"<!-- END GENERATED -->",
    re.DOTALL,
)

DOC_SPLIT_BLOCK = re.compile(
    r"<!-- BEGIN GENERATED: which patterns carry the worklist -->\n"
    r"```text\n(?P<body>.*?)```\n"
    r"<!-- END GENERATED -->",
    re.DOTALL,
)

# Any NUMERIC claim standing next to "patterns" or "mechanism families" in the
# document is a claim about the size of the derivation, and it has been wrong
# before: the page said "the six mechanism families" while the gate ran eleven
# patterns. Qualifiers that are not numbers ("the patterns", "literal
# patterns") are not claims about the count and are not checked here.
DOC_PATTERN_COUNT_CLAIM = re.compile(
    r"\*{0,2}([A-Za-z]+|\d+)\*{0,2}\s+(?:patterns|mechanism famil(?:y|ies))\b"
)

DOC_F5_LEDGER = re.compile(
    r"<!-- BEGIN AX-02-F5 INCIDENCE LEDGER -->\n(?P<body>.*?)"
    r"<!-- END AX-02-F5 INCIDENCE LEDGER -->",
    re.DOTALL,
)

# "N of 4 runs" — the shape of a measured-incidence claim. It appeared in three
# places for one revision and two of them disagreed, so the shape is allowed in
# exactly one block and a second copy is a test failure rather than a reader's
# problem.
DOC_INCIDENCE_CLAIM = re.compile(
    r"\b(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|\d+)"
    r"\s+of\s+(?:the\s+)?(?:one|two|three|four|\d+)\s+runs?\b",
    re.IGNORECASE,
)

NUMBER_WORDS = {
    0: "zero", 1: "one", 2: "two", 3: "three", 4: "four", 5: "five",
    6: "six", 7: "seven", 8: "eight", 9: "nine", 10: "ten", 11: "eleven",
    12: "twelve", 13: "thirteen", 14: "fourteen", 15: "fifteen",
    16: "sixteen", 17: "seventeen", 18: "eighteen", 19: "nineteen",
    20: "twenty",
}

# The bound every abuse case runs under. Generous, because a machine under
# build contention is slow; far below "forever", because the point is that the
# lane fails instead of waiting.
ABUSE_TIMEOUT_SECONDS = 90


def run(command: list[str], timeout: int = ABUSE_TIMEOUT_SECONDS, cwd: Path = ROOT):
    return subprocess.run(
        command,
        cwd=cwd,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def logical_lines(source: str) -> list[str]:
    """Shell source with backslash-continuations joined.

    A call split over four lines is still one call, and a bound that is on the
    first of those lines still bounds the last.
    """
    return re.sub(r"\\\n\s*", " ", source).splitlines()


def source_guards(snippet: str, timeout: int = 60):
    """Run one bash snippet with scripts/lib/lane-guards.sh sourced."""
    return run(
        ["bash", "-c", f'. "{GUARDS}"\n{snippet}'],
        timeout=timeout,
    )


class LaneGuardUnitTests(unittest.TestCase):
    """scripts/lib/lane-guards.sh, each guard on its own."""

    def test_require_whole_number_accepts_a_count(self):
        for value in ("1", "3", "42", "007"):
            with self.subTest(value=value):
                result = source_guards(f'require_whole_number "--repeat" "{value}" 1')
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_require_whole_number_refuses_everything_that_is_not_a_count(self):
        for value in ("", "0", "-1", "3.5", "--reduced", "abc", "3 4", "+3"):
            with self.subTest(value=value):
                result = source_guards(f'require_whole_number "--repeat" "{value}" 1')
                self.assertEqual(
                    result.returncode,
                    2,
                    f"{value!r} was accepted as a count: {result.stdout}{result.stderr}",
                )
                self.assertIn("FATAL", result.stderr)

    def test_require_repeat_count_says_what_zero_runs_would_mean(self):
        result = source_guards('require_repeat_count "0"')
        self.assertEqual(result.returncode, 2)
        self.assertIn("certifies nothing", result.stderr)

    def test_assert_lane_certified_passes_a_lane_that_did_what_it_claims(self):
        result = source_guards("assert_lane_certified 3 3 9 3")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_assert_lane_certified_fails_a_lane_that_certified_nothing(self):
        result = source_guards("assert_lane_certified 0 0 0 3")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("no certificate at all", result.stderr)

    def test_assert_lane_certified_fails_a_short_lane(self):
        result = source_guards("assert_lane_certified 2 3 6 3")
        self.assertEqual(result.returncode, 1)
        self.assertIn("2 of 3 runs completed", result.stderr)

    def test_assert_lane_certified_fails_a_run_that_certified_partially(self):
        result = source_guards("assert_lane_certified 3 3 8 3")
        self.assertEqual(result.returncode, 1)
        self.assertIn("certified less than it claims", result.stderr)

    def test_assert_lane_certified_refuses_an_expectation_of_nothing(self):
        result = source_guards("assert_lane_certified 3 3 0 0")
        self.assertEqual(result.returncode, 2)

    def test_assert_lane_certified_refuses_counts_that_are_not_counts(self):
        for call in ("assert_lane_certified a 3 9 3", "assert_lane_certified 3 3 9"):
            with self.subTest(call=call):
                result = source_guards(call)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_bounded_run_returns_the_commands_own_status(self):
        self.assertEqual(source_guards("bounded_run 30 probe true").returncode, 0)
        self.assertEqual(source_guards("bounded_run 30 probe false").returncode, 1)

    def test_bounded_run_does_not_call_a_self_inflicted_143_a_timeout(self):
        """The kill is recorded, not inferred from the exit status."""
        result = source_guards("""bounded_run 30 probe bash -c 'exit 143'""")
        self.assertEqual(result.returncode, 143)
        self.assertNotIn("exceeded its", result.stderr)

    def test_bounded_run_kills_a_command_that_outlives_its_bound(self):
        started = time.monotonic()
        result = source_guards("bounded_run 2 probe sleep 600", timeout=60)
        elapsed = time.monotonic() - started
        self.assertEqual(result.returncode, 124, result.stdout + result.stderr)
        self.assertIn("exceeded its 2s bound", result.stderr)
        self.assertLess(elapsed, 45, "the bound fired, but far too late to be a bound")

    def test_bounded_run_refuses_a_bound_that_would_never_fire(self):
        for call in ("bounded_run 0 probe true", "bounded_run abc probe true",
                     'bounded_run "" probe true', "bounded_run 30 probe"):
            with self.subTest(call=call):
                result = source_guards(call)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def timed_capture(self, capture: str):
        """Run one `bounded_run` capture and return (status, seconds).

        Timed INSIDE bash and with the shell's own output going to a file, not
        a pipe: a grandchild that outlives the kill would otherwise hold this
        test harness's pipe open too, and every measurement would read 25 s.
        """
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory)
            timing = workspace / "timing.txt"
            script = (
                f'. "{GUARDS}"\n'
                f'export BOUNDED_RUN_STATE_DIR="{workspace}"\n'
                "start=$SECONDS\n"
                f"{capture.format(workspace=workspace)}\n"
                "status=$?\n"
                f'printf "%s %s\\n" "$status" "$((SECONDS - start))" >"{timing}"\n'
            )
            with open(workspace / "shell.log", "w", encoding="utf-8") as handle:
                subprocess.run(
                    ["bash", "-c", script],
                    cwd=ROOT,
                    stdout=handle,
                    stderr=handle,
                    timeout=ABUSE_TIMEOUT_SECONDS,
                )
            log = (workspace / "shell.log").read_text(encoding="utf-8")
            self.assertTrue(timing.exists(), f"the shell never finished:\n{log}")
            status, seconds = timing.read_text(encoding="utf-8").split()
            self.assertIn("exceeded its 2s bound", log)
            return int(status), int(seconds)

    def test_capturing_bounded_run_through_a_pipe_outlives_the_bound(self):
        """Why the lane redirects to files and never writes `$(bounded_run …)`.

        The kill reaches the child bounded_run started, not that child's own
        descendants. A surviving grandchild holds the command-substitution pipe
        open, so the substitution blocks long past the bound — a hang wearing a
        bound's clothes. bounded_run itself still returns 124 on time; it is the
        capture that waits. Measured rather than asserted, so the rule the lane
        follows has a reason on the record and stops being followed only on
        purpose.
        """
        piped_status, piped_seconds = self.timed_capture(
            """OUT="$(bounded_run 2 probe bash -c 'sleep 25; echo late')" """
        )
        self.assertEqual(piped_status, 124)
        self.assertGreaterEqual(
            piped_seconds,
            10,
            "the grandchild no longer holds the pipe. If bounded_run learned to "
            "kill the whole process group, relax the lane's file-capture rule "
            "deliberately rather than leaving this test standing as a false "
            "reason for it",
        )

        file_status, file_seconds = self.timed_capture(
            """bounded_run 2 probe bash -c 'sleep 25; echo late' >"{workspace}/captured.txt" """
        )
        self.assertEqual(file_status, 124)
        self.assertLess(
            file_seconds,
            10,
            "redirecting to a file must return at the bound — that is the whole "
            "reason the lane captures that way",
        )


class MatrixArgumentTests(unittest.TestCase):
    """scripts/accessibility-matrix.sh, at the call sites.

    Every case here must be refused BEFORE the lane boots a simulator or builds
    anything, which is also what keeps these tests cheap enough to run in CI.
    """

    def refuse(self, arguments: list[str], expected_message: str):
        try:
            result = run(["bash", str(MATRIX), *arguments])
        except subprocess.TimeoutExpired:
            self.fail(
                f"`accessibility-matrix.sh {' '.join(arguments)}` did not terminate "
                f"within {ABUSE_TIMEOUT_SECONDS}s. A gate that hangs reports nothing; "
                "it must fail instead."
            )
        self.assertEqual(
            result.returncode,
            2,
            f"expected exit 2, got {result.returncode}\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )
        self.assertIn(expected_message, result.stderr)
        # Nothing expensive may have started: a lane that builds and then
        # refuses has already spent the twenty minutes.
        self.assertNotIn("building for testing", result.stdout)
        self.assertNotIn("accessibility matrix:", result.stdout)

    def test_repeat_with_no_value_fails_instead_of_spinning_forever(self):
        self.refuse(["--repeat"], "--repeat needs a count")

    def test_repeat_does_not_swallow_the_following_option(self):
        self.refuse(["--repeat", "--reduced"], "--repeat needs a whole number")

    def test_repeat_zero_is_a_lane_that_would_certify_nothing(self):
        self.refuse(["--repeat", "0"], "--repeat must be at least 1")

    def test_repeat_refuses_every_count_that_is_not_one(self):
        for value in ("-3", "abc", "1.5", "", " "):
            with self.subTest(value=value):
                self.refuse(["--repeat", value], "--repeat needs a whole number")

    def test_repeat_equals_form_is_validated_too(self):
        self.refuse(["--repeat=0"], "--repeat must be at least 1")
        self.refuse(["--repeat=x"], "--repeat needs a whole number")

    def test_an_unfireable_wall_clock_is_refused(self):
        for variable in ("CF_AX_WORKLIST_TIMEOUT", "CF_AX_SIMCTL_TIMEOUT",
                         "CF_AX_BOOT_TIMEOUT", "CF_AX_BUILD_TIMEOUT",
                         "CF_AX_RUN_TIMEOUT"):
            with self.subTest(variable=variable):
                result = run(
                    ["bash", "-c", f'{variable}=0 bash "{MATRIX}" --repeat 1']
                )
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn(variable, result.stderr)

    def test_every_wall_clock_the_lane_reads_is_validated(self):
        """No CF_AX_*_TIMEOUT may reach a call site unchecked.

        A bound of `0`, empty or non-numeric is a bound that never fires, which
        is a hang with a timeout variable next to it.
        """
        source = MATRIX.read_text(encoding="utf-8")
        read = set(re.findall(r'\$\{(CF_AX_\w*TIMEOUT)', source))
        self.assertTrue(read, "no wall clock found — this test would pass vacuously")
        for variable in sorted(read):
            with self.subTest(variable=variable):
                self.assertIn(f'require_whole_number "{variable}"', source)

    def test_every_simctl_call_in_the_lane_runs_under_a_wall_clock(self):
        """CoreSimulator is the lane's only unbounded-wait surface left.

        A wedged CoreSimulatorService is the ordinary way `simctl` blocks on a
        contended multi-simulator machine: the call never returns, so the lane
        prints no verdict, no certificate and no exit code. Seven `xcrun simctl`
        invocations used to run with no bound at all, one of them (device
        enumeration) before any bound in the script existed.
        """
        calls = [
            line
            for line in logical_lines(MATRIX.read_text(encoding="utf-8"))
            if "xcrun simctl" in line and not line.lstrip().startswith("#")
        ]
        self.assertTrue(calls, "no simctl call found — this test would pass vacuously")
        for call in calls:
            with self.subTest(call=call.strip()):
                self.assertIn(
                    "bounded_run",
                    call,
                    "every `xcrun simctl` must run under a wall clock that kills "
                    "it; an unbounded one is failure mode (a) in the lane that "
                    "exists to abolish it",
                )

    def test_the_lane_bounds_every_simctl_verb_it_uses(self):
        """The set, not just the syntax: enumeration, boot, wait, spawn and ui."""
        bounded_verbs = set()
        for line in logical_lines(MATRIX.read_text(encoding="utf-8")):
            stripped = line.strip()
            if stripped.startswith("#"):
                continue
            direct = re.search(
                r'bounded_run\s+\S+\s+(?:"[^"]*"|\S+)\s+xcrun simctl ([a-z]+)',
                stripped,
            )
            if direct:
                bounded_verbs.add(direct.group(1))
            through_helper = re.match(
                r'simctl_bounded\s+(?:"[^"]*"|\S+)\s+([a-z_]+)', stripped
            )
            if through_helper:
                bounded_verbs.add(through_helper.group(1))
        for verb in ("list", "boot", "bootstatus", "spawn", "ui"):
            with self.subTest(verb=verb):
                self.assertIn(verb, bounded_verbs, f"simctl {verb} runs unbounded")

    def test_bounded_run_output_is_never_captured_through_a_substitution(self):
        """See LaneGuardUnitTests.test_capturing_bounded_run_through_a_pipe_….

        `$(bounded_run …)` waits for every descendant to release the pipe, so it
        can outlive the bound. The lane redirects to a file and reads the file.
        """
        for script in (MATRIX, GUARDS, ROOT / "scripts/accessibility-custom-actions.sh"):
            source = script.read_text(encoding="utf-8")
            for line in logical_lines(source):
                if line.lstrip().startswith("#"):
                    continue
                with self.subTest(script=script.name, line=line.strip()):
                    self.assertNotRegex(line, r"\$\(\s*bounded_run\b")
                    self.assertNotRegex(line, r"`\s*bounded_run\b")

    def test_an_unknown_argument_is_refused(self):
        result = run(["bash", str(MATRIX), "--reduce"])
        self.assertEqual(result.returncode, 2)
        self.assertIn("unknown argument", result.stderr)

    def test_help_describes_the_bounds_it_actually_applies(self):
        result = run(["bash", str(MATRIX), "--help"])
        self.assertEqual(result.returncode, 0, result.stderr)
        for expected in ("--repeat", "CF_AX_BUILD_TIMEOUT", "CF_AX_RUN_TIMEOUT",
                         "CF_AX_BOOT_TIMEOUT", "CF_AX_SIMCTL_TIMEOUT",
                         "CF_AX_WORKLIST_TIMEOUT"):
            self.assertIn(expected, result.stdout)
        # Every wall clock the script actually reads must be in the help text,
        # so the help cannot describe a narrower guarantee than the code, and a
        # future bound cannot be added silently.
        for variable in sorted(
            set(re.findall(r'\$\{(CF_AX_\w*TIMEOUT)', MATRIX.read_text(encoding="utf-8")))
        ):
            with self.subTest(variable=variable):
                self.assertIn(variable, result.stdout)

    def test_the_liveness_claim_is_stated_as_the_bounded_set_it_is(self):
        """The defect this pins: a bounded guarantee written as a complete one.

        The script header and the document both used to say the lane "cannot
        hang" full stop, while seven `simctl` calls ran with no bound. Whatever
        the wording, the bounded set must be named where the guarantee is made,
        and it must be the set the code applies.
        """
        source = MATRIX.read_text(encoding="utf-8")
        header = source[: source.index("set -o pipefail")]
        doc = DOC.read_text(encoding="utf-8")
        for heading in ("### The lane's own failure modes", "## Re-running and re-binding"):
            self.assertIn(heading, doc, f"the document no longer has a {heading!r} section")
        opening = doc[: doc.index("### The lane's own failure modes")]
        closing = doc[doc.index("## Re-running and re-binding") :]

        bounds = sorted(set(re.findall(r'\$\{(CF_AX_\w*TIMEOUT)', source)))
        self.assertTrue(bounds, "no wall clock found — this test would pass vacuously")
        for variable in bounds:
            with self.subTest(variable=variable):
                self.assertIn(variable, header,
                              "the script header names a narrower set than the code")
                self.assertIn(variable, opening,
                              "the document names a narrower set than the code")

        # The three places the guarantee is SUMMARISED. The historical wording
        # survives once, quoted, in the failure-mode section — that is a record
        # of the defect, not a claim, so the check is scoped rather than global.
        for where, text in (("script header", header),
                            ("document, before the failure modes", opening),
                            ("document, re-running and re-binding", closing)):
            with self.subTest(where=where):
                self.assertNotIn("no state in which it stops reporting", text)
                self.assertNotIn("IT CANNOT HANG", text)
        self.assertEqual(
            doc.count("no state in which it stops reporting"),
            1,
            "the old universal claim should survive exactly once, as the quoted "
            "defect in the failure-mode section",
        )

    def test_the_lane_asserts_its_own_post_condition(self):
        """The call site, not only the guard: a zero-run loop must not reach exit 0."""
        source = MATRIX.read_text(encoding="utf-8")
        self.assertIn("assert_lane_certified", source)
        self.assertNotIn(
            'seq 1 "$REPEAT"',
            source,
            "seq counts DOWN on BSD when the end is below the start, and errors to "
            "an empty list otherwise — the run count must not come from it",
        )


class CustomActionGateTests(unittest.TestCase):
    """scripts/accessibility-custom-actions.sh — the worklist derivation."""

    SCAN_ROOTS = (
        "Packages/LibraryFeature/Sources",
        "Packages/ReaderFeature/Sources",
        "Packages/QuizFeature/Sources",
        "Packages/AIFeature/Sources",
        "Packages/EngagementFeature/Sources",
        "Packages/AppFeature/Sources",
        "Packages/DesignSystem/Sources",
        "ChapterFlow",
    )

    def patterns(self) -> list[tuple[str, str]]:
        result = run(["bash", str(GATE), "--patterns"])
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = []
        for line in result.stdout.splitlines():
            if not line.strip():
                continue
            mechanism, _, regex = line.partition(" ")
            rows.append((mechanism, regex))
        return rows

    def test_the_scan_roots_this_test_knows_are_the_scan_roots_the_gate_uses(self):
        source = GATE.read_text(encoding="utf-8")
        declared = re.search(r"SCAN_ROOTS=\((.*?)\n\)", source, re.DOTALL)
        self.assertIsNotNone(declared)
        found = [
            line.split("#")[0].strip()
            for line in declared.group(1).splitlines()
            if line.split("#")[0].strip()
        ]
        self.assertEqual(list(self.SCAN_ROOTS), found)

    def test_the_derivation_is_a_closed_non_empty_list(self):
        rows = self.patterns()
        self.assertGreaterEqual(len(rows), 6)
        self.assertEqual(len({mechanism for mechanism, _ in rows}), len(rows))
        for mechanism, regex in rows:
            self.assertTrue(regex.strip(), f"{mechanism} has no pattern")

    def test_the_document_states_the_derivation_verbatim(self):
        """The bound a reader is given must be the bound the code applies."""
        block = DOC_PATTERN_BLOCK.search(DOC.read_text(encoding="utf-8"))
        self.assertIsNotNone(
            block,
            "docs/ACCESSIBILITY-MATRIX.md no longer carries the generated "
            "`--patterns` block, so its statement of the bound is unchecked",
        )
        printed = run(["bash", str(GATE), "--patterns"]).stdout
        self.assertEqual(block.group("body"), printed)

    def test_the_gate_is_in_sync_and_the_pass_is_not_vacuous(self):
        result = run(["bash", str(GATE)])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        counted = re.search(r"in sync \((\d+) rows, (\d+) sites", result.stdout)
        self.assertIsNotNone(counted, result.stdout)
        rows, sites = int(counted.group(1)), int(counted.group(2))
        self.assertGreater(rows, 0, "a scan matching nothing is a vacuous pass")
        self.assertGreaterEqual(sites, rows)

    def test_the_document_reports_what_each_pattern_actually_finds(self):
        """A pattern that finds nothing is a guard, not evidence — and the page
        must say which is which, from the file rather than from memory."""
        records = [
            line.split()
            for line in INVENTORY.read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.startswith("#")
        ]
        yields = {mechanism: [0, 0] for mechanism, _ in self.patterns()}
        for record in records:
            self.assertIn(record[1], yields, f"{record[1]} is not a declared mechanism")
            yields[record[1]][0] += 1
            yields[record[1]][1] += int(record[2])
        expected = "".join(
            f"{mechanism} rows={counts[0]} sites={counts[1]}\n"
            for mechanism, counts in sorted(yields.items())
        )
        expected += f"TOTAL rows={len(records)} sites={sum(int(r[2]) for r in records)}\n"
        block = DOC_YIELD_BLOCK.search(DOC.read_text(encoding="utf-8"))
        self.assertIsNotNone(block, "the doc no longer states each pattern's yield")
        self.assertEqual(block.group("body"), expected)

    def yields(self) -> dict[str, list[int]]:
        """(rows, sites) per declared mechanism, read from the committed record."""
        counts = {mechanism: [0, 0] for mechanism, _ in self.patterns()}
        for line in INVENTORY.read_text(encoding="utf-8").splitlines():
            if not line.strip() or line.startswith("#"):
                continue
            record = line.split()
            self.assertIn(record[1], counts, f"{record[1]} is not a declared mechanism")
            counts[record[1]][0] += 1
            counts[record[1]][1] += int(record[2])
        return counts

    def test_the_document_names_which_patterns_carry_the_worklist(self):
        """"Six of the eleven find nothing" is arithmetic over the inventory, so
        it is generated rather than counted by hand — which is how the page came
        to say "the six mechanism families" over a gate running eleven patterns.
        A reader needs the names, not just the count: a pattern with no site
        means no such control exists in the scanned roots, and
        ``test_every_pattern_in_the_derivation_produces_a_row`` is what stops
        that being confused with a pattern nobody can make fire."""
        counts = self.yields()
        dead = sorted(m for m, (rows, _) in counts.items() if rows == 0)
        live = sorted(m for m, (rows, _) in counts.items() if rows > 0)
        expected = (
            f"{len(dead)} of {len(counts)} patterns match nothing "
            "in the scanned roots:\n"
            + "".join(f"  {mechanism}\n" for mechanism in dead)
            + f"{len(live)} of {len(counts)} carry the whole worklist:\n"
            + "".join(f"  {mechanism}\n" for mechanism in live)
        )
        block = DOC_SPLIT_BLOCK.search(DOC.read_text(encoding="utf-8"))
        self.assertIsNotNone(
            block, "the doc no longer names which patterns find nothing"
        )
        self.assertEqual(block.group("body"), expected)

    def test_no_prose_in_the_document_states_a_different_pattern_count(self):
        """The generated blocks were right while the prose beside them was wrong.
        Every number the page puts next to "patterns" is checked against the
        gate, wherever on the page it is written.

        The convention this enforces: a number standing next to the word is a
        claim about the SIZE OF THE DERIVATION and must be the gate's count. A
        sub-count — how many find nothing, how many carry the worklist — is
        written without the noun ("six of the eleven", "carried by five"), so
        this test cannot be satisfied by a sentence that is true of a subset."""
        count = len(self.patterns())
        self.assertIn(count, NUMBER_WORDS, "extend NUMBER_WORDS for this count")
        permitted = {str(count), NUMBER_WORDS[count]}
        numeric = set(NUMBER_WORDS.values()) | {str(n) for n in range(0, 100)}
        claims = [
            claim
            for claim in DOC_PATTERN_COUNT_CLAIM.findall(
                DOC.read_text(encoding="utf-8")
            )
            if claim.lower() in numeric
        ]
        self.assertTrue(
            claims,
            "the document no longer states the size of the derivation in prose",
        )
        for claim in claims:
            self.assertIn(
                claim.lower(),
                permitted,
                f'the document says "{claim} patterns"; the gate runs {count}',
            )

    def test_the_gate_agrees_with_the_inventory_it_is_checked_against(self):
        """The totals the lane prints are the totals the committed record holds."""
        records = [
            line.split()
            for line in INVENTORY.read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.startswith("#")
        ]
        printed = run(["bash", str(GATE)]).stdout
        counted = re.search(r"in sync \((\d+) rows, (\d+) sites", printed)
        self.assertIsNotNone(counted, printed)
        self.assertEqual(
            (int(counted.group(1)), int(counted.group(2))),
            (len(records), sum(int(record[2]) for record in records)),
        )

    def test_arguments_are_refused_rather_than_treated_as_a_check(self):
        for arguments in (["--updat"], ["--update", "extra"], ["nonsense"]):
            with self.subTest(arguments=arguments):
                result = run(["bash", str(GATE), *arguments])
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)


class IncidenceLedgerTests(unittest.TestCase):
    """docs/ACCESSIBILITY-MATRIX.md — one measurement, one number.

    AX-02-F5 is a race, so its incidence is a measured number per revision and
    cannot be carried forward. The round-4 page carried it in three places and
    two of them disagreed about the same certified revision: the finding said
    "3 of 4", the results section said "2 of 4". The fix that holds is
    structural rather than editorial — every "N of 4 runs" claim lives in one
    ledger, each entry names the revision it came from, and a second copy
    anywhere on the page fails here instead of waiting for a reader.
    """

    def ledger(self) -> tuple[str, re.Match[str]]:
        text = DOC.read_text(encoding="utf-8")
        block = DOC_F5_LEDGER.search(text)
        self.assertIsNotNone(
            block,
            "docs/ACCESSIBILITY-MATRIX.md no longer carries the AX-02-F5 "
            "incidence ledger, so its measured counts are unguarded",
        )
        return text, block

    def test_the_ledger_states_at_least_one_measured_incidence(self):
        """An empty ledger would satisfy the uniqueness test vacuously."""
        _, block = self.ledger()
        self.assertTrue(
            DOC_INCIDENCE_CLAIM.findall(block.group("body")),
            "the ledger states no incidence at all",
        )

    def test_an_incidence_is_stated_in_exactly_one_place(self):
        text, block = self.ledger()
        start, end = block.span("body")
        stray = [
            f"line {text.count(chr(10), 0, match.start()) + 1}: {match.group(0)}"
            for match in DOC_INCIDENCE_CLAIM.finditer(text)
            if not (start <= match.start() and match.end() <= end)
        ]
        self.assertEqual(
            stray,
            [],
            "a measured incidence is stated outside the AX-02-F5 ledger; two "
            "copies of a number is how the page came to disagree with itself",
        )

    def test_every_entry_in_the_ledger_names_the_revision_it_came_from(self):
        """A count with no revision is an estimate wearing a number's clothes."""
        _, block = self.ledger()
        for line in block.group("body").splitlines():
            if not DOC_INCIDENCE_CLAIM.search(line):
                continue
            with self.subTest(line=line.strip()):
                self.assertRegex(
                    line,
                    r"`[0-9a-f]{7,40}`",
                    "this incidence names no revision",
                )


MATRIX_SOURCES = ROOT / "ChapterFlowUITests/Accessibility"

DOC_SURFACE_BLOCK = re.compile(
    r"<!-- BEGIN SURFACES: every certify and recordNotCertified call in the matrix source -->\n"
    r"(?P<body>.*?)"
    r"<!-- END SURFACES -->",
    re.DOTALL,
)

# `certify("…"` / `recordNotCertified("…"` — the first argument is all this
# reads, and it must be a string literal or a loop variable over a literal
# list; anything else is unresolvable and fails rather than being skipped.
SURFACE_CALL = re.compile(r"\b(certify|recordNotCertified)\(\s*(?P<arg>[^,)]*)")
CLASS_DECL = re.compile(r"^final class (\w+)\s*:", re.MULTILINE)
STATUS_FOR = {
    frozenset({"certify"}): "certified",
    frozenset({"recordNotCertified"}): "not certified",
    frozenset({"certify", "recordNotCertified"}): "certified or recorded not certified",
}


def matrix_surface_calls() -> tuple[dict[tuple[str, str], set[str]], list[str]]:
    """Every (class, surface) the matrix source names, with which calls name it.

    Returns the map and the list of calls whose surface argument could not be
    resolved to a literal.
    """
    calls: dict[tuple[str, str], set[str]] = {}
    unresolvable: list[str] = []
    for path in sorted(MATRIX_SOURCES.glob("*MatrixTests.swift")):
        text = path.read_text(encoding="utf-8")
        classes = [(m.start(), m.group(1)) for m in CLASS_DECL.finditer(text)]
        for match in SURFACE_CALL.finditer(text):
            line = text.count("\n", 0, match.start()) + 1
            owner = [name for start, name in classes if start < match.start()]
            where = f"{path.name}:{line}"
            if not owner:
                unresolvable.append(f"{where}: outside any matrix class")
                continue
            arg = match.group("arg").strip()
            literal = re.fullmatch(r'"((?:[^"\\]|\\.)*)"', arg)
            if literal:
                names = [literal.group(1)]
            elif re.fullmatch(r"[a-z]\w*", arg):
                loops = list(re.finditer(
                    r"for\s+" + re.escape(arg) + r"\s+in\s+\[(?P<items>[^\]]*)\]",
                    text[: match.start()],
                ))
                items = re.findall(r'"([^"]*)"', loops[-1].group("items")) if loops else []
                if not items:
                    unresolvable.append(f"{where}: {match.group(1)}({arg}) is not a literal")
                    continue
                names = items
            else:
                unresolvable.append(f"{where}: {match.group(1)}({arg}) is not a literal")
                continue
            for name in names:
                calls.setdefault((owner[-1], name), set()).add(match.group(1))
    return calls, unresolvable


class CertifiedSurfacesTests(unittest.TestCase):
    """docs/ACCESSIBILITY-MATRIX.md names exactly the surfaces the matrix runs.

    CL-060 and V5-30: the certificate claimed surfaces by prose, and the page's
    list could gain or lose a screen with no lane noticing. This reads every
    `certify` and `recordNotCertified` call in the matrix source and the
    document's surface table, and fails on any difference in either direction:
    a surface the source certifies that the page does not name, a row the
    source no longer runs, a status that disagrees with the calls, or a call
    whose surface this test cannot resolve to a literal.
    """

    def test_certified_surfaces_table_matches_the_matrix_source(self):
        calls, unresolvable = matrix_surface_calls()
        self.assertEqual(unresolvable, [], "matrix surface arguments that are not literals")
        self.assertGreaterEqual(len(calls), 20, f"the scan found only {len(calls)} surfaces; it measured nothing")

        block = DOC_SURFACE_BLOCK.search(DOC.read_text(encoding="utf-8"))
        self.assertIsNotNone(block, "docs/ACCESSIBILITY-MATRIX.md has no surface table to check")
        rows: dict[tuple[str, str], str] = {}
        for line in block.group("body").splitlines():
            cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
            if len(cells) < 3 or not cells[0].startswith("`"):
                continue
            key = (cells[1].strip("`"), cells[0].strip("`"))
            self.assertNotIn(key, rows, f"the table lists {key} twice")
            rows[key] = cells[2]

        expected = {key: STATUS_FOR[frozenset(kinds)] for key, kinds in calls.items()}
        self.assertEqual(
            sorted(set(expected) - set(rows)), [],
            "surfaces the matrix source names that the document's table does not",
        )
        self.assertEqual(
            sorted(set(rows) - set(expected)), [],
            "rows in the document's table that no matrix call names",
        )
        for key in sorted(expected):
            with self.subTest(surface=key):
                self.assertEqual(rows[key], expected[key], "the table's status disagrees with the source's calls")


class CustomActionGateFixtureTests(unittest.TestCase):
    """The gate against synthetic trees, so red is proved rather than asserted."""

    def build_fixture(self, root: Path, sources: dict[str, str]) -> None:
        (root / "scripts").mkdir(parents=True, exist_ok=True)
        (root / "scripts/accessibility-custom-actions.sh").write_text(
            GATE.read_text(encoding="utf-8"), encoding="utf-8"
        )
        for scan_root in CustomActionGateTests.SCAN_ROOTS:
            directory = root / scan_root
            directory.mkdir(parents=True, exist_ok=True)
            (directory / "Placeholder.swift").write_text(
                "// no custom action here\n", encoding="utf-8"
            )
        for relative, body in sources.items():
            path = root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(body, encoding="utf-8")

    def gate(self, root: Path, *arguments: str):
        return run(
            ["bash", str(root / "scripts/accessibility-custom-actions.sh"), *arguments],
            cwd=root,
        )

    def test_every_pattern_in_the_derivation_produces_a_row(self):
        """A pattern nobody can make fire is a pattern that guards nothing."""
        samples = {
            "context_menu": ".contextMenu { Button(\"x\") {} }",
            "long_press_menu": "Menu(\"x\") {} primaryAction: { tap() }",
            "swipe_actions": ".swipeActions { Button(\"Delete\") {} }",
            "list_edit_action": ".onDelete(perform: remove)",
            "accessibility_action": ".accessibilityAction(named: \"Share\") {}",
            "long_press": ".onLongPressGesture { reveal() }",
            "drag_and_drop": ".draggable(url)",
            "raw_gesture": ".gesture(DragGesture())",
            "multi_tap": ".onTapGesture(count: 2) { zoom() }",
            "pull_to_refresh": ".refreshable { await reload() }",
            "uikit_interaction": "view.addGestureRecognizer(recognizer)",
        }
        declared = [mechanism for mechanism, _ in CustomActionGateTests().patterns()]
        self.assertEqual(
            sorted(samples), sorted(declared),
            "a mechanism was added or removed without a sample that makes it fire",
        )
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for mechanism, snippet in samples.items():
                with self.subTest(mechanism=mechanism):
                    self.build_fixture(
                        root,
                        {
                            "Packages/LibraryFeature/Sources/Probe.swift":
                                f"// probe\nfunc body() {{ Text(\"x\")\n    {snippet}\n}}\n"
                        },
                    )
                    self.gate(root, "--update")
                    recorded = (
                        root / "scripts/accessibility-custom-actions-inventory.txt"
                    ).read_text(encoding="utf-8")
                    self.assertIn(
                        f"Packages/LibraryFeature/Sources/Probe.swift {mechanism} 1",
                        recorded,
                    )

    def test_a_second_occurrence_on_one_line_is_a_second_site(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.build_fixture(
                root,
                {"Packages/LibraryFeature/Sources/Probe.swift":
                 "Text(\"x\").contextMenu { a() }.contextMenu { b() }\n"},
            )
            self.gate(root, "--update")
            recorded = (
                root / "scripts/accessibility-custom-actions-inventory.txt"
            ).read_text(encoding="utf-8")
            self.assertIn("Probe.swift context_menu 2", recorded)

    def test_drift_fails_in_both_directions(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.build_fixture(
                root,
                {"Packages/LibraryFeature/Sources/Probe.swift":
                 "Text(\"x\").contextMenu { a() }\n"},
            )
            self.gate(root, "--update")
            self.assertEqual(self.gate(root).returncode, 0)

            # A site appears.
            (root / "Packages/LibraryFeature/Sources/Probe.swift").write_text(
                "Text(\"x\").contextMenu { a() }\nText(\"y\").swipeActions { b() }\n",
                encoding="utf-8",
            )
            added = self.gate(root)
            self.assertEqual(added.returncode, 1)
            self.assertIn("in source, not committed", added.stderr)

            # A site the worklist names is gone.
            self.gate(root, "--update")
            (root / "Packages/LibraryFeature/Sources/Probe.swift").write_text(
                "Text(\"x\").contextMenu { a() }\n", encoding="utf-8"
            )
            removed = self.gate(root)
            self.assertEqual(removed.returncode, 1)
            self.assertIn("committed, not in source", removed.stderr)

    def test_a_scan_that_can_measure_nothing_fails_rather_than_matching_nothing(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.build_fixture(
                root,
                {"Packages/LibraryFeature/Sources/Probe.swift":
                 "Text(\"x\").contextMenu { a() }\n"},
            )
            self.gate(root, "--update")

            # A root that moved.
            moved = root / "Packages/QuizFeature/Sources"
            moved.rename(root / "Packages/QuizFeature/SourcesMoved")
            gone = self.gate(root)
            self.assertEqual(gone.returncode, 2)
            self.assertIn("cannot measure", gone.stderr)
            (root / "Packages/QuizFeature/SourcesMoved").rename(moved)

            # A root that holds no Swift.
            for swift in (root / "Packages/QuizFeature/Sources").glob("*.swift"):
                swift.unlink()
            empty = self.gate(root)
            self.assertEqual(empty.returncode, 2)
            self.assertIn("holds no Swift source", empty.stderr)

    def test_a_tree_with_no_site_at_all_is_refused_not_reported_in_sync(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.build_fixture(root, {})
            (root / "scripts/accessibility-custom-actions-inventory.txt").write_text(
                "# empty\n", encoding="utf-8"
            )
            vacuous = self.gate(root)
            self.assertEqual(vacuous.returncode, 2, vacuous.stdout + vacuous.stderr)
            self.assertIn("vacuous", vacuous.stderr)


if __name__ == "__main__":
    unittest.main()
