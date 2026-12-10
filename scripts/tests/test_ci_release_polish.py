#!/usr/bin/env python3
"""Release polish (W7-RELEASE-POLISH): licence acknowledgements and web credentials.

`AcknowledgementsDriftTests` reads the committed workspace `Package.resolved`
and the committed `Packages/SettingsFeature/Sources/SettingsFeature/Resources/
Acknowledgements.json` and fails when they disagree in either direction: a pin
with no entry, an entry with no pin, a reordered list, or an identity, location,
version or revision that is not copied verbatim (CR1-release-binary-hygiene-07,
invariants 2 and 4). Its comparison is written here, independently of the
generator, so a generator bug cannot certify its own output.

`AcknowledgementsGeneratorTests` runs `scripts/release/generate_acknowledgements.py`
against synthetic checkouts in a temporary directory (invariant 3): it writes
the resource from `Package.resolved` and the checkouts' licence files, embeds
no checkout path, exits non-zero on a pin with no checkout or no licence file,
and `--check` exits non-zero when the committed resource differs.

`ReleasePolishPlistTests` reads `Config/ChapterFlow.entitlements` with
`plistlib` (CL-056 iOS half, invariant 9).

Every test is hermetic: committed files and temporary directories only. No
Xcode, no network, no DerivedData.
"""

from __future__ import annotations

import copy
import json
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Dict, List

ROOT = Path(__file__).resolve().parents[2]
RESOLVED_RELATIVE = "ChapterFlow.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
RESOLVED = ROOT / RESOLVED_RELATIVE
RESOURCE = ROOT / "Packages/SettingsFeature/Sources/SettingsFeature/Resources/Acknowledgements.json"
GENERATOR = ROOT / "scripts/release/generate_acknowledgements.py"
ENTITLEMENTS = ROOT / "Config/ChapterFlow.entitlements"


def load_json(path: Path) -> dict:
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


def drift(resolved: dict, resource: dict) -> List[str]:
    """Every disagreement between a `Package.resolved` and an acknowledgements resource."""
    problems: List[str] = []
    if resource.get("schemaVersion") != 1:
        problems.append(f"schemaVersion is {resource.get('schemaVersion')!r}, not 1")
    if resource.get("source") != RESOLVED_RELATIVE:
        problems.append(f"source is {resource.get('source')!r}")
    pins: Dict[str, dict] = {pin["identity"]: pin for pin in resolved.get("pins", [])}
    packages = resource.get("packages")
    if not isinstance(packages, list):
        return problems + ["packages is not a list"]
    entries: Dict[str, dict] = {}
    for entry in packages:
        identity = entry.get("identity")
        if identity in entries:
            problems.append(f"duplicate entry {identity!r}")
        entries[identity] = entry
    for identity in sorted(set(pins) - set(entries)):
        problems.append(f"pin {identity!r} has no acknowledgement")
    for identity in sorted(set(entries) - set(pins), key=str):
        problems.append(f"acknowledgement {identity!r} has no pin")
    order = [entry.get("identity") for entry in packages]
    if order != sorted(order, key=str):
        problems.append("packages are not sorted by identity")
    for identity in sorted(set(pins) & set(entries)):
        pin, entry = pins[identity], entries[identity]
        if entry.get("location") != pin.get("location"):
            problems.append(f"{identity}: location {entry.get('location')!r} != {pin.get('location')!r}")
        state = pin.get("state", {})
        if "version" in state:
            if entry.get("version") != state["version"] or "revision" in entry:
                problems.append(f"{identity}: version {entry.get('version')!r} != {state['version']!r}")
        elif entry.get("revision") != state.get("revision") or "version" in entry:
            problems.append(f"{identity}: revision {entry.get('revision')!r} != {state.get('revision')!r}")
        if not isinstance(entry.get("licenseFile"), str) or not entry["licenseFile"]:
            problems.append(f"{identity}: no licenseFile")
        if not isinstance(entry.get("licenseText"), str) or not entry["licenseText"].strip():
            problems.append(f"{identity}: empty licenseText")
        notice = entry.get("noticeText", "absent")
        if notice is not None and (not isinstance(notice, str) or not notice.strip()):
            problems.append(f"{identity}: noticeText must be null or the NOTICE text")
    return problems


class AcknowledgementsDriftTests(unittest.TestCase):
    """CR1-release-binary-hygiene-07, red-team A."""

    def test_resource_matches_every_resolved_pin(self) -> None:
        self.assertTrue(RESOURCE.is_file(), f"{RESOURCE.relative_to(ROOT)} is missing: no licence acknowledgements ship")
        resolved = load_json(RESOLVED)
        resource = load_json(RESOURCE)
        self.assertGreater(len(resolved["pins"]), 0)
        self.assertEqual(drift(resolved, resource), [])
        self.assertEqual(len(resource["packages"]), len(resolved["pins"]))
        text = RESOURCE.read_text(encoding="utf-8")
        for needle in ("DerivedData", "SourcePackages", "/Users/", "/private/", "_scratch"):
            self.assertNotIn(needle, text, f"the resource embeds a build path ({needle})")

        # The comparison sees drift in both directions, on copies of the real files.
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Path(scratch) / "Package.resolved"
            extra = copy.deepcopy(resolved)
            extra["pins"].append({
                "identity": "zz-added-dependency",
                "kind": "remoteSourceControl",
                "location": "https://example.invalid/zz-added-dependency.git",
                "state": {"revision": "0" * 40, "version": "1.0.0"},
            })
            fixture.write_text(json.dumps(extra), encoding="utf-8")
            self.assertIn("pin 'zz-added-dependency' has no acknowledgement", drift(load_json(fixture), resource))

        missing = copy.deepcopy(resource)
        dropped = missing["packages"].pop(0)["identity"]
        self.assertIn(f"pin {dropped!r} has no acknowledgement", drift(resolved, missing))
        stale = copy.deepcopy(resolved)
        gone = stale["pins"].pop()["identity"]
        self.assertIn(f"acknowledgement {gone!r} has no pin", drift(stale, resource))
        bumped = copy.deepcopy(resolved)
        bumped["pins"][0]["state"]["version"] = "999.0.0"
        self.assertTrue(any("version" in line for line in drift(bumped, resource)))


def write_checkout(root: Path, name: str, files: Dict[str, str]) -> None:
    checkout = root / name
    checkout.mkdir(parents=True)
    for file_name, text in files.items():
        (checkout / file_name).write_text(text, encoding="utf-8")


class AcknowledgementsGeneratorTests(unittest.TestCase):
    """Invariant 3: the generator reads only `Package.resolved` and the checkouts it is given."""

    PINS = [
        {"identity": "beta-kit", "kind": "remoteSourceControl", "location": "https://example.invalid/org/Beta-Kit.git",
         "state": {"revision": "b" * 40, "version": "2.0.1"}},
        {"identity": "alpha", "kind": "remoteSourceControl", "location": "https://example.invalid/org/alpha",
         "state": {"revision": "a" * 40}},
    ]

    def setUp(self) -> None:
        self.assertTrue(GENERATOR.is_file(), f"{GENERATOR.relative_to(ROOT)} is missing")
        self.scratch = tempfile.TemporaryDirectory()
        self.root = Path(self.scratch.name)
        self.resolved = self.root / "Package.resolved"
        self.resolved.write_text(json.dumps({"pins": self.PINS, "version": 3}), encoding="utf-8")
        self.checkouts = self.root / "build" / "DerivedData" / "SourcePackages" / "checkouts"
        write_checkout(self.checkouts, "Beta-Kit", {"LICENSE.txt": "Beta licence\n", "NOTICE.txt": "Beta notice\n"})
        write_checkout(self.checkouts, "alpha", {"LICENSE": "Alpha licence\r\n  verbatim  \n"})
        self.output = self.root / "Acknowledgements.json"

    def tearDown(self) -> None:
        self.scratch.cleanup()

    def run_generator(self, *extra: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, "-I", str(GENERATOR), "--resolved", str(self.resolved), "--checkouts",
             str(self.checkouts), "--output", str(self.output), *extra],
            capture_output=True, text=True, timeout=120,
        )

    def test_writes_every_pin_verbatim_and_no_checkout_path(self) -> None:
        result = self.run_generator()
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.output.read_text(encoding="utf-8")
        self.assertNotIn(str(self.root), text)
        self.assertNotIn("DerivedData", text)
        resource = json.loads(text)
        self.assertEqual(resource["schemaVersion"], 1)
        self.assertEqual(resource["source"], RESOLVED_RELATIVE)
        self.assertEqual(resource["packages"], [
            {"identity": "alpha", "location": "https://example.invalid/org/alpha", "revision": "a" * 40,
             "licenseFile": "LICENSE", "licenseText": "Alpha licence\r\n  verbatim  \n", "noticeText": None},
            {"identity": "beta-kit", "location": "https://example.invalid/org/Beta-Kit.git", "version": "2.0.1",
             "licenseFile": "LICENSE.txt", "licenseText": "Beta licence\n", "noticeText": "Beta notice\n"},
        ])
        self.assertEqual(self.run_generator("--check").returncode, 0)

    def test_check_fails_on_drift(self) -> None:
        self.assertEqual(self.run_generator().returncode, 0)
        resource = json.loads(self.output.read_text(encoding="utf-8"))
        resource["packages"].pop()
        self.output.write_text(json.dumps(resource, indent=2) + "\n", encoding="utf-8")
        self.assertNotEqual(self.run_generator("--check").returncode, 0)
        self.output.unlink()
        self.assertNotEqual(self.run_generator("--check").returncode, 0, "--check passed with no resource")

    def test_missing_checkout_or_licence_fails(self) -> None:
        (self.checkouts / "alpha" / "LICENSE").unlink()
        result = self.run_generator()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("alpha", result.stderr)
        self.assertFalse(self.output.exists(), "a resource was written without every licence")
        (self.checkouts / "alpha").rmdir()
        result = self.run_generator()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("alpha", result.stderr)


class ReleasePolishPlistTests(unittest.TestCase):
    """CL-056 iOS half, red-team F."""

    def test_app_entitlements_claim_webcredentials_next_to_applinks(self) -> None:
        with ENTITLEMENTS.open("rb") as handle:
            entitlements = plistlib.load(handle)
        domains = entitlements.get("com.apple.developer.associated-domains")
        self.assertIsInstance(domains, list)
        self.assertEqual(domains.count("webcredentials:app.chapterflow.ca"), 1, domains)
        applinks = [domain for domain in domains if domain.startswith("applinks:")]
        self.assertEqual(applinks, ["applinks:chapterflow.ca", "applinks:app.chapterflow.ca"])
        self.assertEqual(domains, applinks + ["webcredentials:app.chapterflow.ca"])


if __name__ == "__main__":
    unittest.main()
