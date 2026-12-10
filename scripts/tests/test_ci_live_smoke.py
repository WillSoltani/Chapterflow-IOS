#!/usr/bin/env python3
"""The real-API smoke script refuses, bounds, cleans up and counts (NL-runtime-probe-05).

These tests run the real `scripts/ci/live_smoke.sh` with a fake `xcodebuild`
and a fake `xcrun` first on `PATH`, against a tiny throwaway git repository
(`CF_LIVE_SMOKE_REPO`), so no build, no simulator and no network is involved
and the module runs on the Linux Plan job too. The fake `xcodebuild` records
its arguments, the `TEST_RUNNER_CF_REAL_API` it received and whether the
configuration copy existed while it ran; it writes a result bundle directory
and exits with `FAKE_XCODEBUILD_RC`. The fake `xcrun` answers
`xcresulttool get test-results summary|tests` from fixture JSON and accepts
the `simctl` calls. Every script run is bounded here with a wall-clock timeout,
so a script that hangs fails the test instead of hanging the suite.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/ci/live_smoke.sh"
EXAMPLE_CONFIG = ROOT / "Secrets.example.xcconfig"
SCRIPT_WALL_CLOCK_SECONDS = 90
SMOKE_TESTS = ("testRealAPIGuestShell", "testRealCatalogLoads")

FAKE_XCODEBUILD = """#!/bin/bash
# Fake xcodebuild for the live-smoke tests.
if [[ "$1" == build-for-testing ]]; then
  printf '%s\\n' "$@" > "$FAKE_STATE_DIR/build.args"
  [[ "$FAKE_XCODEBUILD_HANG_IN_BUILD" == 1 ]] || exit 0
fi
{
  printf 'cwd=%s\\n' "$PWD"
  printf 'TEST_RUNNER_CF_REAL_API=%s\\n' "${TEST_RUNNER_CF_REAL_API-<unset>}"
  printf 'CF_REAL_API=%s\\n' "${CF_REAL_API-<unset>}"
  if [[ -f "$PWD/Secrets.xcconfig" ]]; then printf 'config_copy=present\\n'; else printf 'config_copy=absent\\n'; fi
  for arg in "$@"; do printf 'arg=%s\\n' "$arg"; done
} > "$FAKE_STATE_DIR/xcodebuild.record"
if [[ -f "$PWD/Secrets.xcconfig" ]]; then cp "$PWD/Secrets.xcconfig" "$FAKE_STATE_DIR/config-seen.xcconfig"; fi
result=""
previous=""
for arg in "$@"; do
  if [[ "$previous" == "-resultBundlePath" ]]; then result="$arg"; fi
  previous="$arg"
done
if [[ -n "$result" && "${FAKE_NO_BUNDLE-0}" != 1 ]]; then mkdir -p "$result"; fi
if [[ "${FAKE_XCODEBUILD_IGNORE_TERM-0}" == 1 ]]; then trap '' TERM; fi
if [[ "${FAKE_XCODEBUILD_HANG-0}" == 1 ]]; then
  sleep 300 &
  printf '%s\\n' "$!" > "$FAKE_STATE_DIR/xcodebuild.child${FAKE_PID_SUFFIX-}"
  printf '%s\\n' "$$" > "$FAKE_STATE_DIR/xcodebuild.pid${FAKE_PID_SUFFIX-}"
  sleep 300
fi
exit "${FAKE_XCODEBUILD_RC-0}"
"""

FAKE_XCRUN = """#!/bin/bash
# Fake xcrun for the live-smoke tests.
printf '%s\\n' "$*" >> "$FAKE_STATE_DIR/xcrun.calls"
case "$1 $2 $3 $4" in
  "otool -s __TEXT __entitlements")
    [[ "$5" == -arch && "$6" == "$(uname -m)" ]] || exit 64
    python3 -c '
import os
import plistlib
import sys

group = "group.com.other" if os.environ.get("FAKE_MISSING_APP_GROUP") == "1" else "group.com.chapterflow"
payload = plistlib.dumps({"com.apple.security.application-groups": [group]})
width = 4 if sys.argv[1] == "arm64" else 1
print("Contents of (__TEXT,__entitlements) section")
for offset in range(0, len(payload), 16):
    line = payload[offset:offset + 16]
    words = (line[i:i + width][::-1].hex() for i in range(0, len(line), width))
    print(f"{offset:016x}", " ".join(words))
' "$6"
    exit $? ;;

  "xcresulttool get test-results summary") cat "$FAKE_SUMMARY_JSON"; exit 0 ;;
  "xcresulttool get test-results tests") cat "$FAKE_TESTS_JSON"; exit 0 ;;
esac
if [[ "$1" == simctl ]]; then exit 0; fi
echo "fake xcrun: unexpected call $*" >&2
exit 64
"""

VALID_CONFIG = """// Synthetic production-shaped configuration (no real value).
API_BASE_URL = https:/$()/app.chapterflow.ca/app/api
COGNITO_REGION = us-east-1
COGNITO_USER_POOL_ID = us-east-1_Ab12Cd34E
COGNITO_CLIENT_ID = 1a2b3c4d5e6f7g8h9i0j1k2l3m
COGNITO_DOMAIN = auth.chapterflow.ca
SENTRY_DSN = https:/$()/0123456789abcdef@o1.ingest.sentry.io/1
SK_MONTHLY_PRODUCT_ID = com.chapterflow.pro.monthly
SK_ANNUAL_PRODUCT_ID = com.chapterflow.pro.annual
SK_ANNUAL_UPFRONT_PRODUCT_ID =
"""
SECRET_VALUES = ("us-east-1_Ab12Cd34E", "1a2b3c4d5e6f7g8h9i0j1k2l3m", "0123456789abcdef")


def summary(*, total: int, passed: int, failed: int = 0, skipped: int = 0) -> dict:
    return {
        "result": "Passed" if passed == total and total and not failed and not skipped else (
            "Failed" if failed else "Skipped" if skipped else "unknown"
        ),
        "totalTestCount": total,
        "passedTests": passed,
        "failedTests": failed,
        "skippedTests": skipped,
        "expectedFailures": 0,
    }


def tests_tree(results: dict[str, str]) -> dict:
    cases = [
        {"nodeType": "Test Case", "name": f"{name}()",
         "nodeIdentifier": f"SmokeLaneTests/{name}()", "result": result}
        for name, result in results.items()
    ]
    return {"testNodes": [{"nodeType": "Test Plan", "name": "ChapterFlow", "children": [
        {"nodeType": "UI test bundle", "name": "ChapterFlowUITests", "children": [
            {"nodeType": "Test Suite", "name": "SmokeLaneTests", "children": cases}]}]}]}


class SmokeHarness:
    """A fake toolchain, a throwaway repository and a scratch root for one test."""

    def __init__(self, directory: Path) -> None:
        self.directory = directory
        self.bin = directory / "bin"
        self.state = directory / "state"
        self.scratch = directory / "scratch"
        self.repo = directory / "repo"
        for path in (self.bin, self.state, self.scratch, self.repo):
            path.mkdir()
        for name, body in (("xcodebuild", FAKE_XCODEBUILD), ("xcrun", FAKE_XCRUN)):
            tool = self.bin / name
            tool.write_text(body, encoding="utf-8")
            tool.chmod(0o755)
        (self.repo / "README").write_text("throwaway\n", encoding="utf-8")
        git = ["git", "-C", str(self.repo)]
        subprocess.run([*git, "init", "-q"], check=True)
        subprocess.run([*git, "add", "README"], check=True)
        subprocess.run(
            [*git, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"],
            check=True,
        )
        self.set_results(summary(total=2, passed=2), {name: "Passed" for name in SMOKE_TESTS})

    def set_results(self, summary_payload: dict, tests: dict[str, str]) -> None:
        (self.state / "summary.json").write_text(json.dumps(summary_payload), encoding="utf-8")
        (self.state / "tests.json").write_text(json.dumps(tests_tree(tests)), encoding="utf-8")

    def config(self, text: str) -> Path:
        path = self.directory / "production.xcconfig"
        path.write_text(text, encoding="utf-8")
        return path

    def environment(self, **extra: str) -> dict[str, str]:
        environment = os.environ.copy()
        environment.pop("TEST_RUNNER_CF_REAL_API", None)
        environment.pop("CF_REAL_API", None)
        environment.update({
            "PATH": f"{self.bin}{os.pathsep}{environment.get('PATH', '')}",
            "FAKE_STATE_DIR": str(self.state),
            "FAKE_SUMMARY_JSON": str(self.state / "summary.json"),
            "FAKE_TESTS_JSON": str(self.state / "tests.json"),
            "CF_LIVE_SMOKE_REPO": str(self.repo),
            "CF_LIVE_SMOKE_SCRATCH": str(self.scratch),
            "CF_LIVE_SMOKE_SIMULATOR_UDID": "FAKE-SIMULATOR",
        })
        environment.update(extra)
        return environment

    def run(self, config: Path, **extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(SCRIPT), str(config)],
            cwd=self.directory,
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env=self.environment(**extra),
            timeout=SCRIPT_WALL_CLOCK_SECONDS,
        )

    @property
    def xcodebuild_record(self) -> Path:
        return self.state / "xcodebuild.record"

    def record(self) -> list[str]:
        return self.xcodebuild_record.read_text(encoding="utf-8").splitlines()

    def leftovers(self) -> list[Path]:
        """Every configuration copy, worktree or DerivedData the run left behind."""
        found = list(self.scratch.rglob("Secrets.xcconfig"))
        found += [p for p in self.scratch.rglob("worktree") if p.is_dir()]
        found += [p for p in self.scratch.rglob("DerivedData") if p.is_dir()]
        return found

    def registered_worktrees(self) -> list[str]:
        listing = subprocess.run(
            ["git", "-C", str(self.repo), "worktree", "list", "--porcelain"],
            check=True, text=True, stdout=subprocess.PIPE,
        ).stdout
        return [line for line in listing.splitlines() if line.startswith("worktree ")]


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    # A zombie has exited; only a running process is a survivor.
    state = subprocess.run(
        ["ps", "-o", "stat=", "-p", str(pid)], check=False, text=True, stdout=subprocess.PIPE
    ).stdout.strip()
    return bool(state) and not state.startswith("Z")


class LiveSmokeScriptTests(unittest.TestCase):
    def setUp(self) -> None:
        self._directory = tempfile.TemporaryDirectory()
        self.addCleanup(self._directory.cleanup)
        self.harness = SmokeHarness(Path(self._directory.name))

    def assertRefusedBeforeBuild(self, result: subprocess.CompletedProcess[str]) -> None:
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotEqual(result.returncode, 124, result.stdout)
        self.assertFalse(self.harness.xcodebuild_record.exists(), "xcodebuild was invoked")
        self.assertFalse((self.harness.state / "xcrun.calls").exists(), "xcrun was invoked")
        self.assertEqual(list(self.harness.scratch.iterdir()), [], "a run directory was created")
        self.assertEqual(len(self.harness.registered_worktrees()), 1, "a worktree was added")

    def test_template_config_is_refused_before_build(self) -> None:
        result = self.harness.run(EXAMPLE_CONFIG)
        self.assertRefusedBeforeBuild(result)
        self.assertEqual(result.returncode, 2, result.stdout)
        for key in ("API_BASE_URL", "COGNITO_USER_POOL_ID", "COGNITO_CLIENT_ID", "COGNITO_DOMAIN"):
            self.assertIn(key, result.stdout)
        # No value of the template, and no line of the file, reaches the output.
        for line in EXAMPLE_CONFIG.read_text(encoding="utf-8").splitlines():
            if "=" not in line or line.lstrip().startswith("//"):
                continue
            value = line.split("=", 1)[1].strip()
            if value:
                self.assertNotIn(value, result.stdout)
        for fragment in ("example.com", "XXXX", "your-domain", "chapterflow.example"):
            self.assertNotIn(fragment, result.stdout)

    def failing_keys(self, output: str) -> list[str]:
        """The "<KEY>: <category>" lines the refusal printed, in order."""
        self.assertIn("REFUSED before any build; failing keys:", output)
        listing = output.split("failing keys:", 1)[1]
        return [line.strip() for line in listing.splitlines() if line.startswith("  ")]

    def test_each_refusal_category_names_the_key_and_never_the_value(self) -> None:
        # The script header and docs/ios/CI_PERFORMANCE_AND_OPTIMIZATION.md say a
        # read key that is missing, empty, an unexpanded build-setting reference
        # or a template/placeholder value is refused before any build. One
        # synthetic configuration per key and category: exit 2, no xcodebuild or
        # xcrun call, exactly that key and category named, and no value printed.
        required = ("API_BASE_URL", "COGNITO_REGION", "COGNITO_USER_POOL_ID",
                    "COGNITO_CLIENT_ID", "COGNITO_DOMAIN")
        optional = ("SK_MONTHLY_PRODUCT_ID", "SK_ANNUAL_PRODUCT_ID",
                    "SK_ANNUAL_UPFRONT_PRODUCT_ID", "SENTRY_DSN")
        valid_lines = VALID_CONFIG.splitlines()

        def with_key(key: str, value: str | None) -> str:
            """VALID_CONFIG with KEY's line replaced (or removed when value is None)."""
            lines = [line for line in valid_lines if not line.startswith(f"{key} ")]
            if value is not None:
                lines.append(f"{key} = {value}".rstrip())
            return "\n".join(lines) + "\n"

        cases: list[tuple[str, str, str | None, str]] = []
        for key in required:
            cases.append((key, "missing", None, "missing"))
            cases.append((key, "empty", "", "empty"))
            cases.append((key, "unexpanded $()", f"$(CF_SMOKE_{key})", "unexpanded build-setting reference"))
            cases.append((key, "unexpanded ${}", f"${{CF_SMOKE_{key}}}", "unexpanded build-setting reference"))
        # The production URL written with a host reference left unresolved.
        cases.append(("API_BASE_URL", "unexpanded host", "https:/$()/$(CF_SMOKE_HOST)/app/api",
                      "unexpanded build-setting reference"))
        # Optional keys are checked when they carry a value.
        for key in optional:
            cases.append((key, "unexpanded $()", f"$(CF_SMOKE_{key})", "unexpanded build-setting reference"))
            cases.append((key, "template", "com.example.cfsmoke.product", "template value"))
            cases.append((key, "placeholder", "XXXXXXXXXXXX", "placeholder value"))

        for key, label, value, category in cases:
            with self.subTest(key=key, case=label):
                # A case that leaked into a build must not fail the cases after it.
                for leftover in self.harness.state.iterdir():
                    if leftover.name not in ("summary.json", "tests.json"):
                        leftover.unlink()
                for run_directory in self.harness.scratch.iterdir():
                    shutil.rmtree(run_directory)
                result = self.harness.run(self.harness.config(with_key(key, value)))
                self.assertRefusedBeforeBuild(result)
                self.assertEqual(result.returncode, 2, result.stdout)
                self.assertEqual(self.failing_keys(result.stdout), [f"{key}: {category}"], result.stdout)
                if value:
                    self.assertNotIn(value, result.stdout)
                    self.assertNotIn(value.replace("$()", ""), result.stdout)
                for secret in SECRET_VALUES:
                    self.assertNotIn(secret, result.stdout)

        # Controls: an optional key that is empty or absent is not a refusal,
        # so the run reaches xcodebuild.
        without_optional = "\n".join(
            line for line in valid_lines if not line.startswith(optional)
        ) + "\n"
        for label, text in (("optional keys empty", VALID_CONFIG.replace(
                "SK_MONTHLY_PRODUCT_ID = com.chapterflow.pro.monthly", "SK_MONTHLY_PRODUCT_ID =")),
                ("optional keys absent", without_optional)):
            with self.subTest(control=label):
                self.harness.xcodebuild_record.unlink(missing_ok=True)
                result = self.harness.run(self.harness.config(text))
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertTrue(self.harness.xcodebuild_record.exists(), result.stdout)

    def test_api_base_url_other_than_app_api_is_refused_before_build(self) -> None:
        refused = {
            "origin only": "https:/$()/app.chapterflow.ca",
            "trailing slash": "https:/$()/app.chapterflow.ca/app/api/",
            "another host": "https:/$()/api.chapterflow.app/app/api",
            "another path": "https:/$()/app.chapterflow.ca/api",
            "single nesting": "https:/$()/app.chapterflow.ca/app",
            "plain http": "http:/$()/app.chapterflow.ca/app/api",
        }
        for label, value in refused.items():
            with self.subTest(label):
                for leftover in self.harness.state.iterdir():
                    if leftover.name not in ("summary.json", "tests.json"):
                        leftover.unlink()
                config = self.harness.config(
                    VALID_CONFIG.replace("https:/$()/app.chapterflow.ca/app/api", value)
                )
                result = self.harness.run(config)
                self.assertRefusedBeforeBuild(result)
                self.assertEqual(result.returncode, 2, result.stdout)
                self.assertIn("API_BASE_URL", result.stdout)
                self.assertNotIn(value.replace("$()", ""), result.stdout.replace(
                    "https://app.chapterflow.ca/app/api", ""))
                for secret in SECRET_VALUES:
                    self.assertNotIn(secret, result.stdout)

        # The exact value passes this check: the run reaches xcodebuild.
        result = self.harness.run(self.harness.config(VALID_CONFIG))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertTrue(self.harness.xcodebuild_record.exists())

    def test_the_smoke_build_is_ad_hoc_signed(self) -> None:
        run = self.harness.run(self.harness.config(VALID_CONFIG))
        self.assertEqual(run.returncode, 0, run.stdout)
        args = (self.harness.state / "build.args").read_text().splitlines()
        self.assertEqual(args[0], "build-for-testing")
        self.assertIn("CODE_SIGN_IDENTITY=-", args)
        self.assertIn("CODE_SIGNING_REQUIRED=YES", args)
        self.assertIn("CODE_SIGNING_ALLOWED=YES", args)
        self.assertIn("group.com.chapterflow", run.stdout)

    def test_a_build_without_the_app_group_entitlement_stops_before_tests(self) -> None:
        run = self.harness.run(self.harness.config(VALID_CONFIG), FAKE_MISSING_APP_GROUP="1")
        self.assertEqual(run.returncode, 5, run.stdout)
        self.assertIn("APP_GROUP_ENTITLEMENT_MISSING", run.stdout)
        self.assertFalse(self.harness.xcodebuild_record.exists())
        calls = (self.harness.state / "xcrun.calls").read_text()
        self.assertIn("otool -s __TEXT __entitlements", calls)
        self.assertNotIn("xcresulttool", calls)

    def test_the_ci_doc_describes_the_signed_smoke_and_every_exit(self) -> None:
        # docs/ios/CI_PERFORMANCE_AND_OPTIMIZATION.md section 11.2 claims what
        # the script does, in the script's order, and names every exit code.
        doc = (ROOT / "docs/ios/CI_PERFORMANCE_AND_OPTIMIZATION.md").read_text()
        prose = " ".join(doc.split("### 11.2 ", 1)[1].split("\n## ", 1)[0].split())
        script = SCRIPT.read_text()
        steps = (
            "xcodebuild build-for-testing",
            "CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES",
            "__TEXT __entitlements",
            "APP_GROUP_ENTITLEMENT_MISSING",
            "xcodebuild test-without-building",
        )
        # The fake-toolchain tests above pin that the script runs them in this order.
        positions = [prose.find(step) for step in steps]
        self.assertNotIn(-1, positions, list(zip(steps, positions)))
        self.assertEqual(positions, sorted(positions), list(zip(steps, positions)))
        self.assertIsNone(re.search(r"xcodebuild test(?!-)", prose))
        self.assertIn("__TEXT,__entitlements", prose)
        self.assertIn("never `codesign -d --entitlements`", prose)
        codes = set(re.findall(r"(?m)^[^#\n]*\bexit ([0-9])\b", script))
        self.assertTrue({"1", "2", "3", "4", "5"} <= codes, codes)
        for code in sorted(codes):
            self.assertRegex(prose, rf"\bexit {code}\b|\b{code} is (?:a|an|the)\b", code)

    def test_runner_receives_TEST_RUNNER_CF_REAL_API(self) -> None:
        result = self.harness.run(self.harness.config(VALID_CONFIG), CF_REAL_API="1")
        self.assertEqual(result.returncode, 0, result.stdout)
        record = self.harness.record()
        self.assertIn("TEST_RUNNER_CF_REAL_API=1", record)
        self.assertIn("arg=test-without-building", record)
        self.assertIn("arg=-only-testing:ChapterFlowUITests/SmokeLaneTests", record)
        self.assertEqual(
            sum(1 for line in record if line.startswith("arg=-only-testing")), 1, record
        )
        args = [line[4:] for line in record if line.startswith("arg=")]
        derived = Path(args[args.index("-derivedDataPath") + 1])
        bundle = Path(args[args.index("-resultBundlePath") + 1])
        for path in (derived, bundle):
            self.assertTrue(path.is_relative_to(self.harness.scratch), path)
        cwd = Path(next(line[4:] for line in record if line.startswith("cwd=")))
        self.assertTrue(cwd.is_relative_to(self.harness.scratch), cwd)
        self.assertNotEqual(cwd.resolve(), ROOT.resolve())
        self.assertIn("config_copy=present", record)
        # The copy blanks SENTRY_DSN (last assignment wins), so the run never contacts Sentry.
        seen = (self.harness.state / "config-seen.xcconfig").read_text(encoding="utf-8")
        self.assertEqual(seen.rstrip().splitlines()[-1].strip(), "SENTRY_DSN =")
        self.assertIn("PASSED: 2 of 2 SmokeLaneTests tests executed and passed, 0 skipped",
                      result.stdout)
        for secret in SECRET_VALUES:
            self.assertNotIn(secret, result.stdout)

    def test_a_run_with_skipped_smoke_tests_fails(self) -> None:
        scenarios = {
            "both skipped (a bare CF_REAL_API=1 run)": (
                summary(total=2, passed=0, skipped=2),
                {name: "Skipped" for name in SMOKE_TESTS},
            ),
            "one skipped": (
                summary(total=2, passed=1, skipped=1),
                {SMOKE_TESTS[0]: "Passed", SMOKE_TESTS[1]: "Skipped"},
            ),
            "one test missing": (
                summary(total=1, passed=1),
                {SMOKE_TESTS[0]: "Passed"},
            ),
            "nothing executed": (summary(total=0, passed=0), {}),
            "one failed": (
                summary(total=2, passed=1, failed=1),
                {SMOKE_TESTS[0]: "Passed", SMOKE_TESTS[1]: "Failed"},
            ),
            # Neither source is trusted alone: each check below is the only one
            # that sees its defect.
            "the summary counts a skip the test list does not show": (
                {**summary(total=2, passed=2), "skippedTests": 1},
                {name: "Passed" for name in SMOKE_TESTS},
            ),
            "the summary passed count is short": (
                {**summary(total=2, passed=2), "passedTests": 1},
                {name: "Passed" for name in SMOKE_TESTS},
            ),
            "the summary total is not the suite size": (
                {**summary(total=2, passed=2), "totalTestCount": 3},
                {name: "Passed" for name in SMOKE_TESTS},
            ),
            "the summary result is not Passed": (
                {**summary(total=2, passed=2), "result": "Skipped"},
                {name: "Passed" for name in SMOKE_TESTS},
            ),
            "the test list shows a skip the summary does not count": (
                summary(total=2, passed=2),
                {SMOKE_TESTS[0]: "Passed", SMOKE_TESTS[1]: "Skipped"},
            ),
            "an unexpected test ran beside the two": (
                summary(total=2, passed=2),
                {**{name: "Passed" for name in SMOKE_TESTS}, "testSomethingElse": "Passed"},
            ),
        }
        config = self.harness.config(VALID_CONFIG)
        for label, (summary_payload, tests) in scenarios.items():
            with self.subTest(label):
                self.harness.set_results(summary_payload, tests)
                result = self.harness.run(config)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn("FAILED", result.stdout)
                self.assertNotIn("PASSED", result.stdout)
                self.assertEqual(self.harness.leftovers(), [])

        with self.subTest("a passing bundle with a failing xcodebuild exit"):
            self.harness.set_results(summary(total=2, passed=2), {n: "Passed" for n in SMOKE_TESTS})
            result = self.harness.run(config, FAKE_XCODEBUILD_RC="65")
            self.assertEqual(result.returncode, 1, result.stdout)

        with self.subTest("no result bundle"):
            result = self.harness.run(config, FAKE_NO_BUNDLE="1")
            self.assertEqual(result.returncode, 1, result.stdout)

        with self.subTest("control: two executed, two passed, none skipped"):
            result = self.harness.run(config)
            self.assertEqual(result.returncode, 0, result.stdout)

    def test_the_config_copy_is_removed_on_failure(self) -> None:
        config = self.harness.config(VALID_CONFIG)
        with self.subTest("xcodebuild fails"):
            result = self.harness.run(config, FAKE_XCODEBUILD_RC="65")
            self.assertEqual(result.returncode, 1, result.stdout)
            self.assertIn("config_copy=present", self.harness.record())
            self.assertEqual(self.harness.leftovers(), [])
            self.assertEqual(len(self.harness.registered_worktrees()), 1)

        with self.subTest("the run is terminated mid-build"):
            self.harness.xcodebuild_record.unlink()
            process = subprocess.Popen(
                ["bash", str(SCRIPT), str(config)],
                cwd=self.harness.directory,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                env=self.harness.environment(FAKE_XCODEBUILD_HANG="1"),
            )
            try:
                deadline = time.monotonic() + 30
                pid_file = self.harness.state / "xcodebuild.pid"
                while not pid_file.exists() and time.monotonic() < deadline:
                    time.sleep(0.1)
                self.assertTrue(pid_file.exists(), "the fake xcodebuild never started")
                process.send_signal(signal.SIGTERM)
                output, _ = process.communicate(timeout=SCRIPT_WALL_CLOCK_SECONDS)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate()
            self.assertNotEqual(process.returncode, 0, output)
            self.assertIn("config_copy=present", self.harness.record())
            self.assertEqual(self.harness.leftovers(), [], output)
            self.assertEqual(len(self.harness.registered_worktrees()), 1)
            for name in ("xcodebuild.pid", "xcodebuild.child"):
                pid = int((self.harness.state / name).read_text(encoding="utf-8"))
                deadline = time.monotonic() + 15
                while alive(pid) and time.monotonic() < deadline:
                    time.sleep(0.2)
                self.assertFalse(alive(pid), f"{name} {pid} survived the run")

    def test_a_hung_run_is_killed_by_the_scripts_own_bound(self) -> None:
        config = self.harness.config(VALID_CONFIG)
        for label, extra in (
            ("a hung xcodebuild and its child", {}),
            ("a group that ignores SIGTERM", {"FAKE_XCODEBUILD_IGNORE_TERM": "1"}),
        ):
            with self.subTest(label):
                for name in ("xcodebuild.pid", "xcodebuild.child"):
                    (self.harness.state / name).unlink(missing_ok=True)
                started = time.monotonic()
                result = self.harness.run(
                    config, FAKE_XCODEBUILD_HANG="1", CF_LIVE_SMOKE_BOUND_SECONDS="4",
                    FAKE_PID_SUFFIX=".pending", FAKE_XCODEBUILD_HANG_IN_BUILD="1", **extra
                )
                self.assertLess(time.monotonic() - started, 60)
                self.assertEqual(result.returncode, 3, result.stdout)
                self.assertIn("bound", result.stdout)
                self.assertEqual(self.harness.leftovers(), [])
                def publish_pid_files() -> None:
                    for name in ("xcodebuild.pid", "xcodebuild.child"):
                        pending = self.harness.state / f"{name}.pending"
                        if pending.exists():
                            pending.rename(self.harness.state / name)

                publish = threading.Timer(0.5, publish_pid_files)
                publish.start()
                self.addCleanup(publish.join)
                for name in ("xcodebuild.pid", "xcodebuild.child"):
                    pid_file = self.harness.state / name
                    deadline = time.monotonic() + 5
                    while not pid_file.exists() and time.monotonic() < deadline:
                        time.sleep(0.1)
                    self.assertTrue(pid_file.exists(), f"the fake xcodebuild did not record {name}")
                    pid = int(pid_file.read_text(encoding="utf-8"))
                    deadline = time.monotonic() + 15
                    while alive(pid) and time.monotonic() < deadline:
                        time.sleep(0.2)
                    self.assertFalse(alive(pid), f"{name} {pid} survived the bound")


if __name__ == "__main__":
    unittest.main()
