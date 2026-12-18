#!/usr/bin/env python3
"""The required gate accepts exactly the proof the pr-v2 contract step emits.

W8-CONTRACT-REPIN: ``required_gate.EXPECTED_CONTRACT_PROOF`` is a literal, and
so are the pr-v2 step's expected proof line and ``expected_counts``. This test
runs the pr-v2 step's own Python (extracted from the workflow, never retyped)
on the proof line the verifier prints for the committed manifest, then feeds
the proof that step writes to the gate. A stale literal on either side fails.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import required_gate  # noqa: E402
import test_ci_workflow as workflow_tests  # noqa: E402

MANIFEST = ROOT / "contracts/native-ios/v1/ios-source-inventory-manifest.json"
STEP_NAME = "Verify current-worktree native contract semantics"


def committed_proof_line() -> str:
    manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
    return (
        "Current iOS contract semantics passed "
        f"({manifest['operationKeyCount']} operations / "
        f"{manifest['producerVariantCount']} producers / "
        f"{manifest['matrixRowCount']} matrix rows / "
        f"{manifest['relationalRecordCount']} relations)."
    )


def pr_v2_proof_script() -> str:
    job = workflow_tests.job_block("contract-semantics", "lint")
    step = workflow_tests.step_block(job, STEP_NAME)
    body = step.split("<<'PY'\n", 1)[1].split("\n          PY\n", 1)[0]
    return textwrap.dedent(body)


def run_pr_v2_proof(contract_output: str) -> subprocess.CompletedProcess[str]:
    with tempfile.TemporaryDirectory() as scratch:
        output = Path(scratch) / "github-output"
        output.write_text("", encoding="utf-8")
        environment = os.environ.copy()
        environment.update({"CONTRACT_OUTPUT": contract_output, "PYTHONDONTWRITEBYTECODE": "1"})
        result = subprocess.run(
            [sys.executable, "-", str(output)],
            input=pr_v2_proof_script(),
            cwd=ROOT,
            env=environment,
            text=True,
            capture_output=True,
        )
        result.stdout = output.read_text(encoding="utf-8")
        return result


def gate_errors(proof: str) -> list[str]:
    selected = workflow_tests.plan_payload(app=True)
    if not selected["run_contract_semantics"]:
        raise AssertionError("the authoritative plan must require Native Contract Semantics")
    results = workflow_tests.expected_results(
        selected,
        compile_boundary_result="success",
        contract_proof=proof,
    )
    return required_gate.verify_required(
        json.dumps(selected),
        results,
        workflow_tests.ALL_PACKAGES,
        workflow_tests.GRAPH,
        selected,
    )


class ContractProofReachesTheGate(unittest.TestCase):
    def test_pr_v2_proof_for_the_committed_manifest_passes_the_gate(self) -> None:
        result = run_pr_v2_proof(committed_proof_line())
        self.assertEqual(result.returncode, 0, result.stderr)
        proof_lines = [line for line in result.stdout.splitlines() if line.startswith("proof=")]
        self.assertEqual(len(proof_lines), 1, result.stdout)
        proof = proof_lines[0].removeprefix("proof=")
        self.assertEqual(json.loads(proof), required_gate.EXPECTED_CONTRACT_PROOF)
        self.assertEqual(gate_errors(proof), [])

    def test_gate_rejects_a_proof_one_count_away(self) -> None:
        proof = dict(required_gate.EXPECTED_CONTRACT_PROOF)
        for key in ("operations", "producers", "matrix_rows", "relations"):
            with self.subTest(key=key):
                moved = {**proof, key: proof[key] + 1}
                errors = gate_errors(json.dumps(moved, separators=(",", ":"), sort_keys=True))
                self.assertTrue(
                    any("proof output does not match" in error for error in errors), errors
                )

    def test_pr_v2_step_rejects_a_verifier_line_for_other_counts(self) -> None:
        line = committed_proof_line().replace(" operations /", "0 operations /", 1)
        result = run_pr_v2_proof(line)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("malformed proof output", result.stderr)
        self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
