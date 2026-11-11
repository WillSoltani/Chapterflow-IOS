#!/usr/bin/env python3
"""Binary hygiene pins of W5-BINARY-HYGIENE: privacy inventory, opaque icon, dead APIs.

Hermetic: these tests read committed files and run `scripts/hygiene/sdk_privacy_manifests.py`
on temporary directories they build themselves. No Xcode, no network, no DerivedData.
The check of the committed inventory against a real Release product is not here: it is
`sdk_privacy_manifests.py --app <ChapterFlow.app> --check docs/ios/SDK-PRIVACY-MANIFESTS.json`,
a lane run against a Release-iphoneos build (W5-BINARY-HYGIENE brief, Lanes step 4).

* ``ReleaseHygieneManifestTests`` (CR2-third-party-extensions-policy-07): the committed SDK
  privacy-manifest inventory agrees with the audit doc and with the manifests the repository
  commits, and the inventory script refuses an empty product and fails on drift.
* ``AppIconTests`` (NL-app-store-submission-19, CL-125): the three icon PNGs carry no alpha
  channel, and the generator cannot write one back.
* ``DeadModelApiTests`` (V2-07, V2-22) and ``BillingClientRemainderTests`` (CL-121 remainder):
  every model or billing API the wave-2 reports found with no production caller ends in
  exactly one recorded state in ``JUSTIFICATIONS`` — removed, kept for a named blocker, or
  deferred to the wave-5 sibling whose write root holds it — and the source agrees.
"""

from __future__ import annotations

import importlib.util
import json
import os
import plistlib
import re
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INVENTORY = ROOT / "docs/ios/SDK-PRIVACY-MANIFESTS.json"
AUDIT = ROOT / "docs/ios/SECURITY-PRIVACY-AUDIT.md"
SCRIPT = ROOT / "scripts/hygiene/sdk_privacy_manifests.py"
ICON_DIR = ROOT / "ChapterFlow/Assets.xcassets/AppIcon.appiconset"
ICON_FILES = ("icon-any.png", "icon-dark.png", "icon-tinted.png")
ICON_GENERATOR = ROOT / "scripts/generate-app-icon.swift"
THIS_MODULE = "scripts/tests/test_ci_binary_hygiene.py"

# The committed source manifest each built manifest is copied from. Every manifest in the
# inventory whose path is a key here must equal its source file, field for field.
SOURCE_MANIFESTS = {
    "PrivacyInfo.xcprivacy": "ChapterFlow/PrivacyInfo.xcprivacy",
    "PlugIns/ChapterflowWidgets.appex/PrivacyInfo.xcprivacy": "ChapterflowWidgets/PrivacyInfo.xcprivacy",
    "PlugIns/ShareExtension.appex/PrivacyInfo.xcprivacy": "ShareExtension/PrivacyInfo.xcprivacy",
    "PlugIns/ActionExtension.appex/PrivacyInfo.xcprivacy": "ActionExtension/PrivacyInfo.xcprivacy",
    "PlugIns/NotificationService.appex/PrivacyInfo.xcprivacy": "NotificationService/PrivacyInfo.xcprivacy",
    "PlugIns/NotificationContent.appex/PrivacyInfo.xcprivacy": "NotificationContent/PrivacyInfo.xcprivacy",
}

COLLECTED_PREFIX = "NSPrivacyCollectedDataType"
PURPOSE_PREFIX = "NSPrivacyCollectedDataTypePurpose"
CATEGORY_PREFIX = "NSPrivacyAccessedAPICategory"


def load_script():
    spec = importlib.util.spec_from_file_location("sdk_privacy_manifests", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def run_script(*args):
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], capture_output=True, text=True,
                          env=env, timeout=120, check=False)


def audit_sections():
    """`## N.` heading number (or 'checklist') -> that section's text."""
    sections, key, lines = {}, None, []
    for line in AUDIT.read_text(encoding="utf-8").splitlines():
        if line.startswith("## "):
            if key is not None:
                sections[key] = "\n".join(lines)
            match = re.match(r"## (\d+)\.", line)
            key = match.group(1) if match else ("checklist" if "checklist" in line.lower() else line)
            lines = []
        elif key is not None:
            lines.append(line)
    if key is not None:
        sections[key] = "\n".join(lines)
    return sections


def sdk_token(manifest_path):
    """`Amplify_AWSCognitoAuthPlugin.bundle/PrivacyInfo.xcprivacy` -> `AWSCognitoAuthPlugin`.

    SwiftPM names a resource bundle `<package>_<target>.bundle`; the target is the SDK
    module a reader recognises. A framework is named by its own stem.
    """
    parent = manifest_path.split("/")[-2]
    stem = parent.rsplit(".", 1)[0]
    return stem.rsplit("_", 1)[-1]


def table_rows(text):
    rows = []
    for line in text.splitlines():
        if line.startswith("|") and not re.match(r"^\|[\s\-|]+\|$", line):
            rows.append([cell.strip() for cell in line.strip().strip("|").split("|")])
    return rows


def short(value, prefix):
    return value[len(prefix):] if value.startswith(prefix) else value


def spaced(name):
    """`AppFunctionality` -> `App Functionality` (the audit tables' wording)."""
    return re.sub(r"(?<=[a-z])(?=[A-Z])", " ", name)


class ReleaseHygieneManifestTests(unittest.TestCase):
    """CR2-third-party-extensions-policy-07 and NL-release-pipeline-04 (docs half)."""

    def inventory(self):
        document = json.loads(INVENTORY.read_text(encoding="utf-8"))
        self.assertEqual(document.get("schemaVersion"), 1)
        manifests = document.get("manifests")
        self.assertTrue(manifests, "the committed inventory records zero manifests: it certifies nothing")
        return manifests

    def sdk_manifests(self):
        return [m for m in self.inventory() if m["path"] not in SOURCE_MANIFESTS]

    def test_sdk_inventory_matches_audit_doc(self):
        sections = audit_sections()
        label, sdk_section = sections.get("2", ""), sections.get("7", "")
        self.assertTrue(label and sdk_section, "SECURITY-PRIVACY-AUDIT.md has no §2 or §7")
        rows = table_rows(label)
        sdk = self.sdk_manifests()
        self.assertTrue(sdk, "the inventory records no SDK manifest")
        declaring = [m for m in sdk if m["collected"]]
        self.assertTrue(declaring, "no SDK manifest declares collected data: the inventory is suspect")
        for manifest in sdk:
            self.assertIn(f"`{manifest['path']}`", sdk_section,
                          f"audit §7 does not list the shipped SDK manifest {manifest['path']}")
        for manifest in declaring:
            token = sdk_token(manifest["path"])
            for entry in manifest["collected"]:
                kind = short(entry["type"], COLLECTED_PREFIX)
                matching = [r for r in rows if len(r) >= 5 and f"`{kind}`" in r[0] and f"`{token}`" in r[1]]
                self.assertEqual(len(matching), 1,
                                 f"audit §2 needs exactly one row for `{kind}` declared by `{token}` "
                                 f"({manifest['path']}); found {len(matching)}")
                row = matching[0]
                self.assertTrue(row[2].lower().startswith("yes" if entry["linked"] else "no"),
                                f"audit §2 row for `{kind}`/`{token}` states linked {row[2]!r}, "
                                f"the manifest says {entry['linked']}")
                for purpose in entry["purposes"]:
                    self.assertIn(spaced(short(purpose, PURPOSE_PREFIX)), row[3],
                                  f"audit §2 row for `{kind}`/`{token}` omits purpose {purpose}")
                self.assertTrue(row[4].lower().startswith("yes" if entry["tracking"] else "no"),
                                f"audit §2 row for `{kind}`/`{token}` states tracking {row[4]!r}")
        # §7 claims no manifest the product does not ship.
        shipped = {m["path"] for m in self.inventory()}
        claimed = set(re.findall(r"`([A-Za-z0-9_.\-/]+/PrivacyInfo\.xcprivacy)`", sdk_section))
        self.assertFalse(claimed - shipped, f"audit §7 lists manifests the inventory does not record: "
                                            f"{sorted(claimed - shipped)}")

    def test_inventory_records_the_committed_source_manifests(self):
        script = load_script()
        recorded = {m["path"]: m for m in self.inventory()}
        for built, source in SOURCE_MANIFESTS.items():
            self.assertIn(built, recorded, f"the inventory does not record {built} ({source})")
            self.assertEqual(recorded[built], script.read_manifest(str(ROOT / source), built),
                             f"{built} in the inventory differs from {source}: regenerate the inventory")

    def test_audit_section_1_names_every_declared_required_reason(self):
        sections = audit_sections()
        manifests_section, checklist = sections.get("1", ""), sections.get("checklist", "")
        recorded = {m["path"]: m for m in self.inventory()}
        app = recorded["PrivacyInfo.xcprivacy"]
        self.assertTrue(app["accessedAPIs"], "the app manifest declares no required-reason API")
        checklist_line = next((l for l in checklist.splitlines() if "Required-reason APIs" in l), "")
        self.assertTrue(checklist_line, "the sign-off checklist has no required-reason line")
        for built in SOURCE_MANIFESTS:
            for api in recorded[built]["accessedAPIs"]:
                name = short(api["category"], CATEGORY_PREFIX)
                self.assertIn(name, manifests_section, f"audit §1 omits {name} declared by {built}")
                for reason in api["reasons"]:
                    self.assertIn(f"`{reason}`", manifests_section,
                                  f"audit §1 omits reason {reason} ({name}) declared by {built}")
        for api in app["accessedAPIs"]:
            self.assertIn(short(api["category"], CATEGORY_PREFIX), checklist_line)
            for reason in api["reasons"]:
                self.assertIn(reason, checklist_line, f"the checklist line omits {reason}")
        for line in manifests_section.splitlines():
            if "not used" in line.lower():
                for api in app["accessedAPIs"]:
                    name = spaced(short(api["category"], CATEGORY_PREFIX)).lower()
                    self.assertNotIn(name.replace(" ", "-"), line.lower(),
                                     f"audit §1 still calls a declared category unused: {line.strip()}")

    def test_inventory_script_refuses_zero_manifests(self):
        with tempfile.TemporaryDirectory() as app:
            result = run_script("--app", app)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("zero", result.stderr)
        result = run_script("--app", str(ROOT / "does-not-exist.app"))
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_inventory_script_check_fails_on_drift(self):
        manifest = {
            "NSPrivacyTracking": False,
            "NSPrivacyCollectedDataTypes": [{
                "NSPrivacyCollectedDataType": "NSPrivacyCollectedDataTypeOtherDataTypes",
                "NSPrivacyCollectedDataTypeLinked": False,
                "NSPrivacyCollectedDataTypeTracking": False,
                "NSPrivacyCollectedDataTypePurposes": ["NSPrivacyCollectedDataTypePurposeAnalytics"],
            }],
            "NSPrivacyAccessedAPITypes": [{
                "NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults",
                "NSPrivacyAccessedAPITypeReasons": ["CA92.1"],
            }],
        }
        with tempfile.TemporaryDirectory() as scratch:
            app = Path(scratch) / "ChapterFlow.app"
            bundle = app / "Amplify_AWSCognitoAuthPlugin.bundle"
            bundle.mkdir(parents=True)
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest, fmt=plistlib.FMT_BINARY))
            committed = Path(scratch) / "inventory.json"
            self.assertEqual(run_script("--app", str(app), "--write", str(committed)).returncode, 0)
            document = json.loads(committed.read_text())
            self.assertEqual(document["manifests"][0]["path"], "Amplify_AWSCognitoAuthPlugin.bundle/PrivacyInfo.xcprivacy")
            self.assertEqual(run_script("--app", str(app), "--check", str(committed)).returncode, 0)

            # A new manifest in the product is drift.
            extra = app / "Frameworks/Sentry.framework"
            extra.mkdir(parents=True)
            (extra / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest))
            drift = run_script("--app", str(app), "--check", str(committed))
            self.assertEqual(drift.returncode, 1, drift.stdout)
            self.assertIn("Frameworks/Sentry.framework/PrivacyInfo.xcprivacy", drift.stdout)
            (extra / "PrivacyInfo.xcprivacy").unlink()

            # A changed declaration is drift.
            changed = json.loads(json.dumps(manifest))
            changed["NSPrivacyCollectedDataTypes"][0]["NSPrivacyCollectedDataTypeLinked"] = True
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(changed))
            self.assertEqual(run_script("--app", str(app), "--check", str(committed)).returncode, 1)
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest))

            # An inventory entry dropped from the committed file is drift.
            document["manifests"] = []
            committed.write_text(json.dumps(document))
            self.assertEqual(run_script("--app", str(app), "--check", str(committed)).returncode, 1)

            # A manifest that cannot be read is refused, never inventoried as empty.
            (bundle / "PrivacyInfo.xcprivacy").write_text("not a plist")
            self.assertEqual(run_script("--app", str(app)).returncode, 2)


def png_chunks(data):
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG")
    offset, chunks = 8, []
    while offset < len(data):
        (length,) = struct.unpack(">I", data[offset:offset + 4])
        kind = data[offset + 4:offset + 8].decode("ascii")
        chunks.append((kind, data[offset + 8:offset + 8 + length]))
        offset += 12 + length
    return chunks


class AppIconTests(unittest.TestCase):
    """NL-app-store-submission-19 (ITMS-90717) and CL-125 (OD-24)."""

    def test_every_app_icon_is_opaque_rgb_without_trns(self):
        contents = json.loads((ICON_DIR / "Contents.json").read_text(encoding="utf-8"))
        self.assertEqual(sorted(image["filename"] for image in contents["images"]), sorted(ICON_FILES))
        for name in ICON_FILES:
            chunks = png_chunks((ICON_DIR / name).read_bytes())
            kinds = [kind for kind, _ in chunks]
            self.assertEqual(kinds[0], "IHDR", name)
            width, height, depth, colour = struct.unpack(">IIBB", chunks[0][1][:10])
            self.assertEqual((width, height), (1024, 1024), name)
            self.assertEqual(depth, 8, name)
            self.assertEqual(colour, 2, f"{name} has PNG colour type {colour}; 2 (RGB, no alpha) is required")
            self.assertNotIn("tRNS", kinds, f"{name} carries a tRNS transparency chunk")

    def test_generator_writes_opaque_rgb_and_names_the_ratified_mark(self):
        source = ICON_GENERATOR.read_text(encoding="utf-8")
        self.assertNotRegex(source, r"(?i)provisional", "the generator still calls the mark provisional")
        self.assertIn("OD-24", source)
        self.assertIn("CGImageAlphaInfo.noneSkipLast", source,
                      "the generator must draw into a context with no alpha channel")
        self.assertNotRegex(source, r"CGImageAlphaInfo\.(premultiplied|last|first)",
                            "the generator draws into a context with an alpha channel")


# --- Dead model and billing APIs (V2-07, V2-22, CL-121 remainder) ------------------------------

SHIPPING_ROOTS = ("ChapterFlow", "ShareExtension", "ActionExtension", "ChapterflowWidgets",
                  "NotificationService", "NotificationContent")


def production_sources(root=ROOT):
    """Every Swift file compiled into a shipping target: package `Sources/`, the app host, the five
    extension directories and SharedExtensionKit's top-level sources. Refuses a vacuous scan."""
    files = {}
    packages = sorted((root / "Packages").glob("*/Sources"))
    if not packages:
        raise AssertionError(f"no Packages/*/Sources under {root}: the scan would certify nothing")
    walk = [(p, "**/*.swift") for p in packages] + [(root / d, "**/*.swift") for d in SHIPPING_ROOTS]
    walk.append((root / "SharedExtensionKit", "*.swift"))
    for base, pattern in walk:
        found = [p for p in base.glob(pattern)
                 if "/.build/" not in p.as_posix() and "/Tests/" not in p.as_posix() and p.name != "Package.swift"]
        if not found:
            raise AssertionError(f"{base.relative_to(root)} yields no Swift file: the scan would certify nothing")
        for path in found:
            files[path.relative_to(root).as_posix()] = path.read_text(encoding="utf-8")
    return files


def hits(pattern, files, scope=""):
    regex = re.compile(pattern)
    found = []
    for path, text in files.items():
        if not path.startswith(scope) or not regex.search(text):
            continue
        for number, line in enumerate(text.splitlines(), 1):
            if regex.search(line):
                found.append(f"{path}:{number}")
    return found


ENGAGEMENT = "Packages/EngagementFeature/Sources/"
PAYWALL = "Packages/PaywallFeature/Sources/PaywallFeature/"
DEAD_API_FOLLOW_UP = "W7-RATCHETS dead-API pass (OWNER_DECISIONS §P4)"

# Every symbol the wave-2 reports (V2-07, V2-22) and the CL-121 remainder name.
# `declaration` finds the declaration within `scope`; `reference` finds any mention within
# `scope` (comments included: a doc line naming a removed API is a stale claim).
SYMBOLS = {
    # V2-07
    "EngagementRepository.fetchBadges": ("V2-07", r"\bfunc fetchBadges\b", r"\bfetchBadges\b", ""),
    "EngagementRepository.fetchFlowPoints": ("V2-07", r"\bfunc fetchFlowPoints\b", r"\bfetchFlowPoints\b", ""),
    "EngagementRepository.fetchShop": ("V2-07", r"\bfunc fetchShop\b", r"\bfetchShop\b", ""),
    "EngagementRepository.fetchTier": ("V2-07", r"\bfunc fetchTier\b", r"\bfetchTier\b", ""),
    "EngagementRepository.redeemReward": ("V2-07", r"\bfunc redeemReward\b", r"\bredeemReward\b", ""),
    "CommitmentRepository.commitment(id:forceRefresh:)":
        ("V2-07", r"func commitment\(id: String, forceRefresh", r"commitment\(id:[^)]*forceRefresh", ENGAGEMENT),
    "CommitmentsModel.commitment(id:)":
        ("V2-07", r"func commitment\(id: String\)", r"\bcommitment\(id:", ENGAGEMENT),
    "CommitmentsModel.doneCommitments": ("V2-07", r"\bvar doneCommitments\b", r"\bdoneCommitments\b", ""),
    "BadgeCatalog.named(_:definitionNames:)": ("V2-07", r"definitionNames: \[String", r"\bdefinitionNames\b", ""),
    "Goal.isMet": ("V2-07", r"\bvar isMet\b", r"\bisMet\b", ""),
    "EquippedCosmetics": ("V2-07", r"\bstruct EquippedCosmetics\b", r"\bEquippedCosmetics\b", ""),
    # V2-22
    "ShopPurchaseOutcome.isPurchased": ("V2-22", r"\bvar isPurchased\b", r"\bisPurchased\b", ENGAGEMENT),
    "EngagementRepository.currentBadges": ("V2-22", r"\bvar currentBadges\b", r"\bcurrentBadges\b", ""),
    "ScenariosModel.mustCheckBeforeResubmit":
        ("V2-22", r"\bvar mustCheckBeforeResubmit\b", r"\bmustCheckBeforeResubmit\b", ""),
    "ScenariosModel.titleLimit": ("V2-22", r"\blet titleLimit\b", r"\btitleLimit\b", ENGAGEMENT),
    "ScenariosModel.fieldLimit": ("V2-22", r"\blet fieldLimit\b", r"\bfieldLimit\b", ENGAGEMENT),
    "TierModel.loopsFraction": ("V2-22", r"\bvar loopsFraction\b", r"\bloopsFraction\b", ""),
    "TierModel.categoriesFraction": ("V2-22", r"\bvar categoriesFraction\b", r"\bcategoriesFraction\b", ""),
    "AppError.isUpgradeRequired": ("V2-22", r"\bvar isUpgradeRequired\b", r"\bisUpgradeRequired\b", ""),
    "AskTheBookModel.isQuestionTooLong": ("V2-22", r"\bvar isQuestionTooLong\b", r"\bisQuestionTooLong\b", ""),
    # CL-121 remainder
    "LockReason": ("CL-121", r"\benum LockReason\b", r"\bLockReason\b", ""),
    "EntitlementService.lockReason(for:)": ("CL-121", r"\bfunc lockReason\(for", r"\blockReason\(for", ""),
    "EntitlementService.isBookUnlocked(_:)": ("CL-121", r"\bfunc isBookUnlocked\(", r"\bisBookUnlocked\(", ""),
    "EntitlementService.canStartNewBook": ("CL-121", r"\bcanStartNewBook\b", r"\bcanStartNewBook\b", ""),
    "EntitlementRepository": ("CL-121", r"\bprotocol EntitlementRepository\b", r"\bEntitlementRepository\b", ""),
    "LiveEntitlementRepository": ("CL-121", r"\bactor LiveEntitlementRepository\b", r"\bLiveEntitlementRepository\b", ""),
}

ENTITLEMENT_PAIR_BLOCKERS = [
    ("contracts/native-ios/v1/ios-native-contract-inventory-source.json", 81, 85, "liveentitlementrepository"),
    ("scripts/contracts/generate_ios_native_inventory.py", 151, 152, "LiveEntitlementRepository"),
]
ENTITLEMENT_PAIR_FILES = [PAYWALL + "EntitlementRepository.swift", PAYWALL + "LiveEntitlementRepository.swift"]

# The justification table: one state per symbol.
# - "removed": no declaration and no reference remains in the scanned scope. `surviving_pin`
#   names what pins the behaviour the removed member's tests covered.
# - "kept-for-blocker": the member stays because removing it needs a file this package may not
#   edit; `blockers` cites file:line ranges that must still name it, `own_files` are the only
#   production files allowed to mention it (so it gains no production caller unnoticed), and
#   `pointer_files` must point readers back at this table.
# - "deferred": the member lives in a wave-5 sibling's write root; that sibling owns it.
JUSTIFICATIONS = {
    "EngagementRepository.fetchBadges": {
        "state": "removed", "surviving_pin": "BadgesModelTests (readBadges(forceRefresh:).value)"},
    "EngagementRepository.fetchFlowPoints": {
        "state": "removed", "surviving_pin": "FlowPointsModelTests (readFlowPoints(forceRefresh:).value)"},
    "EngagementRepository.fetchShop": {"state": "removed", "surviving_pin": "FlowPointsModelTests (readShop)"},
    "EngagementRepository.fetchTier": {"state": "removed", "surviving_pin": "TierModelTests (readTier)"},
    "EngagementRepository.redeemReward": {
        "state": "removed",
        "surviving_pin": "OD-34: no Insight-Point reward on iOS v1; FlowPointsModel.rewardsOffered stays false "
                         "(FlowPointsModelTests); the wire factory Endpoints.redeemFlowPoints is a mapped contract "
                         "producer in Networking (NetworkingTests/EngagementWireBodyTests)"},
    "CommitmentRepository.commitment(id:forceRefresh:)": {
        "state": "removed", "surviving_pin": "CommitmentRepositoryTests (fetchCommitments)"},
    "CommitmentsModel.commitment(id:)": {
        "state": "removed", "surviving_pin": "CommitmentsModelTests (activeCommitments, pastCommitments)"},
    "CommitmentsModel.doneCommitments": {
        "state": "removed", "surviving_pin": "CommitmentsModelTests (pastCommitments)"},
    "BadgeCatalog.named(_:definitionNames:)": {
        "state": "removed", "surviving_pin": "BadgesModelTests (BadgeCatalog.named(_:))"},
    "Goal.isMet": {
        "state": "kept-for-blocker",
        "blockers": [("Packages/LibraryFeature/Sources/LibraryFeature/Views/HomeTodayLane.swift", 65, 65, "isMet")],
        "reason": "LibraryFeature is outside the W5-BINARY-HYGIENE write roots and no exception is granted "
                  "(RULES-DIGEST §4); the member is only declared there",
        "own_files": ["Packages/LibraryFeature/Sources/LibraryFeature/Views/HomeTodayLane.swift"],
        "follow_up": DEAD_API_FOLLOW_UP},
    "EquippedCosmetics": {
        "state": "deferred", "owner": "W5-SYNC-RESILIENCE",
        "reason": "Packages/Models decoders are W5-SYNC-RESILIENCE's write root (brief, Do not touch)"},
    "ShopPurchaseOutcome.isPurchased": {
        "state": "removed", "surviving_pin": "FlowPointsModelTests / ShopPurchaseHTTPTests (pattern match on the outcome)"},
    "EngagementRepository.currentBadges": {
        "state": "removed", "surviving_pin": "BadgesModelTests (readBadges(forceRefresh:).value)"},
    "ScenariosModel.mustCheckBeforeResubmit": {
        "state": "removed", "surviving_pin": "ScenarioRepositoryTests (unconfirmed-send re-read behaviour)"},
    "ScenariosModel.titleLimit": {
        "state": "removed", "surviving_pin": "ScenarioRepositoryTests (ScenarioBounds.title.upperBound)"},
    "ScenariosModel.fieldLimit": {
        "state": "removed", "surviving_pin": "ScenarioRepositoryTests (ScenarioBounds.scenario.upperBound)"},
    "TierModel.loopsFraction": {"state": "removed", "surviving_pin": "TierModelTests (nextTier.loopsPercent)"},
    "TierModel.categoriesFraction": {
        "state": "removed", "surviving_pin": "TierModelTests (nextTier.categoriesPercent)"},
    "AppError.isUpgradeRequired": {
        "state": "kept-for-blocker",
        "blockers": [("Packages/CoreKit/Sources/CoreKit/AppError.swift", 201, 201, "isUpgradeRequired")],
        "reason": "AppError.swift is outside the W5-BINARY-HYGIENE write roots (only SentryCrashReporter.swift "
                  "is granted in CoreKit Sources) and no exception is granted (RULES-DIGEST §4)",
        "own_files": ["Packages/CoreKit/Sources/CoreKit/AppError.swift"],
        "follow_up": DEAD_API_FOLLOW_UP},
    "AskTheBookModel.isQuestionTooLong": {
        "state": "deferred", "owner": "W5-SYNC-RESILIENCE",
        "reason": "AIFeature AskTheBookModel is W5-SYNC-RESILIENCE's write root (brief, Do not touch)"},
    "LockReason": {"state": "removed", "surviving_pin": "removed by W2-PAYWALL; pinned here against reappearance"},
    "EntitlementService.lockReason(for:)": {
        "state": "removed", "surviving_pin": "removed by W2-PAYWALL; pinned here against reappearance"},
    "EntitlementService.isBookUnlocked(_:)": {
        "state": "removed", "surviving_pin": "removed by W2-PAYWALL; pinned here against reappearance"},
    "EntitlementService.canStartNewBook": {
        "state": "removed", "surviving_pin": "removed by W2-PAYWALL; pinned here against reappearance"},
    "EntitlementRepository": {
        "state": "kept-for-blocker",
        "blockers": ENTITLEMENT_PAIR_BLOCKERS,
        "reason": "LiveEntitlementRepository.verifyAppleTransaction is the mapped producer of "
                  "apple-verify.post:liveentitlementrepository-verifyappletransaction; its inventory record, "
                  "DIRECT_PRODUCER_BINDINGS entry and count pins are integrator-owned (contracts/native-ios/**) "
                  "and the backend registry's apple-verify.post producer list is backend-owned, so the pair "
                  "cannot leave in a wave-5 package (contract-producer rule)",
        "own_files": ENTITLEMENT_PAIR_FILES, "pointer_files": ENTITLEMENT_PAIR_FILES,
        "follow_up": "one coordinated change: drop the inventory record and DIRECT_PRODUCER_BINDINGS entry, "
                     "the count pins and the backend apple-verify.post producer, then delete both files"},
    "LiveEntitlementRepository": {
        "state": "kept-for-blocker",
        "blockers": ENTITLEMENT_PAIR_BLOCKERS,
        "reason": "see EntitlementRepository (the same producer pair)",
        "own_files": ENTITLEMENT_PAIR_FILES, "pointer_files": ENTITLEMENT_PAIR_FILES,
        "follow_up": "see EntitlementRepository"},
}


def justification_failures(symbols, justifications, files, root=ROOT):
    """Every way the source disagrees with the table (empty when they agree)."""
    failures = []
    for name, (_issue, declaration, reference, scope) in symbols.items():
        entry = justifications.get(name)
        declared = hits(declaration, files, scope)
        if entry is None:
            failures.append(f"{name}: no entry in JUSTIFICATIONS ({'declared at ' + ', '.join(declared) if declared else 'not declared'})")
            continue
        state = entry.get("state")
        if state == "removed":
            mentions = hits(reference, files, scope)
            if mentions:
                failures.append(f"{name}: recorded removed, but production source still names it at {', '.join(mentions)}")
            if not entry.get("surviving_pin"):
                failures.append(f"{name}: a removed entry names no surviving pin")
        elif state == "kept-for-blocker":
            if not declared:
                failures.append(f"{name}: recorded kept, but no declaration remains; record it removed")
            if not entry.get("reason") or not entry.get("follow_up") or not entry.get("blockers"):
                failures.append(f"{name}: a kept entry needs a reason, blockers (file:line) and a follow-up")
            for path, first, last, token in entry.get("blockers", []):
                target = root / path
                lines = target.read_text(encoding="utf-8").splitlines() if target.is_file() else []
                cited = lines[first - 1:last] if lines else []
                if len(cited) != last - first + 1 or not any(token.lower() in l.lower() for l in cited):
                    failures.append(f"{name}: blocker {path}:{first}-{last} no longer names {token!r}; "
                                    f"the blocker is gone, so remove the symbol or re-cite it")
            own = set(entry.get("own_files", []))
            callers = [h for h in hits(reference, files, scope) if h.rsplit(":", 1)[0] not in own]
            if callers:
                failures.append(f"{name}: kept for a blocker with no production caller, but it is now named at "
                                f"{', '.join(callers)}; move the entry to a production-caller justification")
            for path in entry.get("pointer_files", []):
                if THIS_MODULE not in files.get(path, ""):
                    failures.append(f"{name}: {path} does not point readers at {THIS_MODULE}")
        elif state == "deferred":
            if not entry.get("owner") or not entry.get("reason"):
                failures.append(f"{name}: a deferred entry needs the owning sibling and a reason")
            if not declared:
                failures.append(f"{name}: deferred to {entry.get('owner')}, but no declaration remains; record it removed")
        else:
            failures.append(f"{name}: unknown state {state!r}")
    for name in sorted(set(justifications) - set(symbols)):
        failures.append(f"{name}: a JUSTIFICATIONS entry for a symbol the scan does not know")
    return failures


def issue_symbols(*issues):
    return {name: spec for name, spec in SYMBOLS.items() if spec[0] in issues}


class DeadModelApiTests(unittest.TestCase):
    """V2-07 and V2-22: a model API nothing calls in production is a finding."""

    def test_v2_dead_model_apis_removed_or_justified(self):
        symbols = issue_symbols("V2-07", "V2-22")
        self.assertEqual(len(symbols), 20)
        failures = justification_failures(symbols, {k: v for k, v in JUSTIFICATIONS.items() if k in symbols},
                                           production_sources())
        self.assertEqual(failures, [], "\n".join(failures))

    def test_scan_refuses_an_empty_tree(self):
        with tempfile.TemporaryDirectory() as empty:
            with self.assertRaises(AssertionError):
                production_sources(Path(empty))

    def test_a_reintroduced_or_unrecorded_symbol_fails_the_check(self):
        files = dict(production_sources())
        symbols = issue_symbols("V2-07", "V2-22")
        table = {k: v for k, v in JUSTIFICATIONS.items() if k in symbols}
        reintroduced = dict(files, **{ENGAGEMENT + "Probe.swift": "public func fetchBadges() {}"})
        self.assertTrue(any("fetchBadges" in f for f in justification_failures(symbols, table, reintroduced)))
        unrecorded = {k: v for k, v in table.items() if k != "Goal.isMet"}
        self.assertTrue(any(f.startswith("Goal.isMet: no entry") for f in justification_failures(symbols, unrecorded, files)))
        called = dict(files, **{"Packages/LibraryFeature/Sources/LibraryFeature/Probe.swift": "_ = goal.isMet"})
        self.assertTrue(any("Goal.isMet: kept" in f for f in justification_failures(symbols, table, called)))


class BillingClientRemainderTests(unittest.TestCase):
    """CL-121 remainder (W2-PAYWALL reported PARTIAL): the dead second billing client."""

    def test_cl121_billing_clients_removed_or_justified(self):
        symbols = issue_symbols("CL-121")
        self.assertEqual(sorted(symbols), sorted([
            "LockReason", "EntitlementService.lockReason(for:)", "EntitlementService.isBookUnlocked(_:)",
            "EntitlementService.canStartNewBook", "EntitlementRepository", "LiveEntitlementRepository"]))
        files = production_sources()
        self.assertFalse((ROOT / PAYWALL / "LockReason.swift").exists(), "LockReason.swift is back")
        failures = justification_failures(symbols, {k: v for k, v in JUSTIFICATIONS.items() if k in symbols}, files)
        self.assertEqual(failures, [], "\n".join(failures))


if __name__ == "__main__":
    unittest.main()
