"""Synthetic Apple crash reports for the O6.1 recurrence detector."""

import contextlib
from datetime import datetime, timedelta, timezone
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci"))
import crash_signature_scan as scan


class CrashSignatureScanTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.user = self.root / "user"
        self.system = self.root / "system"
        for directory in (self.user, self.system):
            (directory / "Retired").mkdir(parents=True)

    def report(self, filename, *, symbol="swift::runJobInEstablishedExecutorContext",
               process="swiftpm-testing-helper", signal="SIGBUS", kind="EXC_BAD_ACCESS",
               image="/usr/lib/swift/libswift_Concurrency.dylib", images=None, directory=None):
        path = (directory or self.user) / filename
        images = images or (image,)
        body = {
            "procName": process,
            "exception": {"type": kind, "signal": signal},
            "faultingThread": 1,
            "threads": [
                {"frames": [{"imageIndex": 0, "symbol": "background"}]},
                {"triggered": True, "frames": [{"imageIndex": index, "symbol": symbol}
                                               for index in range(len(images))]},
            ],
            "usedImages": [{"path": path, "name": Path(path).name} for path in images],
        }
        path.write_text(json.dumps({"bug_type": "309"}) + "\n" + json.dumps(body), encoding="utf-8")
        return path

    def run_scan(self, *args, default_dirs=False):
        output = io.StringIO()
        errors = io.StringIO()
        with patch.object(scan.Path, "home", return_value=self.root), patch.object(
            scan, "SYSTEM_REPORTS", self.system
        ), contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
            if default_dirs:
                with patch.object(scan, "USER_REPORTS", Path("user")):
                    status = scan.main(list(args))
            else:
                status = scan.main(["--dir", str(self.user), "--dir", str(self.system), *args])
        return status, output.getvalue() + errors.getvalue()

    def test_the_o61_signature_is_a_blocking_match(self):
        self.report("executor.ips", signal="SIGABRT", kind="EXC_CRASH")
        self.report("no-app-frame.ips", symbol="swift_release", process="AppFeaturePackageTests",
                    directory=self.system / "Retired")
        # Xcode's developer frameworks and toolchain are not app frames: real helper reports
        # on this Mac load Testing from Xcode.app and the helper from its toolchain.
        xcode = "/Applications/Xcode.app/Contents/Developer"
        frameworks = f"{xcode}/Platforms/MacOSX.platform/Developer/Library/Frameworks"
        self.report("xcode-frameworks.ips", symbol="swift_release", images=(
            "/usr/lib/swift/libswift_Concurrency.dylib",
            f"{frameworks}/Testing.framework/Versions/A/Testing",
            f"{frameworks}/XCTest.framework/Versions/A/XCTest",
            f"{xcode}/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper",
        ))
        status, output = self.run_scan()
        self.assertEqual(status, 1)
        for name in ("executor.ips", "no-app-frame.ips", "xcode-frameworks.ips"):
            self.assertRegex(output, r"o6.1-match\s+.*" + name)
        self.assertIn("OWNER_DECISIONS §O O6.1 addendum", output)

    def test_the_exit_test_is_listed_by_design_in_both_directories(self):
        self.assertEqual(scan.USER_REPORTS, Path("Library/Logs/DiagnosticReports"))
        self.assertEqual(scan.SYSTEM_REPORTS, Path("/Library/Logs/DiagnosticReports"))
        for directory, name in ((self.user / "Retired", "user-exit.ips"),
                                (self.system, "system-exit.ips")):
            self.report(name, directory=directory, signal="SIGTRAP", kind="EXC_BREAKPOINT",
                        symbol="AppFeature.SessionCoordinator.requiredGraph.getter",
                        image="/test/AppFeaturePackageTests.xctest/Contents/MacOS/AppFeaturePackageTests")
        status, output = self.run_scan(default_dirs=True)
        self.assertEqual(status, 0)
        self.assertEqual(output.count("by-design-exit-test"), 2)
        self.assertIn("user-exit.ips", output)
        self.assertIn("system-exit.ips", output)

    def test_a_crash_with_test_frames_is_listed_not_matched(self):
        self.report("test-frame.ips", symbol="AppFeatureTests.testCrashed()",
                    image="/test/AppFeaturePackageTests.xctest/Contents/MacOS/AppFeaturePackageTests")
        # A redacted package-tests image beside Xcode's Testing.framework is still a test frame.
        self.report("mixed-frame.ips", symbol="AppFeatureTests.testCrashed()", images=(
            "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/"
            "Frameworks/Testing.framework/Versions/A/Testing",
            "/Users/USER/*/AppFeaturePackageTests",
        ))
        self.report("unrelated.ips", process="OtherApp")
        self.report("other-trap.ips", symbol="assertionFailure", signal="SIGTRAP", kind="EXC_BREAKPOINT")
        status, output = self.run_scan()
        self.assertEqual(status, 0)
        self.assertRegex(output, r"other-package-crash\s+.*test-frame.ips")
        self.assertRegex(output, r"other-package-crash\s+.*mixed-frame.ips")
        self.assertRegex(output, r"other-package-crash\s+.*other-trap.ips")
        self.assertRegex(output, r"other-process\s+.*unrelated.ips")

    def test_an_unparseable_report_fails_closed(self):
        self.report("executor.ips")
        (self.system / "broken.ips").write_text('{"bug_type":"309"}\n{', encoding="utf-8")
        (self.user / "missing-stack.ips").write_text(
            '{"bug_type":"309"}\n{"procName":"swiftpm-testing-helper"}', encoding="utf-8"
        )
        status, output = self.run_scan()
        self.assertEqual(status, 2)
        self.assertIn("broken.ips", output)
        self.assertIn("missing-stack.ips", output)
        self.assertIn("o6.1-match", output)

    def test_timestamp_and_before_listing_include_only_new_reports(self):
        before = self.report("prior.ips")
        later = self.report("later.ips", process="OtherApp")
        old_time = datetime.now(timezone.utc) - timedelta(minutes=5)
        os.utime(before, (old_time.timestamp(), old_time.timestamp()))
        cutoff = (old_time + timedelta(minutes=1)).isoformat()
        listing = self.root / "before.txt"
        listing.write_text(str(before) + "\n", encoding="utf-8")
        for option, value in (("--since", cutoff), ("--before", str(listing))):
            with self.subTest(option=option):
                status, output = self.run_scan(option, value)
                self.assertEqual(status, 0)
                self.assertIn(str(later), output)
                self.assertNotIn(str(before), output)


if __name__ == "__main__":
    unittest.main()
