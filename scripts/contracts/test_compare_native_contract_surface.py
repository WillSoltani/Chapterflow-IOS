#!/usr/bin/env python3
"""Tests for the native contract-surface comparison lane (WP-CONTRACT-02).

Includes the RED proof: with a documented mechanical drift removed from the
ledger, the comparison lane reports undocumented drift and the CLI exits 1;
with the committed ledger it exits 0. This proves the lane FAILS on
undocumented drift and passes only when every mechanical drift is recorded.
"""

from __future__ import annotations

import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

import compare_native_contract_surface as cmp  # noqa: E402
import generate_backend_route_surface as gen  # noqa: E402

REPO_ROOT = SCRIPT_DIR.parents[1]
SURFACE = json.loads(cmp.SURFACE_PATH.read_text(encoding="utf-8"))
BUNDLE = json.loads(cmp.BUNDLE_PATH.read_text(encoding="utf-8"))
LEDGER = json.loads(cmp.LEDGER_PATH.read_text(encoding="utf-8"))
MANIFEST = json.loads(
    (REPO_ROOT / "contracts/native-ios/v1/deployment-compatibility-manifest.json")
    .read_text(encoding="utf-8")
)

PIN = gen.EXPECTED_BACKEND_REVISION


class SurfaceFixtureBinding(unittest.TestCase):
    def test_surface_is_bound_to_the_pin(self) -> None:
        self.assertEqual(SURFACE["backendRevision"], PIN)
        self.assertTrue(SURFACE["revisionMatchesPin"])
        self.assertEqual(SURFACE["deployedAssumption"], "deployed_equals_source_pin")
        self.assertEqual(SURFACE["schemaVersion"], gen.SCHEMA_VERSION)

    def test_surface_covers_every_in_scope_operation(self) -> None:
        got = {
            entry["operationId"]
            for route in SURFACE["routes"]
            for entry in route["methods"].values()
        }
        expected = {
            op for spec in gen.IN_SCOPE_ROUTES for op in spec["operations"].values()
        }
        self.assertEqual(got, expected)

    def test_recorded_facts_reference_only_exported_methods(self) -> None:
        for route in SURFACE["routes"]:
            for method, entry in route["methods"].items():
                self.assertIn(method, route["exportedMethods"])


class DeploymentManifestBinding(unittest.TestCase):
    def test_manifest_matches_surface_revision_and_operations(self) -> None:
        self.assertEqual(MANIFEST["sourceRevisionInspected"], PIN)
        self.assertEqual(MANIFEST["deployedRevision"], PIN)
        self.assertFalse(MANIFEST["runtimeProbePerformed"])
        manifest_ops = {row["operationId"] for row in MANIFEST["contracts"]}
        surface_ops = {
            entry["operationId"]
            for route in SURFACE["routes"]
            for entry in route["methods"].values()
        }
        self.assertEqual(manifest_ops, surface_ops)
        for row in MANIFEST["contracts"]:
            self.assertEqual(row["backend_revision"], PIN)
            self.assertEqual(row["deployed_assumption"], "deployed_equals_source_pin")
            self.assertIn("verified_at", row)
            self.assertIn("method", row)
            self.assertIn("route", row)


class ComparisonSemantics(unittest.TestCase):
    def test_committed_state_has_no_undocumented_drift(self) -> None:
        report = cmp.compare(SURFACE, BUNDLE, LEDGER)
        self.assertEqual(report["undocumentedDriftCount"], 0)
        # WP-CONTRACT-03 FIXED the two notebook path producers, so their ledger
        # entries no longer reproduce as mechanical drift; they are surfaced as
        # resolved instead (asserted below). quiz-check.post is still routed to
        # WP-QUIZ-02 and still drifts.
        self.assertEqual(report["mechanicalDriftCount"], 1)
        drift_ops = {d["operationId"] for d in report["mechanicalDrifts"]}
        self.assertEqual(drift_ops, {"quiz-check.post"})
        self.assertEqual(report["resolvedLedgerDriftCount"], 2)
        self.assertEqual(
            {r["operationId"] for r in report["resolvedLedgerDrifts"]},
            {"notebook.delete", "notebook.patch"},
        )
        # Every mechanical drift is a PATH drift; methods all match.
        self.assertTrue(all(d["dimension"] == "path" for d in report["mechanicalDrifts"]))

    def test_committed_report_matches_a_fresh_comparison(self) -> None:
        fresh = cmp.compare(SURFACE, BUNDLE, LEDGER)
        committed = json.loads(
            cmp.REPORT_PATH.read_text(encoding="utf-8")
        )
        self.assertEqual(committed, fresh)

    def test_red_proof_undocumented_drift_is_detected(self) -> None:
        """RED: drop a documented mechanical drift -> undocumented -> fatal."""
        # Retargeted from notebook.delete, whose producer WP-CONTRACT-03 fixed:
        # a drift that no longer reproduces cannot prove the lane detects an
        # undocumented one. quiz-check.post still drifts against the deployed
        # route, so removing its ledger entry is a real RED.
        stripped = copy.deepcopy(LEDGER)
        stripped["documentedDrifts"] = [
            d
            for d in stripped["documentedDrifts"]
            if not (d["operationId"] == "quiz-check.post" and d["dimension"] == "path")
        ]
        report = cmp.compare(SURFACE, BUNDLE, stripped)
        self.assertEqual(report["undocumentedDriftCount"], 1)
        self.assertEqual(report["undocumentedDrifts"][0]["operationId"], "quiz-check.post")

    def test_resolved_drift_is_surfaced_not_fatal(self) -> None:
        """A ledger path-drift that no longer reproduces is 'resolved', not fatal."""
        # quiz-submit.post actually MATCHES the backend path; a spurious ledger
        # path-drift for it must show up as resolved (a producer that got fixed)
        # rather than a mechanical drift or an error.
        augmented = copy.deepcopy(LEDGER)
        augmented["documentedDrifts"].append(
            {
                "operationId": "quiz-submit.post",
                "dimension": "path",
                "severity": "major",
                "resolutionOwner": "ios",
                "routedTo": "stale-entry-for-test",
            }
        )
        report = cmp.compare(SURFACE, BUNDLE, augmented)
        resolved_ops = {r["operationId"] for r in report["resolvedLedgerDrifts"]}
        self.assertIn("quiz-submit.post", resolved_ops)
        self.assertEqual(report["undocumentedDriftCount"], 0)
        self.assertEqual(report["mechanicalDriftCount"], 1)

    def test_semantic_findings_are_recorded(self) -> None:
        report = cmp.compare(SURFACE, BUNDLE, LEDGER)
        # 6 -> 13: WP-CONTRACT-03 recorded the semantic drifts it uncovered
        # (reading/audio wire shape, response envelopes, idempotency, the audio
        # increment source, and audio durability) instead of papering over them.
        # The report carries every non-mechanical ledger entry, open or closed.
        #
        # 13 -> 14: WP-AUDIO-02 round 3 added the audio-plan.get
        # [offline_playback] entry — a real, deliberately-not-fixed finding — but
        # did not move this census or the dimension whitelist below, which is why
        # this lane was already RED at base f2bf2fc (14 != 13, and the whitelist
        # would then have rejected "offline_playback"). WP-CONTRACT-04 measured
        # that failure before changing anything and corrected the census to what
        # the ledger actually holds. It is deliberately a hand-written number:
        # deriving it from the ledger would make the assertion self-fulfilling.
        #
        # 14 -> 16: WP-AUDIO-OFFLINE-01 round 2 added audio-plan.get
        # [segment_identity] without moving this census or the whitelist, so
        # the lane was RED again at the W1 base (15 != 14, measured by
        # W1-AUDIO-DOWNLOADS before any change). W1-AUDIO-DOWNLOADS then added
        # audio-plan.get [response_field] (CL-019, the segment role's wire key is
        # `type`, not `kind`) and closed audio-plan.get [response_envelope]
        # (CL-002). Both new dimensions join the whitelist below.
        self.assertEqual(report["semanticFindingCount"], 16)
        statuses = {
            (f["operationId"], f["dimension"]): f["status"]
            for f in report["semanticRoutedFindings"]
        }
        self.assertEqual(statuses[("audio-plan.get", "response_envelope")], "closed")
        self.assertEqual(statuses[("audio-plan.get", "response_field")], "closed")
        self.assertEqual(statuses[("audio-plan.get", "segment_identity")], "closed")
        self.assertEqual(statuses[("audio-plan.get", "offline_playback")], "closed")
        dims = {f["dimension"] for f in report["semanticRoutedFindings"]}
        self.assertTrue(
            dims.issubset(
                {
                    "query_key",
                    "request_body",
                    "response_envelope",
                    "response_transport",
                    "idempotency",
                    "increment_source",
                    "durability",
                    "offline_playback",
                    "segment_identity",
                    "response_field",
                }
            )
        )
        # Every recorded finding names an owner and a destination, and declares
        # a status — an entry that records a drift without saying who fixes it
        # or where it stands is not a record.
        for finding in report["semanticRoutedFindings"]:
            self.assertIn(
                finding["resolutionOwner"],
                {
                    "ios",
                    "backend",
                    "coordinated",
                    "product_or_backend_decision",
                    "product_or_security_decision",
                },
            )
            self.assertTrue(finding.get("routedTo"))
            self.assertIn(
                finding["status"],
                {"open_routed", "partially_closed", "closed"},
            )


class ComparisonCLI(unittest.TestCase):
    def test_cli_check_passes_on_committed_state(self) -> None:
        proc = subprocess.run(
            [sys.executable, str(SCRIPT_DIR / "compare_native_contract_surface.py"), "--check"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_cli_red_proof_exits_1_when_drift_undocumented(self) -> None:
        original = cmp.LEDGER_PATH.read_text(encoding="utf-8")
        stripped = copy.deepcopy(LEDGER)
        stripped["documentedDrifts"] = [
            d
            for d in stripped["documentedDrifts"]
            if not (d["operationId"] == "quiz-check.post" and d["dimension"] == "path")
        ]
        try:
            cmp.LEDGER_PATH.write_text(
                json.dumps(stripped, indent=2) + "\n", encoding="utf-8"
            )
            proc = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_DIR / "compare_native_contract_surface.py"),
                    "--check",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
            self.assertIn("UNDOCUMENTED CONTRACT DRIFT", proc.stderr)
            self.assertIn("quiz-check.post", proc.stderr)
        finally:
            cmp.LEDGER_PATH.write_text(original, encoding="utf-8")


class GeneratorBinding(unittest.TestCase):
    """Optional: re-derive the surface from a backend checkout when available."""

    def test_generator_check_matches_committed_surface(self) -> None:
        backend_root = os.environ.get("CF_BACKEND_ROOT", "/private/tmp/cf-backend-ref")
        if not (Path(backend_root) / gen.ROUTE_ROOT).is_dir():
            self.skipTest(f"backend checkout not available at {backend_root}")
        head = gen._run_git(Path(backend_root), "rev-parse", "HEAD")
        if head != PIN:
            self.skipTest(f"backend checkout not at pin ({head[:12]} != {PIN[:12]})")
        rc = gen.main(
            [
                "--backend-root",
                backend_root,
                "--out",
                str(REPO_ROOT / "contracts/native-ios/v1/backend-route-surface.json"),
                "--check",
            ]
        )
        self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
