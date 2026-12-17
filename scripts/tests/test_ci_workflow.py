#!/usr/bin/env python3

from __future__ import annotations

import copy
import json
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = ROOT / ".github/workflows/pr-v2.yml"
LEGACY_WORKFLOW_PATH = ROOT / ".github/workflows/pr.yml"
sys.path.insert(0, str(ROOT / "scripts/ci"))

import plan  # noqa: E402
import required_gate  # noqa: E402


GRAPH = plan.load_graph(ROOT)
ALL_PACKAGES = plan.testable_packages(ROOT, GRAPH)
CONTRACT_PROOF = json.dumps(
    {
        "schema_version": 1,
        "operations": 83,
        "producers": 93,
        "matrix_rows": 29,
        "relations": 93,
        "policy_digest_valid": True,
    },
    separators=(",", ":"),
    sort_keys=True,
)


def workflow_text() -> str:
    return WORKFLOW_PATH.read_text(encoding="utf-8")


def plan_payload(*, app: bool) -> dict[str, object]:
    if app:
        return required_gate.authoritative_plan_from_environment(
            ROOT, GRAPH, trusted_environment()
        )
    return plan.create_plan(
        root=ROOT,
        graph=GRAPH,
        changed_files=["docs/README.md"],
        base_sha="a" * 40,
        head_sha="b" * 40,
        merge_base="a" * 40,
        event="pull_request",
        mode="affected",
        labels=[],
        package_override=[],
        ui_override="auto",
        max_shards=2,
    )


def trusted_environment() -> dict[str, str]:
    def revision(name: str) -> str:
        return subprocess.run(
            ["git", "rev-parse", name],
            cwd=ROOT,
            check=True,
            text=True,
            stdout=subprocess.PIPE,
        ).stdout.strip()

    return {
        "CI_BASE_SHA": revision("HEAD"),
        "CI_EVENT_NAME": "pull_request",
        "CI_HEAD_SHA": revision("HEAD"),
        "CI_INPUT_MODE": "affected",
        "CI_INPUT_PACKAGES": "",
        "CI_INPUT_SHARDS": "2",
        "CI_INPUT_UI": "auto",
        "CI_LABELS_JSON": "[]",
    }


def expected_results(
    selected: dict[str, object],
    *,
    compile_boundary_result: str,
    contract_result: str | None = None,
    contract_proof: str | None = None,
    release_build_result: str | None = None,
    scheduled_guards_result: str | None = None,
) -> dict[str, str]:
    contract_required = bool(selected["run_contract_semantics"])
    app_required = bool(selected["run_app_build"] or selected["run_ui_tests"])
    return {
        "app-and-ui": "success" if app_required else "skipped",
        "compile-boundaries": compile_boundary_result,
        "contract-proof": (
            CONTRACT_PROOF if contract_required else ""
        ) if contract_proof is None else contract_proof,
        "contract-semantics": (
            "success" if contract_required else "skipped"
        ) if contract_result is None else contract_result,
        "lint": "success" if selected["run_lint"] else "skipped",
        "package-tests": "success" if selected["affected_packages"] else "skipped",
        "plan": "success",
        "release-build": (
            "success" if selected["run_app_build"] else "skipped"
        ) if release_build_result is None else release_build_result,
        "scheduled-guards": (
            "success" if required_gate.scheduled_guards_required(selected) else "skipped"
        ) if scheduled_guards_result is None else scheduled_guards_result,
    }


def run_aggregate(
    *,
    app: bool,
    compile_boundary_result: str,
    contract_result: str | None = None,
    contract_proof: str | None = None,
    payload: dict[str, object] | None = None,
    release_build_result: str | None = None,
    scheduled_guards_result: str | None = None,
) -> subprocess.CompletedProcess[str]:
    if not app:
        raise ValueError("subprocess integration uses independently recomputed full authority")
    authority = trusted_environment()
    selected = copy.deepcopy(payload if payload is not None else plan_payload(app=True))
    results = expected_results(
        selected,
        compile_boundary_result=compile_boundary_result,
        contract_result=contract_result,
        contract_proof=contract_proof,
        release_build_result=release_build_result,
        scheduled_guards_result=scheduled_guards_result,
    )
    environment = os.environ.copy()
    environment.update(authority)
    environment.update(
        {
            "APP_RESULT": results["app-and-ui"],
            "COMPILE_BOUNDARY_RESULT": results["compile-boundaries"],
            "CONTRACT_PROOF": results["contract-proof"],
            "CONTRACT_RESULT": results["contract-semantics"],
            "LINT_RESULT": results["lint"],
            "PACKAGE_RESULT": results["package-tests"],
            "PLAN_JSON": json.dumps(selected),
            "PLAN_RESULT": results["plan"],
            "PYTHONDONTWRITEBYTECODE": "1",
            "RELEASE_BUILD_RESULT": results["release-build"],
            "SCHEDULED_GUARDS_RESULT": results["scheduled-guards"],
        }
    )
    return subprocess.run(
        [sys.executable, str(ROOT / "scripts/ci/required_gate.py")],
        cwd=ROOT,
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=environment,
    )


def cache_classifier_scripts() -> dict[str, str]:
    source = workflow_text()
    scripts: dict[str, str] = {}
    for step_name in (
        "Summarize package shard",
        "Summarize app and UI validation",
    ):
        step = source.split(f"      - name: {step_name}\n", 1)[1].split(
            "\n      - name:", 1
        )[0]
        start = step.index("          cache_status=unavailable\n")
        end = step.index("          failure_category=none\n", start)
        scripts[step_name] = textwrap.dedent(step[start:end])
    return scripts


def run_cache_classifier(
    script: str,
    *,
    event: str,
    mode: str,
    outcome: str,
    hit: str,
) -> subprocess.CompletedProcess[str]:
    environment = os.environ.copy()
    environment.update(
        {
            "CACHE_HIT": hit,
            "EVENT_NAME": event,
            "INPUT_MODE": mode,
            "SOURCE_CACHE_OUTCOME": outcome,
        }
    )
    with tempfile.TemporaryDirectory() as directory:
        environment["GITHUB_OUTPUT"] = str(Path(directory) / "github-output.txt")
        return subprocess.run(
            [
                "bash",
                "-eu",
                "-o",
                "pipefail",
                "-c",
                f"{script}\nprintf '%s\\n' \"$cache_status\"\n",
            ],
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=environment,
        )


class CIWorkflowTests(unittest.TestCase):
    def test_aggregate_accepts_the_published_plan_and_rejects_a_wrong_digest(self) -> None:
        published = plan.published_plan(plan_payload(app=True))
        accepted = run_aggregate(
            app=True, compile_boundary_result="success", payload=published
        )
        self.assertEqual(accepted.returncode, 0, accepted.stderr)

        wrong = copy.deepcopy(published)
        wrong["changed_files"]["sha256"] = "0" * 64
        rejected = run_aggregate(
            app=True, compile_boundary_result="success", payload=wrong
        )
        self.assertEqual(rejected.returncode, 1)
        self.assertIn("differing fields: changed_files", rejected.stderr)

    def test_contract_job_runs_current_worktree_verifier_once_on_ubuntu(self) -> None:
        workflow = workflow_text()
        contract_job = workflow.split("\n  contract-semantics:\n", 1)[1].split(
            "\n  lint:\n", 1
        )[0]
        command = (
            "python3 scripts/contracts/verify_ios_incremental_contract_drift.py "
            "--layer worktree"
        )
        self.assertEqual(contract_job.count(command), 1)
        self.assertIn("name: Native Contract Semantics", contract_job)
        self.assertIn("runs-on: ubuntu-latest", contract_job)
        self.assertIn("fetch-depth: 0", contract_job)
        self.assertIn("persist-credentials: false", contract_job)
        self.assertNotIn("continue-on-error", contract_job)

    def test_authoritative_and_fallback_trigger_contracts(self) -> None:
        workflow = workflow_text()
        self.assertIn("name: CI — Required", workflow)
        self.assertIn(
            "types: [opened, synchronize, reopened, labeled, unlabeled]", workflow
        )
        self.assertNotIn("ready_for_review", workflow)
        self.assertIn("&& 'CI / Required'", workflow)
        self.assertIn("run: python3 scripts/ci/required_gate.py", workflow)
        required_job = workflow.split("\n  required:\n", 1)[1]
        self.assertIn("fetch-depth: 0", required_job)
        for authority in (
            "CI_BASE_SHA:",
            "CI_EVENT_NAME:",
            "CI_HEAD_SHA:",
            "CI_INPUT_MODE:",
            "CI_INPUT_PACKAGES:",
            "CI_INPUT_SHARDS:",
            "CI_INPUT_UI:",
            "CI_LABELS_JSON:",
        ):
            self.assertIn(authority, required_job)

        legacy = LEGACY_WORKFLOW_PATH.read_text(encoding="utf-8")
        trigger = legacy.split("\non:\n", 1)[1].split("\nconcurrency:\n", 1)[0]
        self.assertIn("workflow_dispatch:", trigger)
        self.assertNotIn("pull_request:", trigger)
        self.assertNotIn("push:", trigger)

    def test_compile_boundary_step_runs_once_in_app_job(self) -> None:
        workflow = workflow_text()
        command = "run: scripts/verify-wp-dev-01-compile-boundaries.sh"
        self.assertEqual(workflow.count(command), 1)
        app_job = workflow.split("\n  app-and-ui:\n", 1)[1].split(
            "\n  required:\n", 1
        )[0]
        self.assertEqual(app_job.count(command), 1)
        step = app_job.split(
            "      - name: Verify WP-DEV-01 non-Debug compile boundaries\n",
            1,
        )[1].split("\n      - name:", 1)[0]
        self.assertIn("id: compile-boundaries", step)
        self.assertIn("needs.plan.outputs.run_app_build == 'true'", step)
        self.assertNotIn("continue-on-error", step)
        self.assertLess(
            app_job.index("      - name: Set up exact iOS toolchain"),
            app_job.index(command),
        )

    def test_cache_status_provenance_is_exhaustive_in_every_lane(self) -> None:
        rows = (
            ("hit", "pull_request", "affected", "success", "true", "hit"),
            ("miss", "pull_request", "affected", "success", "false", "miss"),
            (
                "missing-output",
                "pull_request",
                "affected",
                "success",
                "",
                "unavailable",
            ),
            (
                "malformed-output",
                "pull_request",
                "affected",
                "success",
                "unknown",
                "unavailable",
            ),
            (
                "clean",
                "workflow_dispatch",
                "clean",
                "skipped",
                "false",
                "disabled-clean-mode",
            ),
            (
                "failure",
                "pull_request",
                "affected",
                "failure",
                "false",
                "restore-failed",
            ),
            (
                "cancelled",
                "pull_request",
                "affected",
                "cancelled",
                "false",
                "restore-cancelled",
            ),
            (
                "skipped",
                "pull_request",
                "affected",
                "skipped",
                "false",
                "not-run",
            ),
            (
                "unavailable",
                "pull_request",
                "affected",
                "",
                "unknown",
                "unavailable",
            ),
        )
        scripts = cache_classifier_scripts()
        workflow = workflow_text()
        self.assertEqual(
            workflow.count(
                "CACHE_HIT: ${{ steps.source-cache.outputs.cache-hit }}"
            ),
            2,
        )
        self.assertNotIn("outputs.cache-hit || 'false'", workflow)
        self.assertEqual(
            set(scripts),
            {"Summarize package shard", "Summarize app and UI validation"},
        )
        for step_name, script in scripts.items():
            for name, event, mode, outcome, hit, expected in rows:
                with self.subTest(step=step_name, row=name):
                    result = run_cache_classifier(
                        script,
                        event=event,
                        mode=mode,
                        outcome=outcome,
                        hit=hit,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip().splitlines()[-1], expected)

    def test_aggregate_accepts_successful_compile_boundary(self) -> None:
        result = run_aggregate(app=True, compile_boundary_result="success")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_aggregate_rejects_failed_compile_boundary_even_if_app_job_is_green(self) -> None:
        result = run_aggregate(app=True, compile_boundary_result="failure")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("compile-boundaries: expected success", result.stderr)

    def test_aggregate_accepts_unrun_boundary_for_docs_only_plan(self) -> None:
        docs = plan_payload(app=False)
        errors = required_gate.verify_required(
            json.dumps(docs),
            expected_results(docs, compile_boundary_result=""),
            ALL_PACKAGES,
            GRAPH,
            docs,
        )
        self.assertEqual(errors, [])

    def test_aggregate_rejects_risk_inconsistent_all_skipped_plan(self) -> None:
        forged = plan_payload(app=True)
        for field in (
            "run_contract_semantics",
            "run_lint",
            "run_app_build",
            "run_ui_tests",
            "run_full_packages",
            "high_risk",
        ):
            forged[field] = False
        forged["affected_packages"] = []
        forged["package_matrix"] = {"include": []}

        result = run_aggregate(
            app=True,
            compile_boundary_result="skipped",
            payload=forged,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("risk classification requires full validation", result.stderr)

        forged_paths = plan_payload(app=False)
        result = run_aggregate(
            app=True,
            compile_boundary_result="skipped",
            payload=forged_paths,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            "plan does not match independently recomputed authority", result.stderr
        )

    def test_aggregate_rejects_skipped_required_contract_job(self) -> None:
        result = run_aggregate(
            app=True,
            compile_boundary_result="success",
            contract_result="skipped",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("contract-semantics: expected success", result.stderr)

    def test_aggregate_rejects_failed_or_cancelled_contract_job(self) -> None:
        for observed in ("failure", "cancelled"):
            with self.subTest(observed=observed):
                result = run_aggregate(
                    app=True,
                    compile_boundary_result="success",
                    contract_result=observed,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(
                    f"contract-semantics: expected success, observed '{observed}'",
                    result.stderr,
                )

    def test_aggregate_rejects_missing_or_malformed_contract_proof(self) -> None:
        for proof in ("", "not-json", '{"operations":83}'):
            with self.subTest(proof=proof):
                result = run_aggregate(
                    app=True,
                    compile_boundary_result="success",
                    contract_proof=proof,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("contract-semantics:", result.stderr)

    def test_aggregate_rejects_unplanned_contract_execution(self) -> None:
        docs = plan_payload(app=False)
        results = expected_results(
            docs,
            compile_boundary_result="",
            contract_result="success",
            contract_proof=CONTRACT_PROOF,
        )
        errors = required_gate.verify_required(
            json.dumps(docs),
            results,
            ALL_PACKAGES,
            GRAPH,
            docs,
        )
        self.assertTrue(
            any("contract-semantics: expected skipped" in error for error in errors)
        )


def job_block(job_id: str, next_job_id: str) -> str:
    return workflow_text().split(f"\n  {job_id}:\n", 1)[1].split(
        f"\n  {next_job_id}:\n", 1
    )[0]


def step_block(job: str, step_name: str) -> str:
    marker = f"      - name: {step_name}\n"
    if job.count(marker) != 1:
        raise AssertionError(f"step {step_name!r} missing or duplicated")
    return job.split(marker, 1)[1].split("\n      - name:", 1)[0]


def string_table_script(job: str) -> str:
    step = step_block(job, "Verify English string tables in the app and extensions")
    body = step.split("        run: |\n", 1)[1]
    return textwrap.dedent(body)


def run_string_table_check(
    script: str, bundle_root: Path
) -> subprocess.CompletedProcess[str]:
    environment = os.environ.copy()
    environment["APP_BUNDLE"] = str(bundle_root)
    return subprocess.run(
        ["bash", "-c", script],
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=environment,
    )


STRING_TABLE_BUNDLES = (
    "",
    "PlugIns/ChapterflowWidgets.appex",
    "PlugIns/NotificationContent.appex",
    "PlugIns/ShareExtension.appex",
    "PlugIns/ActionExtension.appex",
)


def make_fake_app(root: Path, *, skip: str | None = None, empty: str | None = None) -> Path:
    app = root / "ChapterFlow.app"
    for bundle in STRING_TABLE_BUNDLES:
        if bundle == skip:
            continue
        table = app / bundle / "en.lproj/Localizable.strings"
        table.parent.mkdir(parents=True, exist_ok=True)
        table.write_bytes(b"" if bundle == empty else b"bplist00-fake-table")
    return app


class ReleaseGateTests(unittest.TestCase):
    def test_aggregate_rejects_failed_release_build_even_if_app_job_is_green(self) -> None:
        for observed in ("failure", "cancelled"):
            with self.subTest(observed=observed):
                result = run_aggregate(
                    app=True,
                    compile_boundary_result="success",
                    release_build_result=observed,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(
                    f"release-build: expected success, observed '{observed}'",
                    result.stderr,
                )
                # Everything else in the run was green.
                self.assertEqual(result.stderr.count("aggregate failure:"), 1)

    def test_aggregate_rejects_skipped_release_build_when_app_build_planned(self) -> None:
        selected = plan_payload(app=True)
        self.assertTrue(selected["run_app_build"])
        for observed in ("skipped", ""):
            with self.subTest(observed=observed):
                result = run_aggregate(
                    app=True,
                    compile_boundary_result="success",
                    release_build_result=observed,
                )
                self.assertNotEqual(result.returncode, 0)
                # The observed value is the job result the workflow passed in,
                # so this also fails if RELEASE_BUILD_RESULT stops being read.
                self.assertIn(
                    f"release-build: expected success, observed {observed!r}",
                    result.stderr,
                )

    def test_aggregate_accepts_skipped_release_build_when_app_build_unplanned(self) -> None:
        docs = plan_payload(app=False)
        self.assertFalse(docs["run_app_build"])
        errors = required_gate.verify_required(
            json.dumps(docs),
            expected_results(docs, compile_boundary_result="", release_build_result="skipped"),
            ALL_PACKAGES,
            GRAPH,
            docs,
        )
        self.assertEqual(errors, [])
        errors = required_gate.verify_required(
            json.dumps(docs),
            expected_results(docs, compile_boundary_result="", release_build_result="success"),
            ALL_PACKAGES,
            GRAPH,
            docs,
        )
        self.assertTrue(any("release-build: expected skipped" in error for error in errors))

    def test_full_scheduled_push_and_queue_plans_select_the_release_build(self) -> None:
        cases = [
            ("push", "affected"),
            ("schedule", "affected"),
            ("merge_group", "affected"),
            ("workflow_dispatch", "full"),
            ("workflow_dispatch", "benchmark"),
            ("workflow_dispatch", "clean"),
        ]
        for event, mode in cases:
            with self.subTest(event=event, mode=mode):
                selected = plan.create_plan(
                    root=ROOT,
                    graph=GRAPH,
                    changed_files=["docs/README.md"],
                    base_sha="a" * 40,
                    head_sha="b" * 40,
                    merge_base="a" * 40,
                    event=event,
                    mode=mode,
                    labels=[],
                    package_override=[],
                    ui_override="auto",
                    max_shards=2,
                )
                self.assertTrue(selected["run_app_build"])

    def test_scheduled_guards_are_required_exactly_on_schedule_and_full_dispatch(self) -> None:
        def selected(event: str, mode: str) -> dict[str, object]:
            return plan.create_plan(
                root=ROOT,
                graph=GRAPH,
                changed_files=["docs/README.md"],
                base_sha="a" * 40,
                head_sha="b" * 40,
                merge_base="a" * 40,
                event=event,
                mode=mode,
                labels=[],
                package_override=[],
                ui_override="auto",
                max_shards=2,
            )

        for event, mode, required in (
            ("schedule", "affected", True),
            ("workflow_dispatch", "full", True),
            ("workflow_dispatch", "benchmark", False),
            ("pull_request", "affected", False),
            ("merge_group", "affected", False),
            ("push", "affected", False),
        ):
            payload = selected(event, mode)
            self.assertEqual(required_gate.scheduled_guards_required(payload), required)
            wanted = "success" if required else "skipped"
            for observed in ("success", "failure", "cancelled", "skipped", ""):
                with self.subTest(event=event, mode=mode, observed=observed):
                    errors = required_gate.verify_required(
                        json.dumps(payload),
                        expected_results(
                            payload,
                            compile_boundary_result="success",
                            scheduled_guards_result=observed,
                        ),
                        ALL_PACKAGES,
                        GRAPH,
                        payload,
                    )
                    failed = any("scheduled-guards:" in error for error in errors)
                    self.assertEqual(failed, observed != wanted, errors)

    def test_nightly_device_jobs_create_the_placeholder_configuration(self) -> None:
        # Both jobs build the app. Without Secrets.xcconfig, xcodebuild stops with
        # "Unable to open base configuration reference file".
        workflow = (ROOT / ".github/workflows/nightly-device-lanes.yml").read_text(
            encoding="utf-8"
        )
        setups = workflow.split("uses: ./.github/actions/setup-ios-ci\n")[1:]
        self.assertEqual(len(setups), 2)
        for index, following in enumerate(setups):
            with self.subTest(setup=index):
                self.assertTrue(
                    following.startswith(
                        '        with:\n          create-placeholder-config: "true"\n'
                    )
                )

    def test_release_build_step_compiles_release_for_device(self) -> None:
        workflow = workflow_text()
        job = job_block("release-build", "scheduled-guards")
        header = job.split("\n    steps:\n", 1)[0]
        self.assertIn("name: Release Build", header)
        self.assertIn("needs: plan", header)
        self.assertIn(
            "    if: ${{ needs.plan.outputs.run_app_build == 'true' }}", header
        )
        self.assertIn("runs-on: macos-26", header)
        self.assertRegex(header, r"(?m)^    timeout-minutes: [0-9]+$")
        self.assertNotIn("secrets.", job)
        self.assertNotIn("continue-on-error", job)
        self.assertNotRegex(header, r"(?m)^    permissions:")
        self.assertIn('create-placeholder-config: "true"', job)

        build = step_block(job, "Build Release for a generic iOS device without signing")
        self.assertNotRegex(build, r"(?m)^        if:")
        for fragment in (
            "set -uo pipefail",
            "xcodebuild build",
            "-project ChapterFlow.xcodeproj",
            "-scheme ChapterFlow",
            "-configuration Release",
            "-destination 'generic/platform=iOS'",
            'CODE_SIGN_IDENTITY=""',
            "CODE_SIGNING_REQUIRED=NO",
            "CODE_SIGNING_ALLOWED=NO",
            "-skipPackagePluginValidation",
            "-skipMacroValidation",
            'outcome="${PIPESTATUS[0]}"',
            'exit "$outcome"',
        ):
            self.assertIn(fragment, build)
        self.assertNotIn("generic/platform=iOS Simulator", build)

        upload = step_block(job, "Upload Release build diagnostics on failure")
        self.assertIn("        if: ${{ failure() || cancelled() }}", upload)
        self.assertIn("xcodebuild-release.log", upload)
        self.assertIn("if-no-files-found: error", upload)

        required_job = workflow.split("\n  required:\n", 1)[1]
        self.assertIn("release-build", required_job.split("\n    steps:\n", 1)[0])
        self.assertIn(
            "RELEASE_BUILD_RESULT: ${{ needs.release-build.result }}", required_job
        )
        self.assertEqual(
            required_gate.RESULT_ENVIRONMENTS["release-build"], "RELEASE_BUILD_RESULT"
        )

    def test_release_job_asserts_string_tables_in_app_and_extensions(self) -> None:
        job = job_block("release-build", "scheduled-guards")
        step = step_block(job, "Verify English string tables in the app and extensions")
        self.assertNotRegex(step, r"(?m)^        if:")
        self.assertIn(
            "APP_BUNDLE: ${{ runner.temp }}/ReleaseDerivedData/Build/Products/"
            "Release-iphoneos/ChapterFlow.app",
            step,
        )
        # The check runs after the build it inspects, in the same job.
        self.assertLess(
            job.index("      - name: Build Release for a generic iOS device without signing"),
            job.index("      - name: Verify English string tables in the app and extensions"),
        )
        script = string_table_script(job)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            complete = run_string_table_check(script, make_fake_app(root / "complete"))
            self.assertEqual(complete.returncode, 0, complete.stdout + complete.stderr)
            self.assertIn("All 5 bundles", complete.stdout)
            for bundle in STRING_TABLE_BUNDLES:
                label = bundle or "ChapterFlow.app"
                for mode in ("missing", "empty"):
                    with self.subTest(bundle=label, mode=mode):
                        app = make_fake_app(
                            root / f"{mode}-{label.replace('/', '-')}",
                            skip=bundle if mode == "missing" else None,
                            empty=bundle if mode == "empty" else None,
                        )
                        result = run_string_table_check(script, app)
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(
                            "missing or empty English string table", result.stdout
                        )
                        self.assertIn(
                            str(app / bundle / "en.lproj/Localizable.strings"),
                            result.stdout,
                        )
            # NotificationService owns no catalog; its absence is not a failure.
            self.assertNotIn("NotificationService", script)


    def test_release_job_runs_the_storekit_guard_in_both_modes(self) -> None:
        # V2-20: scripts/storekit-config-guard.sh runs after the Release build,
        # once with no arguments (the static check) and once on the built
        # Release-iphoneos ChapterFlow.app (bundle mode).
        job = job_block("release-build", "scheduled-guards")
        static_name = "Check StoreKit configuration placement"
        bundle_name = "Check the Release app bundle ships no StoreKit configuration"
        build_index = job.index(
            "      - name: Build Release for a generic iOS device without signing"
        )
        for name in (static_name, bundle_name):
            self.assertLess(build_index, job.index(f"      - name: {name}\n"))
        self.assertLess(
            job.index(f"      - name: {static_name}\n"),
            job.index(f"      - name: {bundle_name}\n"),
        )

        static = step_block(job, static_name)
        self.assertNotRegex(static, r"(?m)^        if:")
        self.assertNotIn("continue-on-error", static)
        self.assertRegex(static, r"(?m)^          scripts/storekit-config-guard\.sh$")

        bundle = step_block(job, bundle_name)
        self.assertNotRegex(bundle, r"(?m)^        if:")
        self.assertNotIn("continue-on-error", bundle)
        self.assertIn(
            "APP_BUNDLE: ${{ runner.temp }}/ReleaseDerivedData/Build/Products/"
            "Release-iphoneos/ChapterFlow.app",
            bundle,
        )
        self.assertRegex(
            bundle, r'(?m)^          scripts/storekit-config-guard\.sh "\$APP_BUNDLE"$'
        )

        # The bundle step refuses an unbuilt (empty) bundle and passes a built one.
        script = textwrap.dedent(bundle.split("        run: |\n", 1)[1])
        with tempfile.TemporaryDirectory() as directory:
            empty = Path(directory) / "empty" / "ChapterFlow.app"
            empty.mkdir(parents=True)
            built = Path(directory) / "built" / "ChapterFlow.app"
            built.mkdir(parents=True)
            import plistlib

            with (built / "Info.plist").open("wb") as stream:
                plistlib.dump({"CFBundleExecutable": "ChapterFlow"}, stream, fmt=plistlib.FMT_BINARY)
            (built / "ChapterFlow").write_bytes(b"synthetic executable")
            for app, passes in ((empty, False), (built, True)):
                with self.subTest(app=app.parent.name):
                    environment = os.environ.copy()
                    environment["APP_BUNDLE"] = str(app)
                    result = subprocess.run(
                        ["bash", "-c", script],
                        cwd=ROOT,
                        check=False,
                        text=True,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT,
                        env=environment,
                        timeout=120,
                    )
                    self.assertEqual(result.returncode == 0, passes, result.stdout)

        summary = step_block(job, "Summarize Release build")
        self.assertIn("STOREKIT_STATIC_OUTCOME: ${{ steps.storekit-static.outcome }}", summary)
        self.assertIn("STOREKIT_BUNDLE_OUTCOME: ${{ steps.storekit-bundle.outcome }}", summary)

    def test_release_job_runs_the_app_intents_metadata_guard(self) -> None:
        # W4-WIDGETS-INTENTS: scripts/verify-app-intents-metadata.sh runs on the
        # Release-iphoneos products the build step wrote, after the StoreKit
        # bundle guard, and fails on a products directory with no app in it.
        job = job_block("release-build", "scheduled-guards")
        name = "Check the Release App Intents metadata"
        self.assertLess(
            job.index("      - name: Check the Release app bundle ships no StoreKit configuration\n"),
            job.index(f"      - name: {name}\n"),
        )
        step = step_block(job, name)
        self.assertNotRegex(step, r"(?m)^        if:")
        self.assertNotIn("continue-on-error", step)
        self.assertIn(
            "PRODUCTS_DIR: ${{ runner.temp }}/ReleaseDerivedData/Build/Products/Release-iphoneos",
            step,
        )
        self.assertRegex(
            step, r'(?m)^          scripts/verify-app-intents-metadata\.sh "\$PRODUCTS_DIR"$'
        )
        script = textwrap.dedent(step.split("        run: |\n", 1)[1])
        with tempfile.TemporaryDirectory() as directory:
            environment = os.environ.copy()
            environment["PRODUCTS_DIR"] = directory
            result = subprocess.run(
                ["bash", "-c", script],
                cwd=ROOT,
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                env=environment,
                timeout=120,
            )
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn("nothing was checked", result.stdout)
        summary = step_block(job, "Summarize Release build")
        self.assertIn(
            "APP_INTENTS_METADATA_OUTCOME: ${{ steps.app-intents-metadata.outcome }}", summary
        )



LIVE_SMOKE_WORKFLOW_PATH = ROOT / ".github/workflows/live-smoke.yml"
LIVE_SMOKE_SCRIPT_PATH = ROOT / "scripts/ci/live_smoke.sh"
def release_shared_secrets() -> tuple[str, ...]:
    release = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    return tuple(sorted(set(re.findall(r"secrets\.(CF_(?:API_BASE_URL|COGNITO_\w+|SK_\w+))\b", release))))



class LiveSmokeWorkflowTests(unittest.TestCase):
    def test_live_smoke_and_release_read_one_secret_set(self) -> None:
        source = LIVE_SMOKE_WORKFLOW_PATH.read_text(encoding="utf-8")
        reads = set(re.findall(r"secrets\.(\w+)", source))
        self.assertEqual(reads, set(release_shared_secrets()))
        self.assertTrue(reads)

    def test_package_shards_build_before_the_test_bound(self) -> None:
        job = job_block("package-tests", "app-and-ui")
        shard = step_block(job, "Run requested package shard")
        self.assertIn('python3 scripts/ci/run_package_shard.py "${args[@]}"', shard)
        self.assertIn("--budget-seconds 2700", shard)
        self.assertNotIn("swift test", shard)

    def test_lane_comments_claim_only_what_is_enforced(self) -> None:
        workflow = workflow_text()
        self.assertIn("source-prescan checks run over the checkout", workflow)
        self.assertIn("checks the shortcut count and provider name", workflow)
        self.assertNotIn("three source ratchets", workflow)
        self.assertNotIn("lists exactly the three App Shortcuts", workflow)

    def test_contract_drift_summary_states_only_committed_counts(self) -> None:
        # Every count the Contract Drift summary prints is recomputed from the
        # committed manifest and bundle, so a stale literal fails here
        # (W8-CONTRACT-REPIN invariant 14).
        source = (ROOT / ".github/workflows/contract-drift.yml").read_text(encoding="utf-8")
        summary = source.split("\n      - name: Contract summary\n", 1)[1]
        manifest = json.loads(
            (ROOT / "contracts/native-ios/v1/ios-source-inventory-manifest.json").read_text(encoding="utf-8")
        )
        bundle = json.loads(
            (ROOT / "contracts/native-ios/v1/contract-bundle.json").read_text(encoding="utf-8")
        )
        inventory = bundle["inventory"]
        self.assertEqual(
            (inventory["uniqueOperationCount"], inventory["nativeProducerCount"], inventory["matrixRowCount"]),
            (manifest["operationKeyCount"], manifest["producerVariantCount"], manifest["matrixRowCount"]),
        )
        operations = bundle["operations"]
        coverage = {
            kind: sum(1 for operation in operations if operation["coverage"] == kind)
            for kind in ("full", "partial", "blocked")
        }
        self.assertEqual(sum(coverage.values()), len(operations))
        evidence = inventory["iosSourceEvidence"]
        authority = bundle["authorityProofSummary"]
        producers = manifest["producerVariantCount"]
        expected = [
            f'echo "- Expected inventory: {manifest["operationKeyCount"]} operations / '
            f'{producers} native producers / {manifest["matrixRowCount"]} matrix rows"',
            f'echo "- Coverage: {coverage["full"]} full / {coverage["partial"]} partial / '
            f'{coverage["blocked"]} blocked"',
            f'echo "- Native proof: request factories {evidence["exactFactoryTestedProducerCount"]}/{producers}; '
            f'success consumers {evidence["bundleSuccessDecoderTestedOperationCount"]}/'
            f'{len(operations) - coverage["blocked"]}"',
            f'echo "- Authority proof: {authority["structuralFixtureVerifiedOperationCount"]} structural fixtures; '
            f'{authority["productionConsumerVerifiedOperationCount"]} production consumers; '
            f'{authority["blockedOrUnprovenOperationCount"]} blocked/unproven"',
        ]
        echoed = [
            line.strip() for line in summary.splitlines()
            if line.strip().startswith('echo "- ') and re.search(r"[0-9]", line)
        ]
        self.assertEqual(sorted(echoed), sorted(expected))

    def test_agents_md_forbids_cookie_auth_and_names_cf_device(self) -> None:
        section = (ROOT / "AGENTS.md").read_text().split("## 10.", 1)[1].split("## 11.", 1)[0]
        self.assertIn("Browser cookies are forbidden for authentication", section)
        self.assertIn("`cf_device` anti-abuse cookie", section)
        self.assertNotIn("Never use browser cookies.", section)

    def test_live_smoke_workflow_is_dispatch_only_not_required_and_fails_without_secrets(self) -> None:
        # NL-runtime-probe-05: the real-API smoke runs on manual dispatch only,
        # is never part of "CI — Required", and fails (never skips) when a
        # secret is missing.
        import re

        source = LIVE_SMOKE_WORKFLOW_PATH.read_text(encoding="utf-8")
        trigger = source.split("\non:\n", 1)[1].split("\npermissions:\n", 1)[0]
        self.assertEqual(
            [line for line in trigger.splitlines() if line.strip() and not line.startswith("    ")],
            ["  workflow_dispatch:"],
        )
        for event in ("pull_request", "push:", "merge_group", "schedule", "workflow_call", "workflow_run"):
            self.assertNotIn(event, trigger)
        permissions = source.split("\npermissions:\n", 1)[1].split("\n\n", 1)[0]
        self.assertEqual(permissions.strip(), "contents: read")
        self.assertNotRegex(source, r"(?m)^\s+[a-z-]+: write$")
        for line in source.splitlines():
            if line.strip().startswith("uses:") or line.strip().startswith("- uses:"):
                reference = line.split("uses:", 1)[1].split("#", 1)[0].strip()
                if not reference.startswith("./"):
                    self.assertRegex(reference, r"@[0-9a-f]{40}$", line)
        self.assertNotIn("continue-on-error", source)

        # The job's timeout is above the script's own whole-run bound.
        bound = int(re.search(r"CF_LIVE_SMOKE_BOUND_SECONDS:-([0-9]+)", LIVE_SMOKE_SCRIPT_PATH.read_text(encoding="utf-8")).group(1))
        timeouts = [int(value) for value in re.findall(r"(?m)^    timeout-minutes: ([0-9]+)$", source)]
        self.assertEqual(len(timeouts), 1, timeouts)
        self.assertGreater(timeouts[0] * 60, bound)

        # Not a required check: nothing in CI — Required knows the job or the script.
        required = workflow_text()
        self.assertNotIn("live-smoke", required)
        self.assertNotIn("live_smoke", required)
        gate = (ROOT / "scripts/ci/required_gate.py").read_text(encoding="utf-8")
        self.assertNotIn("live", gate.lower().replace("deliver", ""))
        for other in sorted((ROOT / ".github/workflows").glob("*.yml")):
            if other != LIVE_SMOKE_WORKFLOW_PATH:
                self.assertNotIn("live-smoke", other.read_text(encoding="utf-8"), other.name)

        job = source.split("\njobs:\n", 1)[1]
        steps = job.split("\n      - name: ")
        def step(name: str) -> str:
            matches = [block for block in steps if block.startswith(name + "\n")]
            self.assertEqual(len(matches), 1, name)
            return matches[0]

        config_step = step("Write the production configuration from repository secrets")
        self.assertNotRegex(config_step, r"(?m)^        if:")
        for name in release_shared_secrets():
            self.assertIn(f"{name}: ${{{{ secrets.{name} }}}}", config_step)
        smoke_step = step("Run the live smoke")
        self.assertNotRegex(smoke_step, r"(?m)^        if:")
        self.assertRegex(smoke_step, r'(?m)^        run: scripts/ci/live_smoke\.sh "\$LIVE_SMOKE_CONFIG"$')
        delete_step = step("Delete the production configuration")
        self.assertIn("if: ${{ always() }}", delete_step)
        self.assertIn('rm -f "$LIVE_SMOKE_CONFIG"', delete_step)
        upload_step = step("Upload the smoke summary")
        self.assertIn("if: ${{ failure() || cancelled() }}", upload_step)
        self.assertRegex(upload_step, r"(?m)^          path: \$\{\{ runner\.temp \}\}/live-smoke/\*/summary\.json$")
        self.assertIn(
            "${{ runner.temp }}/live-smoke-config/Secrets.production.xcconfig", config_step
        )

        # Run the configuration step as the runner would: every missing secret is
        # named and the step fails; with all of them it writes the xcconfig.
        script = textwrap.dedent(config_step.split("        run: |\n", 1)[1])
        values = {
            "API_BASE_URL": "https://app.chapterflow.ca/app/api",
            "COGNITO_REGION": "us-east-1",
            "COGNITO_USER_POOL_ID": "us-east-1_Ab12Cd34E",
            "COGNITO_CLIENT_ID": "1a2b3c4d5e6f7g8h9i0j1k2l3m",
            "COGNITO_DOMAIN": "auth.chapterflow.ca",
            "SK_MONTHLY_PRODUCT_ID": "com.chapterflow.pro.monthly",
            "SK_ANNUAL_PRODUCT_ID": "com.chapterflow.pro.annual",
        }
        values = {f"CF_{key}": value for key, value in values.items()}
        secrets = release_shared_secrets()
        self.assertEqual(sorted(values), list(secrets))
        cases = {"no secret": [], "one missing": [n for n in secrets if n != "CF_COGNITO_CLIENT_ID"], "all": list(secrets)}
        for label, present in cases.items():
            with self.subTest(label), tempfile.TemporaryDirectory() as directory:
                config = Path(directory) / "live-smoke-config" / "Secrets.production.xcconfig"
                environment = {key: value for key, value in os.environ.items() if key not in secrets}
                environment["LIVE_SMOKE_CONFIG"] = str(config)
                for name in present:
                    environment[name] = values[name]
                result = subprocess.run(
                    ["bash", "-c", script], cwd=ROOT, check=False, text=True,
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=environment, timeout=60,
                )
                missing = [name for name in secrets if name not in present]
                for value in values.values():
                    if value not in ("us-east-1",):
                        self.assertNotIn(value, result.stdout)
                if missing:
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertIn("::error::", result.stdout)
                    self.assertEqual(set(re.findall(r"\bCF_[A-Z_]+\b", result.stdout)), set(missing))
                    self.assertFalse(config.exists())
                else:
                    self.assertEqual(result.returncode, 0, result.stdout)
                    written = config.read_text(encoding="utf-8")
                    self.assertIn("API_BASE_URL = https:/$()/app.chapterflow.ca/app/api\n", written)
                    self.assertIn("SK_ANNUAL_UPFRONT_PRODUCT_ID =\n", written)
                    self.assertEqual(config.stat().st_mode & 0o077, 0)
                    # What the job writes passes the script's own refusal check.
                    check = subprocess.run(
                        ["bash", "-c", 'sed -n "/^check_configuration() {/,/^}/p" "$0" > "$1.fn"; source "$1.fn"; REQUIRED_API_BASE_URL=https://app.chapterflow.ca/app/api check_configuration "$1"',
                         str(LIVE_SMOKE_SCRIPT_PATH), str(config)],
                        check=False, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60,
                    )
                    self.assertEqual(check.returncode, 0, check.stdout)


if __name__ == "__main__":
    unittest.main()
