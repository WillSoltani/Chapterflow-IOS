#!/usr/bin/env python3
"""Keep the scoped auth teardown and workflow claims tied to their implementations."""
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
AUTH = "docs/ios/AUTH_EXECUTION_STATUS.md"
SIGNING = "docs/ios/SIGNING-AND-RELEASE.md"
ROWS = (
    ("Refresh proves an unrecoverable", ("re-read", "purge debt", "session-expired notice")),
    ("| Explicit sign-out starts |", ("Quiesce the active account scope", "Retain the mirror")),
    ("| Amplify reports " + chr(96) + ".signedOutLocally", ("re-read", "hand back", "purge debt")),
    ("| Amplify reports " + chr(96) + ".failedLocally", ("Preserve the mirror", "hand back", "return failure")),
)


def auth_rows():
    lines = (ROOT / AUTH).read_text().splitlines()
    for marker, claims in ROWS:
        matches = [line for line in lines if line.startswith("|") and marker in line]
        if len(matches) != 1:
            raise AssertionError(f"cannot identify one transition row for {marker}")
        yield matches[0], claims


class AuthDocClaimsTests(unittest.TestCase):
    def test_auth_documents_claim_only_what_code_does(self):
        for row, claims in auth_rows():
            for claim in claims:
                self.assertIn(claim, row)
        for file in (
            "Packages/SettingsFeature/Sources/SettingsFeature/SettingsModel.swift",
            "Packages/SettingsFeature/Tests/SettingsFeatureTests/AppLockRemovalGuardTests.swift",
        ):
            content = (ROOT / file).read_text()
            self.assertIn("removed AppLockManager", " ".join(content.replace("///", "").split()))
            self.assertNotIn("AuthKit.AppLockManager", content)
        reconcile = (ROOT / "docs/RECONCILE-INTEGRATION-SPEC.md").read_text()
        self.assertRegex(reconcile, r"direct .signInWithApple. entry point was removed")
        self.assertIn("Apple sign-in uses Cognito Hosted UI", reconcile)

    def test_every_symbol_an_auth_row_cites_exists(self):
        swift_root = ROOT / "Packages"
        sources = "\n".join(
            file.read_text() for package in swift_root.iterdir()
            for file in (package / "Sources").rglob("*.swift")
        )
        for row, _ in auth_rows():
            for reference in re.findall(r"\x60([^\x60]+)\x60", row):
                identifier = re.match(r"\.?([A-Za-z_]\w*)(?:\([^)]*\))?$", reference)
                if identifier:
                    name = identifier.group(1)
                    declaration = rf"\b(?:case|func|struct|class|actor|enum|var|let)\s+{name}\b"
                    self.assertIsNotNone(re.search(declaration, sources), f"undefined auth symbol: {name}")

    def test_signing_doc_claims_required_only_with_the_enable_dependency(self):
        text = (ROOT / SIGNING).read_text()
        section = text.split("### Release workflow", 1)[1].split("### Contract-drift workflow", 1)[0]
        self.assertIn("step when " + chr(96) + "pr-v2.yml" + chr(96) + " runs.", section)
        self.assertRegex(section, r"CI — Required enforcement on GitHub\s+requires RP-01, the owner-authorized enable step at W8-PUSH-CI")
        self.assertNotIn("on every run of that workflow", text)


if __name__ == "__main__":
    unittest.main()
