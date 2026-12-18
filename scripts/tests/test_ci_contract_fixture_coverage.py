#!/usr/bin/env python3
"""Require every backend-owned success fixture to have a decode test or exemption."""
import collections
import json
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
BUNDLE = ROOT / "contracts/native-ios/v1/contract-bundle.json"
EXEMPTIONS = ROOT / "scripts/ci/contract-fixture-exemptions.json"
DECODERS = {
    "Packages/Models/Tests/ModelsTests/BackendOwnedContractTests.swift": "modelCase",
    "Packages/AppFeature/Tests/AppFeatureTests/NativeContractFixtureDecodeTests.swift": "fixtureCase",
}


class ContractFixtureCoverageTests(unittest.TestCase):
    def test_every_success_fixture_is_decoded_or_exempt(self):
        bundle = json.loads(BUNDLE.read_text())
        success_ids = {
            op["id"] for op in bundle["operations"] if (op.get("fixtures") or {}).get("success")
        }
        self.assertTrue(success_ids)
        decoded = collections.Counter()
        for relative, helper in DECODERS.items():
            source = (ROOT / relative).read_text()
            decoded.update(re.findall(rf'(?m)^\s*{helper}\("([^"]+)", \w+\.self\)', source))
        self.assertTrue(decoded)
        self.assertTrue(all(value == 1 for value in decoded.values()), decoded)
        exemptions = json.loads(EXEMPTIONS.read_text())
        exempt_ids = {row["operationId"] for row in exemptions}
        self.assertEqual(len(exempt_ids), len(exemptions), "duplicate exemption")
        for row in exemptions:
            self.assertRegex(row["reason"], r"^(?:body ignored|binary|no production consumer|internal type|OD cut|response_mismatch): \S")
            self.assertNotIn("\n", row["reason"])
        covered = set(decoded)
        self.assertFalse(covered & exempt_ids, "remove exemptions for newly decoded fixtures")
        self.assertEqual(covered | exempt_ids, success_ids)


if __name__ == "__main__":
    unittest.main()
