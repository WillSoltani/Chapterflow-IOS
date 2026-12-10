#!/usr/bin/env python3
"""Tests for the native contract-surface comparison lane (WP-CONTRACT-02).

Includes the RED proof: with a documented mechanical drift removed from the
ledger, the comparison lane reports undocumented drift and the CLI exits 1;
with the committed ledger it exits 0. This proves the lane FAILS on
undocumented drift and passes only when every mechanical drift is recorded.
"""

from __future__ import annotations

import copy
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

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


def synthetic_path_drift() -> tuple[dict, str]:
    surface = copy.deepcopy(SURFACE)
    reported = cmp.compare(SURFACE, BUNDLE, LEDGER)
    matching = {row["operationId"] for row in reported["comparisons"]} & cmp.NETWORKING_PRODUCERS.keys()
    documented_paths = {row["operationId"] for row in LEDGER["documentedDrifts"] if row["dimension"] == "path"}
    operation = sorted(matching - documented_paths)[0]
    for route in surface["routes"]:
        if any(row["operationId"] == operation for row in route["methods"].values()):
            # Split the route so changing its template affects only the selected method.
            method = next(key for key, row in route["methods"].items() if row["operationId"] == operation)
            entry = route["methods"].pop(method)
            surface["routes"].append({**route, "routeTemplate": "/synthetic/moved", "methods": {method: entry}})
            break
    return surface, operation


class ComparisonSemantics(unittest.TestCase):
    def test_committed_state_has_no_undocumented_drift(self) -> None:
        report = cmp.compare(SURFACE, BUNDLE, LEDGER)
        self.assertEqual(report["undocumentedDriftCount"], 0)
        documented = {(row["operationId"], row["dimension"]) for row in LEDGER["documentedDrifts"]}
        actual = {(row["operationId"], row["dimension"]) for row in report["mechanicalDrifts"]}
        self.assertTrue(actual <= documented)
        self.assertEqual(report["mechanicalDriftCount"], len(actual))
        self.assertEqual(
            {r["operationId"] for r in report["resolvedLedgerDrifts"] if r["operationId"].startswith("notebook.")},
            {"notebook.delete", "notebook.patch"},
        )
        self.assertTrue(all(d["dimension"] == "path" for d in report["mechanicalDrifts"]))

    def test_compared_plus_uncovered_equals_bundle_operations(self) -> None:
        report = cmp.compare(SURFACE, BUNDLE, LEDGER)
        scope = cmp.comparison_scope(report, BUNDLE)
        compared = set(scope["compared"])
        uncovered = {row["operationId"] for row in scope["uncovered"]}
        bundle_ids = {row["id"] for row in BUNDLE["operations"]}
        self.assertEqual(compared, {row["operationId"] for row in report["comparisons"]})
        self.assertFalse(compared & uncovered)
        self.assertEqual(compared | uncovered, bundle_ids)
        self.assertEqual(scope["bundleOperationCount"], len(bundle_ids))
        self.assertEqual(len(uncovered), len(scope["uncovered"]))
        self.assertTrue(all(row["reason"].strip() for row in scope["uncovered"]))

    def test_no_artifact_claims_unscoped_source_of_truth(self) -> None:
        description = LEDGER["description"]
        self.assertIn("operation ids compared", description)
        self.assertIn("scripts/ci/contract-drift-scope.json", description)
        self.assertNotIn("THIS LEDGER is the source of truth", description)

    def test_committed_report_matches_a_fresh_comparison(self) -> None:
        fresh = cmp.compare(SURFACE, BUNDLE, LEDGER)
        committed = json.loads(
            cmp.REPORT_PATH.read_text(encoding="utf-8")
        )
        self.assertEqual(committed, fresh)

    def test_red_proof_undocumented_drift_is_detected(self) -> None:
        surface, operation = synthetic_path_drift()
        report = cmp.compare(surface, BUNDLE, LEDGER)
        scope = cmp.comparison_scope(report, BUNDLE)
        self.assertIn(operation, scope["compared"])
        self.assertEqual(
            [(row["operationId"], row["dimension"]) for row in report["undocumentedDrifts"]],
            [(operation, "path")],
        )

    def test_comparison_holds_without_quiz_check(self) -> None:
        retired_id = "quiz-check.post"
        bundle = copy.deepcopy(BUNDLE)
        bundle["operations"] = [row for row in bundle["operations"] if row["id"] != retired_id]
        surface, operation = synthetic_path_drift()
        report = cmp.compare(surface, bundle, LEDGER)
        scope = cmp.comparison_scope(report, bundle)
        ids = {row["id"] for row in bundle["operations"]}
        self.assertEqual(set(scope["compared"]) | {row["operationId"] for row in scope["uncovered"]}, ids)
        self.assertNotIn(retired_id, scope["compared"])
        self.assertIn(operation, scope["compared"])
        self.assertEqual([row["operationId"] for row in report["undocumentedDrifts"]], [operation])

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
        self.assertEqual(report["mechanicalDrifts"], cmp.compare(SURFACE, BUNDLE, LEDGER)["mechanicalDrifts"])

    def test_semantic_findings_are_recorded(self) -> None:
        report = cmp.compare(SURFACE, BUNDLE, LEDGER)
        expected = [row for row in LEDGER["documentedDrifts"] if row["dimension"] not in {"method", "path"}]
        self.assertEqual(report["semanticFindingCount"], len(expected))
        self.assertEqual(report["semanticRoutedFindings"], expected)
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
        surface, operation = synthetic_path_drift()
        with tempfile.TemporaryDirectory() as scratch, contextlib.redirect_stderr(io.StringIO()) as stderr:
            path = Path(scratch) / "surface.json"
            path.write_text(json.dumps(surface))
            with mock.patch.object(cmp, "SURFACE_PATH", path):
                self.assertEqual(cmp.main(["--check"]), 1)
        self.assertIn("UNDOCUMENTED CONTRACT DRIFT", stderr.getvalue())
        self.assertIn(operation, stderr.getvalue())

    def test_scope_check_fails_when_stale(self) -> None:
        self.assertEqual(cmp.main(["--check", "--scope-only"]), 0)
        scope = json.loads(cmp.SCOPE_PATH.read_text())
        for mutation in ("remove operation", "remove reason"):
            with self.subTest(mutation=mutation), tempfile.TemporaryDirectory() as scratch:
                damaged = copy.deepcopy(scope)
                if mutation == "remove operation":
                    damaged["uncovered"].pop()
                else:
                    del damaged["uncovered"][0]["reason"]
                path = Path(scratch) / "scope.json"
                path.write_text(cmp._canonical_json(damaged))
                with mock.patch.object(cmp, "SCOPE_PATH", path), contextlib.redirect_stderr(io.StringIO()) as stderr:
                    self.assertEqual(cmp.main(["--check", "--scope-only"]), 1)
                self.assertIn("contract-drift-scope.json is missing or stale", stderr.getvalue())


class GeneratorBinding(unittest.TestCase):
    """Optional: re-derive the surface from a backend checkout when available."""

    def test_generator_check_matches_committed_surface(self) -> None:
        backend_root = os.environ.get("CF_BACKEND_ROOT")
        if not backend_root or not (Path(backend_root) / gen.ROUTE_ROOT).is_dir():
            self.skipTest("pinned backend checkout is not available via CF_BACKEND_ROOT")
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
