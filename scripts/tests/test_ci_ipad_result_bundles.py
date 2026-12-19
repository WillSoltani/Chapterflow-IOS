#!/usr/bin/env python3
"""The nightly iPad lane keeps one result bundle per pass, and has the time to finish.

The script half runs the real `scripts/ipad-ui-lane.sh` with a fake `xcrun` and
a fake `xcodebuild` first on `PATH`, so no simulator, no build and no network is
involved and the module runs on the Linux Plan job too. It fails closed:

- `CF_IPAD_DEVICE` names a simulator no machine has, so a run that reached a
  real `xcrun` would stop at the device lookup instead of measuring anything;
- before the script runs, `command -v` in the script's own environment has to
  resolve both tools to the fakes;
- each fake records every call and exits non-zero on any call it does not
  expect, and the tests require that list of unexpected calls to be empty.

The fake `xcodebuild` refuses a `-resultBundlePath` that already exists, as the
real one does, so two passes sharing one path fail here the way they would on a
runner. The workflow half reads `nightly-device-lanes.yml` as text and pins the
iPad job's budget, the lane's environment and the upload path, so reverting
either the script or the workflow alone fails this module.
"""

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
SCRIPT = ROOT / "scripts/ipad-ui-lane.sh"
NIGHTLY = ROOT / ".github/workflows/nightly-device-lanes.yml"
SCRIPT_WALL_CLOCK_SECONDS = 240
FAKE_DEVICE = "CF Stub iPad (no such simulator)"
FAKE_UDID = "CF-STUB-IPAD-0000"
KEY_PRESSING = ("testCommandFOpensTheSearchItIsNamedFor", "testCommandNumberShortcutsReachThePrimaryTabs")
RESULT_DIR_LINE = "CF_IPAD_RESULT_DIR: ${{ runner.temp }}/ipad-results"

FAKE_XCRUN = """#!{python}
import json, os, sys
args = sys.argv[1:]
state = os.environ["FAKE_STATE_DIR"]
udid = os.environ["FAKE_UDID"]
with open(os.path.join(state, "xcrun.calls"), "a") as record:
    record.write(json.dumps(args) + "\\n")
if args == ["simctl", "list", "devices", "available", "-j"]:
    print(json.dumps({{"devices": {{"com.apple.CoreSimulator.SimRuntime.iOS-26-5": [{{
        "name": os.environ["FAKE_DEVICE"], "udid": udid, "isAvailable": True,
        "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Stub",
    }}]}}}}))
    sys.exit(0)
if args in (["simctl", "boot", udid], ["simctl", "bootstatus", udid, "-b"], ["simctl", "shutdown", udid]):
    sys.exit(0)
if len(args) == 4 and args[:3] == ["simctl", "get_app_container", udid]:
    sys.exit(1)  # not installed: the purge has nothing to remove
with open(os.path.join(state, "unexpected.calls"), "a") as record:
    record.write(json.dumps(["xcrun", *args]) + "\\n")
print("fake xcrun: unexpected call " + json.dumps(args), file=sys.stderr)
sys.exit(97)
"""

FAKE_XCODEBUILD = """#!{python}
import json, os, sys
args = sys.argv[1:]
state = os.environ["FAKE_STATE_DIR"]
destination = "platform=iOS Simulator,id=" + os.environ["FAKE_UDID"]
with open(os.path.join(state, "xcodebuild.calls"), "a") as record:
    record.write(json.dumps(args) + "\\n")
def value(flag):
    return [args[i + 1] for i, arg in enumerate(args[:-1]) if arg == flag]
if args[:1] == ["test"] and value("-destination") == [destination]:
    for bundle in value("-resultBundlePath"):
        if os.path.exists(bundle):
            print("fake xcodebuild: result bundle path already exists: " + bundle, file=sys.stderr)
            sys.exit(65)
        os.makedirs(bundle)
    sys.exit(0)
if "-showBuildSettings" in args and value("-destination") == [destination]:
    print("    BUILT_PRODUCTS_DIR = " + os.path.join(state, "products"))
    sys.exit(0)
with open(os.path.join(state, "unexpected.calls"), "a") as record:
    record.write(json.dumps(["xcodebuild", *args]) + "\\n")
print("fake xcodebuild: unexpected call " + json.dumps(args), file=sys.stderr)
sys.exit(97)
"""


def calls(path: Path) -> list[list[str]]:
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line]


def result_bundles(call: list[str]) -> list[str]:
    return [call[i + 1] for i, arg in enumerate(call[:-1]) if arg == "-resultBundlePath"]


class LaneRun:
    """One run of the real lane script against the fake toolchain."""

    def __init__(self, directory: Path, result_dir: str | None, args: tuple[str, ...] = ()) -> None:
        self.bin = directory / "bin"
        self.state = directory / "state"
        for path in (self.bin, self.state):
            path.mkdir()
        for name, body in (("xcrun", FAKE_XCRUN), ("xcodebuild", FAKE_XCODEBUILD)):
            tool = self.bin / name
            tool.write_text(body.format(python=sys.executable), encoding="utf-8")
            tool.chmod(0o755)
        environment = {
            key: value for key, value in os.environ.items() if not key.startswith("CF_IPAD_")
        }
        environment.update({
            "PATH": f"{self.bin}{os.pathsep}{environment.get('PATH', '')}",
            "TMPDIR": str(directory),
            "FAKE_STATE_DIR": str(self.state),
            "FAKE_UDID": FAKE_UDID,
            "FAKE_DEVICE": FAKE_DEVICE,
            "CF_IPAD_DEVICE": FAKE_DEVICE,
            "CF_IPAD_LOG": str(directory / "ipad-lane.log"),
        })
        if result_dir is not None:
            environment["CF_IPAD_RESULT_DIR"] = result_dir
        self.environment = environment
        self.args = args

    def resolved_tools(self) -> list[str]:
        found = subprocess.run(
            ["bash", "-c", "command -v xcrun; command -v xcodebuild"],
            env=self.environment, check=False, text=True, capture_output=True, timeout=30,
        )
        return found.stdout.split()

    def run(self) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(SCRIPT), *self.args],
            cwd=ROOT, env=self.environment, check=False, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            timeout=SCRIPT_WALL_CLOCK_SECONDS,
        )

    def test_calls(self) -> list[list[str]]:
        return [call for call in calls(self.state / "xcodebuild.calls") if call[:1] == ["test"]]

    def unexpected(self) -> list[list[str]]:
        return calls(self.state / "unexpected.calls")


class IPadResultBundleTests(unittest.TestCase):
    def lane(self, directory: Path, result_dir: str | None, *args: str):
        lane = LaneRun(directory, result_dir, args)
        self.assertEqual(
            lane.resolved_tools(), [str(lane.bin / "xcrun"), str(lane.bin / "xcodebuild")],
            "xcrun and xcodebuild must resolve to the fakes before the real script runs",
        )
        result = lane.run()
        self.assertEqual(lane.unexpected(), [], result.stdout)
        self.assertNotIn(f"No available simulator named '{FAKE_DEVICE}'", result.stdout)
        return lane, result

    def test_each_default_pass_writes_its_own_bundle_under_the_directory(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            directory = Path(raw)
            results = directory / "ipad-results"
            lane, result = self.lane(directory, str(results))
            passes = lane.test_calls()
            # The main pass plus one rebooted pass per key-pressing journey.
            self.assertEqual(len(passes), 1 + len(KEY_PRESSING), result.stdout)
            bundles = [result_bundles(call) for call in passes]
            self.assertTrue(all(len(paths) == 1 for paths in bundles), bundles)
            paths = [Path(paths[0]) for paths in bundles]
            self.assertEqual(len(set(paths)), len(paths), f"passes share a bundle path: {paths}")
            for path in paths:
                self.assertEqual(path.parent, results, path)
                self.assertTrue(path.name.endswith(".xcresult"), path)
                self.assertTrue(path.is_dir(), f"the fake xcodebuild never wrote {path}")
            self.assertNotIn("result bundle path already exists", result.stdout)

    def test_an_explicit_selection_also_writes_a_bundle_under_the_directory(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            directory = Path(raw)
            results = directory / "ipad-results"
            only = "-only-testing:ChapterFlowUITests/IPadContextJourneyTests/testDiscoverOpensFromHomeWithOneTap"
            lane, result = self.lane(directory, str(results), only)
            passes = lane.test_calls()
            self.assertEqual(len(passes), 1, result.stdout)
            self.assertIn(only, passes[0])
            paths = result_bundles(passes[0])
            self.assertEqual(len(paths), 1, passes[0])
            self.assertEqual(Path(paths[0]).parent, results)

    def test_no_bundle_path_when_the_directory_is_unset(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            lane, result = self.lane(Path(raw), None)
            passes = lane.test_calls()
            self.assertEqual(len(passes), 1 + len(KEY_PRESSING), result.stdout)
            for call in passes:
                self.assertNotIn("-resultBundlePath", call)

    def test_the_script_keeps_its_own_default_bound(self) -> None:
        self.assertIn('LANE_TIMEOUT="${CF_IPAD_LANE_TIMEOUT:-3600}"', SCRIPT.read_text(encoding="utf-8"))


def ipad_job(source: str) -> str:
    jobs = source.split("\njobs:\n", 1)[1]
    match = re.search(r"(?ms)^  ipad:\n(.*?)(?=^  [\w-]+:\n|\Z)", jobs)
    if match is None:
        raise AssertionError("nightly-device-lanes.yml has no ipad job")
    return match.group(1)


def step(job: str, name: str) -> str:
    match = re.search(rf"(?ms)^      - name: {re.escape(name)}\n(.*?)(?=^      - |\Z)", job)
    if match is None:
        raise AssertionError(f"ipad job has no step named {name!r}")
    return match.group(1)


class IPadNightlyWorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.job = ipad_job(NIGHTLY.read_text(encoding="utf-8"))

    def test_the_ipad_job_has_the_time_the_lane_is_given(self) -> None:
        timeouts = re.findall(r"(?m)^    timeout-minutes: (\d+)$", self.job)
        self.assertEqual(timeouts, ["150"])
        lane = re.findall(r'(?m)^          CF_IPAD_LANE_TIMEOUT: "(\d+)"$', step(self.job, "Run iPad journeys"))
        self.assertEqual(lane, ["7200"])
        # The lane's own bound has to end before GitHub's does, or the job is
        # cancelled without the lane's diagnosis.
        self.assertLess(int(lane[0]), int(timeouts[0]) * 60)

    def test_the_lane_writes_its_bundles_under_runner_temp(self) -> None:
        run = step(self.job, "Run iPad journeys")
        self.assertIn(f"          {RESULT_DIR_LINE}\n", run)
        self.assertIn("          CF_IPAD_LOG: ${{ runner.temp }}/ipad-lane.log\n", run)

    def test_the_diagnostics_upload_keeps_the_log_and_the_bundles(self) -> None:
        upload = step(self.job, "Upload iPad diagnostics")
        self.assertIn("if: ${{ failure() || cancelled() }}", upload)
        block = re.search(r"(?m)^          path: \|\n((?:            \S.*\n)+)", upload)
        self.assertIsNotNone(block, upload)
        paths = [line.strip() for line in block.group(1).splitlines()]
        self.assertIn("${{ runner.temp }}/ipad-lane.log", paths)
        self.assertTrue(
            any(path.rstrip("/") == "${{ runner.temp }}/ipad-results" for path in paths), paths
        )


if __name__ == "__main__":
    unittest.main()
