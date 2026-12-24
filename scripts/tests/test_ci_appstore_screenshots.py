"""Exercise the screenshot verifier against real PNG bytes and a local Git history."""

from functools import lru_cache
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib


VERIFIER = Path(__file__).resolve().parents[1] / "appstore/verify_screenshots.py"
SLUGS = ("01-home", "02-book-detail", "03-reader")
SETS = {"iphone-6.9": (1320, 2868), "ipad-13": (2064, 2752)}
PENDING = "NOT FOR SUBMISSION — OD-22 pending"


@lru_cache(maxsize=8)
def png(width, height, alpha=False):
    def chunk(kind, payload):
        return (
            struct.pack(">I", len(payload)) + kind + payload
            + struct.pack(">I", zlib.crc32(kind + payload))
        )

    row = bytes(1 + width * (4 if alpha else 3))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6 if alpha else 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(row * height))
        + chunk(b"IEND", b"")
    )


class VerifyScreenshotsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name)
        self.root = self.repo / "docs/appstore/screenshots"
        self.root.mkdir(parents=True)
        self.project = self.repo / "ChapterFlow.xcodeproj/project.pbxproj"
        self.project.parent.mkdir()
        self.family("1")
        self.source = self.repo / "ChapterFlow/App.swift"
        self.source.parent.mkdir()
        self.source.write_text("// capture source\n")
        self.git("init", "-q")
        self.commit()
        self.revision = self.git("rev-parse", "HEAD").strip()
        self.write_plan(SLUGS)

    def git(self, *args):
        return subprocess.check_output(
            ["git", "-C", str(self.repo), "-c", "core.hooksPath=/dev/null",
             "-c", "commit.gpgsign=false", "-c", "user.name=Fixture",
             "-c", "user.email=screenshots@example.invalid", *args],
            text=True,
        )

    def commit(self):
        self.git("add", ".")
        self.git("commit", "-qm", "Fixture")

    def family(self, value):
        self.project.write_text(
            f'buildSettings = {{ PRODUCT_BUNDLE_IDENTIFIER = com.chapterflow.ios; '
            f'TARGETED_DEVICE_FAMILY = "{value}"; }};\n'
            'buildSettings = { PRODUCT_BUNDLE_IDENTIFIER = com.chapterflow.ios.uitests; '
            'TARGETED_DEVICE_FAMILY = "1,2"; };\n'
        )

    def write_plan(self, slugs):
        (self.root / "plan.json").write_text(json.dumps({"slugs": list(slugs)}))

    def write_set(self, name="iphone-6.9", slugs=SLUGS, changed=None, status=PENDING, source=None):
        folder = self.root / name
        folder.mkdir(exist_ok=True)
        entries = []
        for slug in slugs:
            entry = {"slug": slug, "labels": ["Keep reading"], "filename": f"{slug}.png"}
            pixels = png(*SETS[name])
            if changed and slug == slugs[0]:
                pixels, overrides = changed
                entry.update(overrides)
            entry.setdefault("sha256", hashlib.sha256(pixels).hexdigest())
            (folder / entry["filename"]).write_bytes(pixels)
            entries.append(entry)
        manifest = {"sourceCommit": source or self.revision, "submissionStatus": status, "screens": entries}
        (folder / "manifest.json").write_text(json.dumps(manifest))

    def verify(self, *args, exit_code=0, message=None):
        result = subprocess.run(
            [sys.executable, str(VERIFIER), "--repo", str(self.repo), *args],
            capture_output=True, text=True,
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, exit_code, output)
        if message:
            self.assertIn(message, output)

    def test_repository_plan_is_the_images_the_capture_tests_take(self):
        repo = Path(__file__).resolve().parents[2]
        plan = json.loads((repo / "docs/appstore/screenshots/plan.json").read_text())["slugs"]
        self.assertEqual(plan, ["01-home", "02-book-detail", "03-reader", "04-quiz", "05-review"])
        tests = (repo / "ChapterFlowUITests/Screenshots/AppStoreScreenshotTests.swift").read_text()
        self.assertEqual(sorted(re.findall(r'capture\("([0-9]{2}-[a-z-]+)"', tests)), plan)

    def test_wrong_dimensions_fails(self):
        self.write_set(changed=(png(1320, 2867), {}))
        self.verify(exit_code=1, message="dimensions")

    def test_alpha_channel_fails(self):
        self.write_set(changed=(png(1320, 2868, alpha=True), {}))
        self.verify(exit_code=1, message="RGB")

    def test_sha_mismatch_with_manifest_fails(self):
        self.write_set(changed=(png(*SETS["iphone-6.9"]), {"sha256": "a" * 64}))
        self.verify(exit_code=1, message="sha256")

    def test_set_below_three_or_above_ten_fails(self):
        for count in (2, 11):
            with self.subTest(count=count):
                other = tuple(f"{i:02d}-screen" for i in range(1, count + 1))
                self.write_plan(other)
                self.write_set(slugs=other)
                self.verify(exit_code=1, message="3–10")

    def test_ipad_set_required_when_family_includes_2(self):
        self.family("1,2")
        self.commit()
        self.write_set()
        self.verify(exit_code=1, message="ipad-13")
        self.write_set("ipad-13")
        self.verify()

    def test_ipad_set_not_required_when_iphone_only(self):
        self.write_set()
        self.verify()

    def test_stale_sources_warn_by_default_and_fail_for_upload(self):
        self.source.write_text("// later version\n")
        self.commit()
        self.write_set(status="CLEARED")
        self.verify(message="STALE:")
        self.verify("--for-upload", exit_code=1, message="STALE:")

    def test_for_upload_fails_when_staleness_unknown(self):
        self.write_set(source="b" * 40, status="CLEARED")
        self.verify(message="STALE-UNKNOWN:")
        self.verify("--for-upload", exit_code=1, message="STALE-UNKNOWN:")

    def test_for_upload_rejects_not_for_submission_set(self):
        self.write_set()
        self.verify()
        self.verify("--for-upload", exit_code=1, message=PENDING)

    def test_for_upload_accepts_fresh_cleared_set(self):
        self.write_set(status="CLEARED")
        self.verify("--for-upload")

    def test_harness_vocabulary_in_labels_fails(self):
        for word in ("Test", "Stub", "Fake", "UITest", "Journey note", "example.com"):
            with self.subTest(word=word):
                self.write_set(changed=(png(*SETS["iphone-6.9"]), {"labels": [f"Open {word}"]}))
                self.verify(exit_code=1, message="label")

    def test_loading_or_error_state_in_labels_fails(self):
        for label in ("Loading chapter…", "Error loading page", "You're offline", "Placeholder"):
            with self.subTest(label=label):
                self.write_set(changed=(png(*SETS["iphone-6.9"]), {"labels": [label]}))
                self.verify(exit_code=1, message="label")

    def test_offline_reading_action_is_allowed(self):
        labels = ["Download for offline use", "Download book for offline reading"]
        self.write_set(changed=(png(*SETS["iphone-6.9"]), {"labels": labels}))
        self.verify()

    def test_zero_screenshots_where_required_fails(self):
        self.verify(exit_code=1, message="iphone-6.9")


# Stands in for xcrun, xcodebuild and swift; it finds its files beside bin/.
FAKE_TOOL = r"""#!/usr/bin/env python3
import json, os, pathlib, shutil, sys
root = pathlib.Path(__file__).resolve().parent.parent
tool, args = pathlib.Path(sys.argv[0]).name, sys.argv[1:]
if tool == "xcodebuild":
    pathlib.Path(args[args.index("-resultBundlePath") + 1]).mkdir()
    (root / "xcodebuild.json").write_text(json.dumps(
        {"args": args, "storekit": os.environ["TEST_RUNNER_CF_STOREKIT_CONFIGURATION"]}))
elif tool == "swift":
    for row in pathlib.Path(args[-1]).read_text().splitlines():
        shutil.copyfile(*row.split("\t"))
elif args[:2] == ["simctl", "list"]:
    print(json.dumps({"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
        {"name": "iPhone 17 Pro Max", "isAvailable": True, "state": "Shutdown", "udid": "U"}]}}))
elif args[:2] == ["simctl", "get_app_container"]:
    sys.exit(2)
elif args[1:3] == ["get", "test-results"]:
    print(json.dumps({"totalTestCount": 1, "passedTests": 1, "failedTests": 0, "skippedTests": 0}))
elif args[1:2] == ["export"]:
    out = pathlib.Path(args[-1])
    out.mkdir()
    shutil.copyfile(root / "screen.png", out / "a.png")
    (out / "b.json").write_text('["ChapterFlow Pro"]')
    (out / "manifest.json").write_text(json.dumps([{"attachments": [
        {"suggestedHumanReadableName": name, "exportedFileName": file, "isAssociatedWithFailure": False}
        for name, file in (("paywall_0_X.png", "a.png"), ("paywall-labels_0_X.json", "b.json"))
    ]}]))
"""


class CaptureReviewImageTests(unittest.TestCase):
    """The purchase screen for App Review, taken with stand-ins for Xcode's tools."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.temp = Path(temp.name).resolve()
        self.repo = self.temp / "repo"
        shutil.copytree(VERIFIER.parent, self.repo / "scripts/appstore", ignore=shutil.ignore_patterns("__pycache__"))
        plan = self.repo / "docs/appstore/screenshots/plan.json"
        plan.parent.mkdir(parents=True)
        plan.write_text(json.dumps({"slugs": list(SLUGS)}))
        for args in (["init", "-q"], ["add", "."], ["commit", "-qm", "Fixture"]):
            subprocess.run(["git", "-C", self.repo, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false",
                            "-c", "user.name=Fixture", "-c", "user.email=screenshots@example.invalid", *args], check=True)
        (self.temp / "bin").mkdir()
        for tool in ("xcrun", "xcodebuild", "swift"):
            path = self.temp / "bin" / tool
            path.write_text(FAKE_TOOL)
            path.chmod(0o755)

    def capture(self, size, device="iPhone 17 Pro Max"):
        (self.temp / "screen.png").write_bytes(png(*size))
        return subprocess.run(
            ["bash", self.repo / "scripts/appstore/capture-screenshots.sh", "--set", "subscription-review",
             "--device", device, "--scratch", self.temp, "-derivedDataPath", self.temp / "derived"],
            env={**os.environ, "PATH": f"{self.temp / 'bin'}{os.pathsep}{os.environ['PATH']}"},
            capture_output=True, text=True, timeout=110,
        )

    def written(self):
        return subprocess.check_output(
            ["git", "-C", self.repo, "status", "--porcelain", "--untracked-files=all"], text=True
        ).split()[1::2]

    def test_review_image_is_written_outside_the_listing_sets(self):
        result = self.capture(SETS["iphone-6.9"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.written(), ["docs/appstore/subscription-review/paywall.png"])
        run = json.loads((self.temp / "xcodebuild.json").read_text())
        self.assertEqual([a for a in run["args"] if a.startswith("-only-testing")],
                         ["-only-testing:ChapterFlowUITests/AppReviewScreenshotTests"])
        self.assertEqual(run["storekit"], str(self.repo / "Config/StoreKit/ChapterFlow.storekit"))

    def test_review_image_of_another_size_or_device_is_not_written(self):
        result = self.capture(SETS["ipad-13"])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("paywall.png has wrong dimensions", result.stderr)
        self.assertNotEqual(self.capture(SETS["iphone-6.9"], device="iPad Pro 13-inch (M5)").returncode, 0)
        self.assertEqual(self.written(), [])
