#!/usr/bin/env python3

from __future__ import annotations

import ast
import copy
import json
import statistics
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))

import plan  # noqa: E402
import generate_package_graph  # noqa: E402
import required_gate  # noqa: E402


VALIDATION_STEP_CONDITIONS = {
    "Verify current-worktree native contract semantics": None,
    "SwiftLint strict": None,
    "Run requested package shard": None,
    "Verify WP-DEV-01 non-Debug compile boundaries": (
        "${{ needs.plan.outputs.run_app_build == 'true' }}"
    ),
    "Verify semantic local-package graph": None,
    "Resolve application dependencies": None,
    "Boot newest available iPhone simulator": (
        "${{ needs.plan.outputs.run_ui_tests == 'true' }}"
    ),
    "Build app for deterministic UI testing": (
        "${{ needs.plan.outputs.run_ui_tests == 'true' }}"
    ),
    "Run UI tests without rebuilding": (
        "${{ needs.plan.outputs.run_ui_tests == 'true' }}"
    ),
    "Build unsigned simulator app": (
        "${{ needs.plan.outputs.run_ui_tests != 'true' && "
        "needs.plan.outputs.run_app_build == 'true' }}"
    ),
}


def invalid_validation_step_conditions(source: str) -> list[str]:
    failures: list[str] = []
    for name, expected in VALIDATION_STEP_CONDITIONS.items():
        marker = f"      - name: {name}\n"
        if source.count(marker) != 1:
            failures.append(f"{name}: missing or duplicated")
            continue
        block = source.split(marker, 1)[1].split("\n      - name:", 1)[0]
        conditions = [
            line.removeprefix("        if:").strip()
            for line in block.splitlines()
            if line.startswith("        if:")
        ]
        wanted = [] if expected is None else [expected]
        if conditions != wanted:
            failures.append(f"{name}: expected if={wanted!r}, observed {conditions!r}")
    return failures


def _string_constants(node: ast.AST) -> list[str] | None:
    """The string literals of a set/tuple/list literal, or None."""
    if not isinstance(node, (ast.Set, ast.Tuple, ast.List)):
        return None
    values = [
        element.value
        for element in node.elts
        if isinstance(element, ast.Constant) and isinstance(element.value, str)
    ]
    return values if len(values) == len(node.elts) else None


def emitted_reason_literals(source_path: Path) -> tuple[set[str], list[str]]:
    """Enumerate every reason code plan.py can put into a plan.

    Emission sites: `_add_reason(reasons, <expr>)` calls, and the
    `"reason_codes": reasons or [<fallback>]` entry. `<expr>` may be a string
    literal, an f-string over one name guarded by `if <name> in {...}`, or a
    name assigned from a module function (its returned string literals). Any
    other form is reported as unresolved so the test fails closed.
    """
    tree = ast.parse(source_path.read_text(encoding="utf-8"))
    parents: dict[ast.AST, ast.AST] = {}
    for parent in ast.walk(tree):
        for child in ast.iter_child_nodes(parent):
            parents[child] = parent
    functions = {
        node.name: node for node in tree.body if isinstance(node, ast.FunctionDef)
    }

    def enclosing(node: ast.AST, kind: type) -> list[ast.AST]:
        found = []
        while node in parents:
            node = parents[node]
            if isinstance(node, kind):
                found.append(node)
        return found

    emitted: set[str] = set()
    unresolved: list[str] = []

    def returned_literals(function: ast.FunctionDef) -> set[str]:
        literals: set[str] = set()
        for node in ast.walk(function):
            if not isinstance(node, ast.Return):
                continue
            value = node.value
            if isinstance(value, ast.Constant) and isinstance(value.value, str):
                literals.add(value.value)
            elif value is not None and not (
                isinstance(value, ast.Constant) and value.value is None
            ):
                unresolved.append(f"line {node.lineno}: {ast.unparse(node)}")
        return literals

    for node in ast.walk(tree):
        if (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and isinstance(node.func.value, ast.Name)
            and node.func.value.id == "reasons"
            and node.func.attr in {"add", "append", "extend", "insert", "update"}
            and not any(
                function.name == "_add_reason"
                for function in enclosing(node, ast.FunctionDef)
            )
        ):
            # Every emission must go through _add_reason (deduplicating) so
            # the enumeration below stays complete.
            unresolved.append(f"line {node.lineno}: {ast.unparse(node)}")
        elif (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Name)
            and node.func.id == "_add_reason"
        ):
            if len(node.args) != 2:
                unresolved.append(f"line {node.lineno}: {ast.unparse(node)}")
                continue
            argument = node.args[1]
            if isinstance(argument, ast.Constant) and isinstance(argument.value, str):
                emitted.add(argument.value)
                continue
            if isinstance(argument, ast.JoinedStr):
                names = [
                    part.value.id
                    for part in argument.values
                    if isinstance(part, ast.FormattedValue)
                    and isinstance(part.value, ast.Name)
                ]
                fields = [
                    part for part in argument.values if isinstance(part, ast.FormattedValue)
                ]
                domain = None
                if len(names) == 1 == len(fields):
                    for guard in enclosing(node, ast.If):
                        test = guard.test
                        if (
                            isinstance(test, ast.Compare)
                            and isinstance(test.left, ast.Name)
                            and test.left.id == names[0]
                            and len(test.ops) == 1
                            and isinstance(test.ops[0], ast.In)
                        ):
                            domain = _string_constants(test.comparators[0])
                            break
                if domain:
                    for value in domain:
                        emitted.add(
                            "".join(
                                value if isinstance(part, ast.FormattedValue) else part.value
                                for part in argument.values
                            )
                        )
                    continue
            if isinstance(argument, ast.Name):
                owner = enclosing(node, ast.FunctionDef)
                sources = [
                    assignment.value.func.id
                    for assignment in (ast.walk(owner[0]) if owner else [])
                    if isinstance(assignment, ast.Assign)
                    and any(
                        isinstance(target, ast.Name) and target.id == argument.id
                        for target in assignment.targets
                    )
                    and isinstance(assignment.value, ast.Call)
                    and isinstance(assignment.value.func, ast.Name)
                    and assignment.value.func.id in functions
                ]
                literals = set().union(
                    *(returned_literals(functions[name]) for name in sources)
                ) if sources else set()
                if literals:
                    emitted.update(literals)
                    continue
            unresolved.append(f"line {node.lineno}: {ast.unparse(node)}")
        elif isinstance(node, ast.Dict):
            for key, value in zip(node.keys, node.values):
                if not (isinstance(key, ast.Constant) and key.value == "reason_codes"):
                    continue
                fallbacks = (
                    value.values[1:]
                    if isinstance(value, ast.BoolOp) and isinstance(value.op, ast.Or)
                    else []
                )
                for fallback in fallbacks:
                    literals = _string_constants(fallback)
                    if literals is None:
                        unresolved.append(f"line {value.lineno}: {ast.unparse(value)}")
                    else:
                        emitted.update(literals)
    return emitted, unresolved


class CIPlanTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.graph = plan.load_graph(ROOT)
        plan.verify_graph(ROOT, cls.graph)
        cls.all_packages = plan.testable_packages(ROOT, cls.graph)

    def make_plan(
        self,
        paths: list[str],
        *,
        event: str = "pull_request",
        mode: str = "affected",
        labels: list[str] | None = None,
        packages: list[str] | None = None,
        ui: str = "auto",
        diff_failed: bool = False,
    ) -> dict[str, object]:
        return plan.create_plan(
            root=ROOT,
            graph=self.graph,
            changed_files=paths,
            base_sha="a" * 40,
            head_sha="b" * 40,
            merge_base="a" * 40,
            event=event,
            mode=mode,
            labels=labels or [],
            package_override=packages or [],
            ui_override=ui,
            max_shards=2,
            diff_failed=diff_failed,
        )

    def assert_full(self, result: dict[str, object]) -> None:
        self.assertTrue(result["run_full_packages"])
        self.assertTrue(result["run_contract_semantics"])
        self.assertTrue(result["run_app_build"])
        self.assertTrue(result["run_ui_tests"])
        self.assertTrue(result["run_lint"])
        self.assertEqual(set(result["affected_packages"]), set(self.all_packages))

    def test_supported_event_path_matrix(self) -> None:
        full = {
            "docs_only": False,
            "run_contract_semantics": True,
            "run_lint": True,
            "run_app_build": True,
            "run_ui_tests": True,
            "run_full_packages": True,
            "high_risk": True,
        }
        rows = (
            {
                "name": "pull-request-docs-safe-skip",
                "paths": ["docs/README.md"],
                "expected": {
                    "docs_only": True,
                    "run_contract_semantics": False,
                    "run_lint": False,
                    "run_app_build": False,
                    "run_ui_tests": False,
                    "run_full_packages": False,
                    "high_risk": False,
                },
                "affected": set(),
                "reasons": {"docs_only"},
            },
            {
                "name": "feature-logic",
                "paths": ["Packages/AIFeature/Sources/AIFeature/Audio/AudioPlayer.swift"],
                "expected": {
                    "docs_only": False,
                    "run_contract_semantics": True,
                    "run_lint": True,
                    "run_app_build": True,
                    "run_ui_tests": False,
                    "run_full_packages": False,
                    "high_risk": False,
                },
                # DesignSystem joins by localization-guard selection (see
                # test_swift_ui_change_selects_the_localization_guard).
                "affected": {"AIFeature", "AppFeature", "DesignSystem", "LibraryFeature"},
                "reasons": {"package_impact", "contract_semantics"},
            },
            {
                "name": "ui-route",
                "paths": [
                    "Packages/LibraryFeature/Sources/LibraryFeature/Routes/LibraryRoute.swift"
                ],
                "expected": {
                    "docs_only": False,
                    "run_contract_semantics": True,
                    "run_lint": True,
                    "run_app_build": True,
                    "run_ui_tests": True,
                    "run_full_packages": False,
                    "high_risk": False,
                },
                # DesignSystem joins by localization-guard selection.
                "affected": {"AppFeature", "DesignSystem", "LibraryFeature"},
                "reasons": {"package_impact", "ui_risk", "contract_semantics"},
            },
            {
                "name": "shared-foundation",
                "paths": ["Packages/CoreKit/Sources/CoreKit/Clock.swift"],
                "expected": full,
                "affected": "all",
                "reasons": {"foundation_or_shared_package", "contract_semantics"},
            },
            {
                "name": "contract-policy",
                "paths": ["contracts/native-ios/v1/incremental-drift-policy.json"],
                "expected": full,
                "affected": "all",
                "reasons": {
                    "contract_semantics_policy_or_verifier",
                    "contract_semantics",
                },
            },
            {
                "name": "workflow",
                "paths": [".github/workflows/pr-v2.yml"],
                "expected": full,
                "affected": "all",
                "reasons": {"workflow_or_ci_change", "contract_semantics"},
            },
            {
                "name": "planner-test",
                "paths": ["scripts/tests/test_ci_checks.py"],
                "expected": full,
                "affected": "all",
                "reasons": {"ci_planner_test_change", "contract_semantics"},
            },
            {
                "name": "unknown",
                "paths": ["Unclassified/thing.data"],
                "expected": full,
                "affected": "all",
                "reasons": {"unknown_path", "contract_semantics"},
            },
            {
                "name": "rename-docs-to-workflow",
                "paths": ["docs/old.md", ".github/workflows/new.yml"],
                "expected": full,
                "affected": "all",
                "reasons": {"workflow_or_ci_change", "contract_semantics"},
            },
            {
                "name": "main",
                "paths": ["docs/README.md"],
                "event": "push",
                "expected": full,
                "affected": "all",
                "reasons": {"push_main", "contract_semantics"},
            },
            {
                "name": "merge-queue",
                "paths": ["docs/README.md"],
                "event": "merge_group",
                "expected": full,
                "affected": "all",
                "reasons": {"merge_queue_full", "contract_semantics"},
            },
            {
                "name": "schedule",
                "paths": ["docs/README.md"],
                "event": "schedule",
                "expected": full,
                "affected": "all",
                "reasons": {"scheduled_full", "contract_semantics"},
            },
            {
                "name": "manual-clean",
                "paths": ["docs/README.md"],
                "event": "workflow_dispatch",
                "mode": "clean",
                "expected": full,
                "affected": "all",
                "reasons": {"mode_clean", "contract_semantics"},
            },
            {
                "name": "full-label",
                "paths": ["docs/README.md"],
                "labels": ["ci-full"],
                "expected": full,
                "affected": "all",
                "reasons": {"ci_full_label", "contract_semantics"},
            },
            {
                "name": "manual-ui-on-docs",
                "paths": ["docs/README.md"],
                "event": "workflow_dispatch",
                "ui": "on",
                "expected": {
                    "docs_only": False,
                    "run_contract_semantics": False,
                    "run_lint": False,
                    "run_app_build": True,
                    "run_ui_tests": True,
                    "run_full_packages": False,
                    "high_risk": False,
                },
                "affected": set(),
                "reasons": {"manual_ui_on"},
            },
        )

        self.assertEqual(
            set(plan.SUPPORTED_EVENTS),
            {"pull_request", "push", "merge_group", "schedule", "workflow_dispatch"},
        )
        for row in rows:
            with self.subTest(row=row["name"]):
                result = self.make_plan(
                    row["paths"],
                    event=row.get("event", "pull_request"),
                    mode=row.get("mode", "affected"),
                    labels=row.get("labels", []),
                    ui=row.get("ui", "auto"),
                )
                for field, expected in row["expected"].items():
                    self.assertEqual(result[field], expected, field)
                expected_affected = (
                    set(self.all_packages)
                    if row["affected"] == "all"
                    else row["affected"]
                )
                self.assertEqual(set(result["affected_packages"]), expected_affected)
                self.assertTrue(row["reasons"].issubset(result["reason_codes"]))
                if "unknown_path" not in row["reasons"]:
                    self.assertNotIn("unknown_path", result["reason_codes"])

        for event in ("pull_request_target", "workflow_run", "issue_comment", "unknown"):
            with self.subTest(unsupported_event=event):
                with self.assertRaises(plan.PlanError):
                    self.make_plan(["docs/README.md"], event=event)
        with self.assertRaises(plan.PlanError):
            self.make_plan(["docs/README.md"], mode="fast")
        with self.assertRaises(plan.PlanError):
            self.make_plan(["docs/README.md"], ui="maybe")
        for path in (
            ".",
            " docs/README.md",
            "docs/README.md ",
            "docs\\README.md",
            "docs//README.md",
            "docs/./README.md",
            "docs/../README.md",
            "/docs/README.md",
            "docs/README.md\n",
        ):
            with self.subTest(noncanonical_path=repr(path)):
                with self.assertRaises(plan.PlanError):
                    self.make_plan([path])

    def test_required_failure_and_skip_provenance(self) -> None:
        def expected_results(result: dict[str, object]) -> dict[str, str]:
            contract_required = bool(result["run_contract_semantics"])
            app_required = bool(result["run_app_build"] or result["run_ui_tests"])
            return {
                "plan": "success",
                "contract-semantics": "success" if contract_required else "skipped",
                "contract-proof": (
                    json.dumps(required_gate.EXPECTED_CONTRACT_PROOF, sort_keys=True)
                    if contract_required
                    else ""
                ),
                "lint": "success" if result["run_lint"] else "skipped",
                "package-tests": "success" if result["affected_packages"] else "skipped",
                "app-and-ui": "success" if app_required else "skipped",
                "compile-boundaries": "success" if result["run_app_build"] else "skipped",
                "release-build": "success" if result["run_app_build"] else "skipped",
                "scheduled-guards": (
                    "success"
                    if required_gate.scheduled_guards_required(result)
                    else "skipped"
                ),
            }

        docs = self.make_plan(["docs/README.md"])
        full = self.make_plan([".github/workflows/pr-v2.yml"])
        for result in (docs, full):
            with self.subTest(valid=result["reason_codes"]):
                errors = required_gate.verify_required(
                    json.dumps(result),
                    expected_results(result),
                    self.all_packages,
                    self.graph,
                    result,
                )
                self.assertEqual(errors, [])

        for outcome in ("failure", "cancelled", "skipped", ""):
            with self.subTest(plan_outcome=outcome):
                results = expected_results(full)
                results["plan"] = outcome
                self.assertTrue(
                    required_gate.verify_required(
                        json.dumps(full), results, self.all_packages, self.graph, full
                    )
                )

        planned_jobs = (
            "contract-semantics",
            "lint",
            "package-tests",
            "app-and-ui",
            "compile-boundaries",
            "release-build",
        )
        for job in planned_jobs:
            for outcome in ("failure", "cancelled", "skipped", ""):
                with self.subTest(planned_job=job, outcome=outcome):
                    results = expected_results(full)
                    results[job] = outcome
                    self.assertTrue(
                        required_gate.verify_required(
                            json.dumps(full), results, self.all_packages, self.graph, full
                        )
                    )

        for job in (
            "contract-semantics",
            "lint",
            "package-tests",
            "app-and-ui",
            "release-build",
            "scheduled-guards",
        ):
            with self.subTest(unplanned_job=job):
                results = expected_results(docs)
                results[job] = "success"
                self.assertTrue(
                    required_gate.verify_required(
                        json.dumps(docs), results, self.all_packages, self.graph, docs
                    )
                )

        malformed_full = copy.deepcopy(full)
        malformed_full["run_contract_semantics"] = False
        self.assertTrue(
            required_gate.verify_required(
                json.dumps(malformed_full),
                expected_results(full),
                self.all_packages,
                self.graph,
                full,
            )
        )
        for payload in ("", "null", "[]", "{not-json"):
            with self.subTest(malformed_plan=payload):
                self.assertTrue(
                    required_gate.verify_required(
                        payload,
                        expected_results(full),
                        self.all_packages,
                        self.graph,
                        full,
                    )
                )

        forged_workflow_plan = copy.deepcopy(full)
        for field in (
            "run_contract_semantics",
            "run_lint",
            "run_app_build",
            "run_ui_tests",
            "run_full_packages",
            "high_risk",
        ):
            forged_workflow_plan[field] = False
        forged_workflow_plan["affected_packages"] = []
        forged_workflow_plan["package_matrix"] = {"include": []}
        all_skipped = {
            "plan": "success",
            "contract-semantics": "skipped",
            "contract-proof": "",
            "lint": "skipped",
            "package-tests": "skipped",
            "app-and-ui": "skipped",
            "compile-boundaries": "skipped",
            "release-build": "skipped",
            "scheduled-guards": "skipped",
        }
        forged_errors = required_gate.verify_required(
            json.dumps(forged_workflow_plan),
            all_skipped,
            self.all_packages,
            self.graph,
            full,
        )
        self.assertTrue(forged_errors)
        self.assertTrue(
            any("risk classification requires full validation" in error for error in forged_errors)
        )

        for proof in ("", "{}", "not-json"):
            with self.subTest(contract_proof=proof):
                results = expected_results(full)
                results["contract-proof"] = proof
                self.assertTrue(
                    required_gate.verify_required(
                        json.dumps(full), results, self.all_packages, self.graph, full
                    )
                )

        workflow = (ROOT / ".github/workflows/pr-v2.yml").read_text(encoding="utf-8")
        self.assertEqual(invalid_validation_step_conditions(workflow), [])
        mutation_marker = "      - name: Run requested package shard\n"
        for condition in (
            "${{ steps.source-cache.outputs.cache-hit == 'true' }}",
            "${{ env.CACHE_READY == 'true' }}",
        ):
            cache_gated_mutation = workflow.replace(
                mutation_marker,
                mutation_marker + f"        if: {condition}\n",
                1,
            )
            self.assertTrue(
                any(
                    failure.startswith("Run requested package shard: expected if=")
                    for failure in invalid_validation_step_conditions(
                        cache_gated_mutation
                    )
                )
            )
        for provenance in (
            "disabled-clean-mode",
            "restore-failed",
            "restore-cancelled",
            "cache_status=hit",
            "cache_status=miss",
            "cache_status=not-run",
            "cache_status=unavailable",
            "if-no-files-found: error",
            "scripts/ci/required_gate.py",
        ):
            self.assertIn(provenance, workflow)
        self.assertNotIn("disabled-or-miss", workflow)
        for workflow_path in (
            ".github/workflows/pr-v2.yml",
            ".github/workflows/contract-drift.yml",
            ".github/workflows/pr.yml",
        ):
            self.assertNotIn(
                "secrets.", (ROOT / workflow_path).read_text(encoding="utf-8")
            )

    def test_semantic_risk_floor_rejects_underselected_plans(self) -> None:
        rows: list[
            tuple[str, dict[str, object], dict[str, object]]
        ] = []

        workflow = self.make_plan([".github/workflows/pr-v2.yml"])
        workflow_authority = copy.deepcopy(workflow)
        for field in (
            "run_contract_semantics",
            "run_lint",
            "run_app_build",
            "run_ui_tests",
            "run_full_packages",
            "high_risk",
        ):
            workflow[field] = False
        workflow["affected_packages"] = []
        workflow["package_matrix"] = {"include": []}
        rows.append(("workflow-all-skipped", workflow_authority, workflow))

        ui = self.make_plan(
            ["Packages/LibraryFeature/Sources/LibraryFeature/Routes/LibraryRoute.swift"]
        )
        ui_authority = copy.deepcopy(ui)
        ui["run_ui_tests"] = False
        rows.append(("ui-lane-cleared", ui_authority, ui))

        contract = self.make_plan(
            ["Packages/AIFeature/Sources/AIFeature/Audio/AudioPlayer.swift"]
        )
        contract_authority = copy.deepcopy(contract)
        contract["run_contract_semantics"] = False
        rows.append(("contract-lane-cleared", contract_authority, contract))

        dependency = self.make_plan(
            ["Packages/AIFeature/Sources/AIFeature/Audio/AudioPlayer.swift"]
        )
        dependency_authority = copy.deepcopy(dependency)
        removed = "AppFeature"
        dependency["affected_packages"] = [
            package for package in dependency["affected_packages"] if package != removed
        ]
        dependency["package_matrix"] = {
            "include": [
                {
                    **shard,
                    "packages": [
                        package for package in shard["packages"] if package != removed
                    ],
                }
                for shard in dependency["package_matrix"]["include"]
                if any(package != removed for package in shard["packages"])
            ]
        }
        rows.append(("reverse-dependent-removed", dependency_authority, dependency))

        unknown = self.make_plan(["Unclassified/thing.data"])
        unknown_authority = copy.deepcopy(unknown)
        for field in (
            "run_contract_semantics",
            "run_lint",
            "run_app_build",
            "run_ui_tests",
            "run_full_packages",
            "high_risk",
        ):
            unknown[field] = False
        unknown["affected_packages"] = []
        unknown["package_matrix"] = {"include": []}
        rows.append(("unknown-path-downgraded", unknown_authority, unknown))

        all_skipped = {
            "plan": "success",
            "contract-semantics": "skipped",
            "contract-proof": "",
            "lint": "skipped",
            "package-tests": "skipped",
            "app-and-ui": "skipped",
            "compile-boundaries": "skipped",
        }
        for name, authority, malformed in rows:
            with self.subTest(row=name, authority="validator"):
                with self.assertRaises(plan.PlanError):
                    plan.validate_plan(malformed, self.all_packages, self.graph)
            with self.subTest(row=name, authority="required-gate"):
                errors = required_gate.verify_required(
                    json.dumps(malformed),
                    all_skipped,
                    self.all_packages,
                    self.graph,
                    authority,
                )
                self.assertTrue(any(error.startswith("invalid plan:") for error in errors))

    def test_required_gate_binds_independent_plan_authority(self) -> None:
        docs = self.make_plan(["docs/README.md"])
        workflow = self.make_plan([".github/workflows/pr-v2.yml"])
        push_workflow = self.make_plan(
            [".github/workflows/pr-v2.yml"], event="push"
        )
        full_mode = self.make_plan(["docs/README.md"], mode="full")
        labeled = self.make_plan(["docs/README.md"], labels=["ci-full"])
        manual = self.make_plan(
            [],
            event="workflow_dispatch",
            packages=["AppFeature"],
        )
        empty_diff = self.make_plan([])
        ui_on = self.make_plan(
            ["docs/README.md"],
            event="workflow_dispatch",
            ui="on",
        )
        ui_auto = self.make_plan(
            ["docs/README.md"],
            event="workflow_dispatch",
        )
        forged_head = copy.deepcopy(workflow)
        forged_head["head_sha"] = "c" * 40

        rows = (
            ("changed-paths", workflow, docs),
            ("event", workflow, push_workflow),
            ("mode", full_mode, docs),
            ("label-removal", labeled, docs),
            ("manual-override", empty_diff, manual),
            ("ui-override", ui_on, ui_auto),
            ("head", workflow, forged_head),
        )
        all_skipped = {
            "plan": "success",
            "contract-semantics": "skipped",
            "contract-proof": "",
            "lint": "skipped",
            "package-tests": "skipped",
            "app-and-ui": "skipped",
            "compile-boundaries": "skipped",
        }
        for name, authority, forged in rows:
            with self.subTest(authority=name):
                errors = required_gate.verify_required(
                    json.dumps(forged),
                    all_skipped,
                    self.all_packages,
                    self.graph,
                    authority,
                )
                self.assertTrue(
                    any(
                        "plan does not match independently recomputed authority"
                        in error
                        for error in errors
                    )
                )

    def test_published_plan_fits_one_linux_environment_value(self) -> None:
        # Linux refuses to start a process with one environment string over
        # 128 KiB. CI / Required receives plan_json that way, and a pull request
        # with 1,802 changed files published 133,687 bytes.
        paths = [
            f"Packages/ReaderFeature/Sources/ReaderFeature/Generated/File{index:05}.swift"
            for index in range(5_000)
        ]
        full = self.make_plan(paths)
        self.assertGreater(len(json.dumps(full)), 128 * 1024)
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "github-output.txt"
            plan.write_github_outputs(output, full)
            lines = output.read_text(encoding="utf-8").splitlines()
        for line in lines:
            with self.subTest(output=line.split("=", 1)[0]):
                self.assertLess(len(line.encode("utf-8")), 16 * 1024)

        raw = next(line for line in lines if line.startswith("plan_json="))
        published = json.loads(raw.split("=", 1)[1])
        self.assertEqual(published["changed_files"]["count"], len(paths))
        self.assertEqual(
            {key: value for key, value in published.items() if key != "changed_files"},
            {key: value for key, value in full.items() if key != "changed_files"},
        )

    def test_required_gate_checks_the_published_changed_file_digest(self) -> None:
        authority = self.make_plan([".github/workflows/pr-v2.yml", "docs/README.md"])
        results = {
            "plan": "success",
            "contract-semantics": "success",
            "contract-proof": json.dumps(required_gate.EXPECTED_CONTRACT_PROOF),
            "lint": "success",
            "package-tests": "success",
            "app-and-ui": "success",
            "compile-boundaries": "success",
            "release-build": "success",
            "scheduled-guards": "skipped",
        }

        def verify(payload: dict[str, object]) -> list[str]:
            return required_gate.verify_required(
                json.dumps(payload), results, self.all_packages, self.graph, authority
            )

        published = plan.published_plan(authority)
        self.assertEqual(verify(published), [])
        self.assertIsInstance(authority["changed_files"], list)

        other = plan.published_plan(self.make_plan([".github/workflows/pr-v2.yml"]))
        digest = published["changed_files"]
        for name, changed_files in (
            ("other-paths", other["changed_files"]),
            ("count", {**digest, "count": digest["count"] + 1}),
            ("sha256", {**digest, "sha256": "0" * 64}),
            ("extra-key", {**digest, "note": "x"}),
            ("empty", {}),
            ("null", None),
            ("hash-only", digest["sha256"]),
        ):
            with self.subTest(changed_files=name):
                self.assertTrue(verify({**published, "changed_files": changed_files}))
        without = {key: value for key, value in published.items() if key != "changed_files"}
        self.assertTrue(verify(without))

        for field, value in (("head_sha", "c" * 40), ("run_ui_tests", False)):
            with self.subTest(forged_field=field):
                self.assertTrue(verify({**published, field: value}))

    def test_markdown_only_selects_lightweight_validation(self) -> None:
        result = self.make_plan(["docs/ios/CI_PERFORMANCE_AND_OPTIMIZATION.md"])
        self.assertTrue(result["docs_only"])
        self.assertFalse(result["run_contract_semantics"])
        self.assertFalse(result["run_lint"])
        self.assertFalse(result["run_app_build"])
        self.assertFalse(result["run_ui_tests"])
        self.assertEqual(result["affected_packages"], [])

    def test_workflow_change_selects_full_validation(self) -> None:
        self.assert_full(self.make_plan([".github/workflows/pr-v2.yml"]))

    def test_every_production_swift_root_selects_contract_semantics(self) -> None:
        paths = (
            "Packages/AIFeature/Sources/AIFeature/Audio/AudioPlayer.swift",
            "ChapterFlow/ChapterFlowApp.swift",
            "ChapterflowWidgets/ChapterflowWidgetsBundle.swift",
            "NotificationService/NotificationServiceExtension.swift",
            "NotificationContent/NotificationViewController.swift",
            "ShareExtension/ShareView.swift",
            "ActionExtension/ActionView.swift",
            "SharedExtensionKit/ExtensionOutboxWriter.swift",
        )
        for path in paths:
            with self.subTest(path=path):
                self.assertTrue(self.make_plan([path])["run_contract_semantics"])

    def test_nonproduction_swift_test_does_not_select_contract_semantics(self) -> None:
        result = self.make_plan(
            ["Packages/AIFeature/Tests/AIFeatureTests/AudioPlayerTests.swift"]
        )
        self.assertFalse(result["run_contract_semantics"])

    def test_contract_policy_and_verifier_select_fast_and_full_proof(self) -> None:
        for path in sorted(plan.CONTRACT_SEMANTICS_EXACT_PATHS):
            with self.subTest(path=path):
                result = self.make_plan([path])
                self.assert_full(result)
                self.assertTrue(result["run_contract_semantics"])
                self.assertIn(
                    "contract_semantics_policy_or_verifier", result["reason_codes"]
                )
                self.assertNotIn("unknown_path", result["reason_codes"])

    def test_corekit_change_selects_every_package_app_and_ui(self) -> None:
        self.assert_full(
            self.make_plan(["Packages/CoreKit/Sources/CoreKit/Clock.swift"])
        )

    def test_feature_change_selects_owner_and_reverse_dependencies(self) -> None:
        result = self.make_plan(
            ["Packages/AIFeature/Sources/AIFeature/Audio/AudioPlayer.swift"]
        )
        self.assertEqual(
            set(result["affected_packages"]),
            # DesignSystem joins by localization-guard selection, not by the
            # dependency graph — it is a dependency of AIFeature, never a
            # dependent. See test_swift_ui_change_selects_the_localization_guard.
            {"AIFeature", "AppFeature", "DesignSystem", "LibraryFeature"},
        )
        self.assertTrue(result["run_app_build"])
        self.assertFalse(result["run_ui_tests"])

    def test_swift_ui_change_selects_the_localization_guard(self) -> None:
        """WP-L10N-02's lane must run on the pull requests it exists to catch.

        The drift it catches — a hardcoded user-facing string — arrives in a
        feature package or an extension. Neither selects DesignSystem through
        the dependency graph, and neither forces a full run, so before this the
        lane only ever ran at or after merge.
        """
        for path in (
            "Packages/LibraryFeature/Sources/LibraryFeature/Views/DiscoverView.swift",
            "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsView.swift",
            "ChapterflowWidgets/StreakWidget.swift",
            "ShareExtension/ShareViewController.swift",
        ):
            with self.subTest(path=path):
                result = self.make_plan([path])
                self.assertIn("DesignSystem", result["affected_packages"])
                flattened = [
                    package
                    for shard in result["package_matrix"]["include"]
                    for package in shard["packages"]
                ]
                self.assertEqual(flattened.count("DesignSystem"), 1)

    def test_validator_rejects_a_plan_that_drops_the_localization_guard(self) -> None:
        """The semantic risk floor must demand the guard, not only the planner.

        A plan for a guard path that leaves DesignSystem out, or leaves out the
        `localization_guard` reason that explains its selection, is an
        under-selected plan and must not validate.
        """
        for path in (
            "Packages/LibraryFeature/Sources/LibraryFeature/Views/DiscoverView.swift",
            "ChapterflowWidgets/StreakWidget.swift",
        ):
            result = self.make_plan([path])
            self.assertFalse(result["run_full_packages"])
            self.assertIn("DesignSystem", result["affected_packages"])
            self.assertIn("localization_guard", result["reason_codes"])
            plan.validate_plan(result, self.all_packages, self.graph)

            with self.subTest(path=path, dropped="DesignSystem"):
                underselected = copy.deepcopy(result)
                underselected["affected_packages"] = [
                    package
                    for package in underselected["affected_packages"]
                    if package != "DesignSystem"
                ]
                underselected["package_matrix"] = {
                    "include": [
                        {
                            **shard,
                            "packages": [
                                package
                                for package in shard["packages"]
                                if package != "DesignSystem"
                            ],
                        }
                        for shard in underselected["package_matrix"]["include"]
                        if any(package != "DesignSystem" for package in shard["packages"])
                    ]
                }
                with self.assertRaises(plan.PlanError):
                    plan.validate_plan(underselected, self.all_packages, self.graph)

            with self.subTest(path=path, dropped="localization_guard"):
                unexplained = copy.deepcopy(result)
                unexplained["reason_codes"] = [
                    reason
                    for reason in unexplained["reason_codes"]
                    if reason != "localization_guard"
                ]
                with self.assertRaises(plan.PlanError):
                    plan.validate_plan(unexplained, self.all_packages, self.graph)

    def test_catalog_and_pipeline_changes_select_the_localization_guard(self) -> None:
        """R8 reads the committed catalogs, so a catalog-only PR has to run it.

        An entry whose source-language unit is not `translated` compiles to
        nothing — the whole app then resolves strings by key fallback and looks
        perfect in English. That can arrive in a `.xcstrings` edit or in the
        extraction scripts that write them, neither of which touches a `.swift`
        file under a scan root.
        """
        for path in (
            "ChapterFlow/Localizable.xcstrings",
            "ChapterflowWidgets/Localizable.xcstrings",
            "scripts/l10n-extract.sh",
            "scripts/l10n-seal-source-language.py",
        ):
            with self.subTest(path=path):
                result = self.make_plan([path])
                self.assertIn("DesignSystem", result["affected_packages"])

        # The app catalog and the scripts already force a full run, so the
        # guard's own reason code only shows on the paths that do not: an
        # extension catalog selected NO package at all before this.
        for path in (
            "ChapterflowWidgets/Localizable.xcstrings",
            "ShareExtension/Localizable.xcstrings",
        ):
            with self.subTest(path=path):
                result = self.make_plan([path])
                self.assertFalse(result["run_full_packages"])
                self.assertIn("localization_guard", result["reason_codes"])

    def test_localization_guard_does_not_fire_on_non_swift_or_docs(self) -> None:
        result = self.make_plan(["docs/LOCALIZATION.md"])
        self.assertEqual(result["affected_packages"], [])
        self.assertNotIn("localization_guard", result["reason_codes"])
        result = self.make_plan(["Packages/DesignSystem/README.md"])
        self.assertNotIn("localization_guard", result["reason_codes"])

    def test_every_emitted_reason_code_is_declared(self) -> None:
        """Every reason the planner can emit must be in REASON_CODES.

        validate_plan rejects any undeclared reason, and required_gate.py
        re-runs the planner, so one undeclared literal fails the whole required
        check. The literals are enumerated from plan.py's source, never listed
        by hand, so a new emission site cannot slip past this test.
        """
        emitted, unresolved = emitted_reason_literals(Path(plan.__file__))
        self.assertEqual(unresolved, [], "unrecognised reason emission; extend the enumerator")
        # Non-vacuity: the enumerator must see every emission family.
        self.assertGreaterEqual(len(emitted), 20)
        self.assertLessEqual(
            {
                "docs_only",
                "localization_guard",
                "mode_full",
                "no_executable_impact",
                "package_impact",
                "workflow_or_ci_change",
            },
            emitted,
        )
        self.assertEqual(sorted(emitted - plan.REASON_CODES), [])
        # The reverse direction proves the enumerator is complete: a declared
        # code it cannot find means an emission form it does not understand.
        self.assertEqual(sorted(plan.REASON_CODES - emitted), [])

    def test_appfeature_change_selects_full_app_and_ui(self) -> None:
        result = self.make_plan(
            ["Packages/AppFeature/Sources/AppFeature/AppRootView.swift"]
        )
        self.assert_full(result)
        self.assertTrue(result["high_risk"])
        flattened = [
            package
            for shard in result["package_matrix"]["include"]
            for package in shard["packages"]
        ]
        self.assertEqual(flattened.count("AppFeature"), 1)

    def test_compile_boundary_script_forces_known_full_validation(self) -> None:
        result = self.make_plan([plan.COMPILE_BOUNDARY_SCRIPT])
        self.assert_full(result)
        self.assertTrue(result["high_risk"])
        self.assertIn("compile_boundary_gate_change", result["reason_codes"])
        self.assertNotIn("unknown_path", result["reason_codes"])

    def test_package_resolved_change_selects_full_validation(self) -> None:
        self.assert_full(self.make_plan(["Packages/AuthKit/Package.resolved"]))

    def test_ui_test_only_change_selects_full_app_and_ui(self) -> None:
        self.assert_full(
            self.make_plan(["ChapterFlowUITests/Flows/SignInFlowTests.swift"])
        )

    def test_ci_full_label_forces_full_validation(self) -> None:
        self.assert_full(
            self.make_plan(["docs/README.md"], labels=["ci-full"])
        )

    def test_unknown_path_fails_safe_to_full(self) -> None:
        result = self.make_plan(["Unclassified/thing.data"])
        self.assert_full(result)
        self.assertIn("unknown_path", result["reason_codes"])

    def test_nested_agents_instructions_force_full(self) -> None:
        self.assert_full(self.make_plan(["docs/AGENTS.md"]))

    def test_empty_or_unavailable_diff_fails_safe_to_full(self) -> None:
        self.assert_full(self.make_plan([]))
        result = self.make_plan([], diff_failed=True)
        self.assert_full(result)
        self.assertIn("diff_unavailable", result["reason_codes"])

    def test_rename_from_docs_to_executable_cannot_escape_full_scope(self) -> None:
        result = self.make_plan(
            ["docs/old.md", ".github/workflows/renamed-from-docs.yml"]
        )
        self.assert_full(result)

    def test_git_diff_preserves_deleted_and_renamed_risk_paths(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            subprocess.run(
                ["git", "config", "user.email", "ci-tests@example.invalid"],
                cwd=root,
                check=True,
            )
            subprocess.run(
                ["git", "config", "user.name", "CI Tests"], cwd=root, check=True
            )
            (root / "docs").mkdir()
            (root / "docs/old.md").write_text("same content\n", encoding="utf-8")
            (root / ".github/workflows").mkdir(parents=True)
            (root / ".github/workflows/deleted.yml").write_text(
                "name: deleted\n", encoding="utf-8"
            )
            subprocess.run(["git", "add", "docs", ".github"], cwd=root, check=True)
            subprocess.run(["git", "commit", "-qm", "base"], cwd=root, check=True)
            base = subprocess.run(
                ["git", "rev-parse", "HEAD"],
                cwd=root,
                check=True,
                text=True,
                stdout=subprocess.PIPE,
            ).stdout.strip()

            subprocess.run(
                ["git", "mv", "docs/old.md", ".github/workflows/renamed.yml"],
                cwd=root,
                check=True,
            )
            (root / ".github/workflows/deleted.yml").unlink()
            subprocess.run(["git", "add", "-A"], cwd=root, check=True)
            subprocess.run(["git", "commit", "-qm", "rename-delete"], cwd=root, check=True)
            head = subprocess.run(
                ["git", "rev-parse", "HEAD"],
                cwd=root,
                check=True,
                text=True,
                stdout=subprocess.PIPE,
            ).stdout.strip()

            diff = plan.resolve_git_diff(root, base, head)
            self.assertFalse(diff.failed)
            self.assertEqual(
                set(diff.paths),
                {
                    "docs/old.md",
                    ".github/workflows/renamed.yml",
                    ".github/workflows/deleted.yml",
                },
            )
            self.assert_full(self.make_plan(list(diff.paths)))

    def test_ui_view_change_selects_ui(self) -> None:
        result = self.make_plan(
            [
                "Packages/LibraryFeature/Sources/LibraryFeature/Views/"
                "BookDetailView.swift"
            ]
        )
        self.assertTrue(result["run_ui_tests"])
        self.assertTrue(result["run_app_build"])

    def test_storekit_and_entitlement_changes_select_ui(self) -> None:
        for file_name in ("StoreKitService.swift", "EntitlementService.swift"):
            with self.subTest(file_name=file_name):
                result = self.make_plan(
                    [
                        "Packages/PaywallFeature/Sources/PaywallFeature/"
                        + file_name
                    ]
                )
                self.assertTrue(result["run_ui_tests"])
                self.assertTrue(result["run_app_build"])

    def test_navigation_route_change_selects_ui(self) -> None:
        result = self.make_plan(
            [
                "Packages/LibraryFeature/Sources/LibraryFeature/Routes/"
                "LibraryRoute.swift"
            ]
        )
        self.assertTrue(result["run_ui_tests"])
        self.assertTrue(result["run_app_build"])

    def test_ui_surfaces_outside_views_directories_select_ui(self) -> None:
        for path in (
            "Packages/ReaderFeature/Sources/ReaderFeature/Controls/ReaderToolbar.swift",
            "Packages/ReaderFeature/Sources/ReaderFeature/Appearance/ReaderBodyText.swift",
            "Packages/SettingsFeature/Sources/SettingsFeature/DeleteAccountSheet.swift",
            "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenarioRow.swift",
        ):
            with self.subTest(path=path):
                self.assertTrue(self.make_plan([path])["run_ui_tests"])

    def test_full_modes_and_events_are_authoritative(self) -> None:
        for event, mode in (
            ("push", "affected"),
            ("schedule", "affected"),
            ("merge_group", "affected"),
            ("workflow_dispatch", "full"),
            ("workflow_dispatch", "benchmark"),
            ("workflow_dispatch", "clean"),
        ):
            with self.subTest(event=event, mode=mode):
                result = self.make_plan(["docs/README.md"], event=event, mode=mode)
                self.assert_full(result)

    def test_full_mode_cannot_disable_ui(self) -> None:
        result = self.make_plan(
            ["docs/README.md"],
            event="workflow_dispatch",
            mode="full",
            ui="off",
        )
        self.assert_full(result)
        self.assertIn("manual_ui_off_ignored", result["reason_codes"])

    def test_manual_package_override_is_validated(self) -> None:
        result = self.make_plan(
            [], event="workflow_dispatch", packages=["SyncEngine"]
        )
        self.assertEqual(
            set(result["affected_packages"]),
            # The reverse-dependency closure of SyncEngine. EngagementFeature,
            # LibraryFeature and ReaderFeature joined it during the v05 campaign
            # (REVIEW-01's journal, DL-02's outbox use, READTIME-01's hand-off) —
            # verified by generate_package_graph.py against SwiftPM semantics.
            {
                "AppFeature",
                "EngagementFeature",
                "LibraryFeature",
                "ReaderFeature",
                "SettingsFeature",
                "SyncEngine",
            },
        )
        self.assertFalse(result["run_full_packages"])
        self.assertNotIn("empty_diff", result["reason_codes"])
        with self.assertRaises(plan.PlanError):
            self.make_plan(
                [], event="workflow_dispatch", packages=["NotAPackage"]
            )

    def test_manual_package_override_with_swift_diff_keeps_the_localization_guard(
        self,
    ) -> None:
        """A manual affected dispatch on a branch with Swift changes must plan.

        workflow_dispatch diffs against origin/main, so the diff usually holds
        Swift files and the WP-L10N-02 guard adds DesignSystem. There DesignSystem
        is a guard selection, not an overridden package, so the validator must
        not demand its reverse-dependency closure (nearly every package, which
        would defeat the override), and must still demand the closure of the
        packages that really were selected.
        """
        swift = "Packages/SyncEngine/Sources/SyncEngine/SyncEngine.swift"
        result = self.make_plan(
            [swift], event="workflow_dispatch", packages=["SyncEngine"]
        )
        self.assertEqual(
            set(result["affected_packages"]),
            {
                "AppFeature",
                "DesignSystem",
                "EngagementFeature",
                "LibraryFeature",
                "ReaderFeature",
                "SettingsFeature",
                "SyncEngine",
            },
        )
        self.assertFalse(result["run_full_packages"])
        self.assertIn("localization_guard", result["reason_codes"])
        self.assertIn("manual_package_override", result["reason_codes"])

        removed = "ReaderFeature"
        underselected = copy.deepcopy(result)
        underselected["affected_packages"] = [
            package for package in underselected["affected_packages"] if package != removed
        ]
        underselected["package_matrix"] = {
            "include": [
                {
                    **shard,
                    "packages": [
                        package for package in shard["packages"] if package != removed
                    ],
                }
                for shard in underselected["package_matrix"]["include"]
                if any(package != removed for package in shard["packages"])
            ]
        }
        with self.assertRaises(plan.PlanError):
            plan.validate_plan(underselected, self.all_packages, self.graph)

        # An explicit DesignSystem override still selects its whole closure.
        design = self.make_plan(
            [swift], event="workflow_dispatch", packages=["DesignSystem"]
        )
        self.assertLessEqual(
            plan.reverse_closure({"DesignSystem"}, self.graph).intersection(
                self.all_packages
            ),
            set(design["affected_packages"]),
        )

    def test_graph_represents_every_manifest_and_dependency(self) -> None:
        plan.verify_graph(ROOT, self.graph)
        manifests = {path.parent.name for path in (ROOT / "Packages").glob("*/Package.swift")}
        self.assertEqual(set(self.graph), manifests)
        self.assertEqual(len(self.graph), 19)
        self.assertEqual(len(self.all_packages), 19)
        self.assertEqual(set(self.all_packages), set(self.graph))
        self.assertIn("AppFeature", self.all_packages)
        self.assertIn("SyncEngine", self.all_packages)

    def test_semantic_graph_parser_reads_swiftpm_file_system_dependencies(self) -> None:
        payload = {
            "dependencies": [
                {
                    "fileSystem": [
                        {
                            "identity": "corekit",
                            "path": str(ROOT / "Packages/CoreKit"),
                        }
                    ]
                },
                {"sourceControl": [{"identity": "remote"}]},
            ]
        }
        self.assertEqual(
            generate_package_graph.local_dependencies(
                payload,
                ROOT / "Packages",
                set(self.graph),
            ),
            ["CoreKit"],
        )

    def test_package_weights_recompute_from_raw_baseline(self) -> None:
        baseline = json.loads(
            (ROOT / "scripts/ci/baseline-runs.json").read_text(encoding="utf-8")
        )
        durations = json.loads(
            (ROOT / "scripts/ci/package-durations.json").read_text(encoding="utf-8")
        )
        samples: dict[str, list[float]] = {}
        for measurement in baseline["green_pull_request_measurements"]:
            for package in measurement["package_tests"]:
                samples.setdefault(package["name"], []).append(
                    float(package["duration_seconds"])
                )
        self.assertEqual(set(samples), set(durations["p50_seconds"]))
        for package, expected in durations["p50_seconds"].items():
            with self.subTest(package=package):
                self.assertEqual(
                    round(statistics.median(samples[package]), 1),
                    expected,
                )
        self.assertNotIn("AppFeature", durations["p50_seconds"])
        self.assertEqual(
            set(durations["unmeasured_packages"]),
            {"AppFeature", "SyncEngine"},
        )
        appfeature_matrix = plan.build_package_matrix(
            ["AppFeature"],
            durations["p50_seconds"],
            durations["affinity_groups"],
            max_shards=2,
        )
        self.assertEqual(
            appfeature_matrix["include"][0]["estimated_seconds"],
            durations["unmeasured_default_seconds"],
        )

    def test_matrix_union_is_exact_and_unique(self) -> None:
        result = self.make_plan([".github/workflows/pr-v2.yml"])
        include = result["package_matrix"]["include"]
        flattened = [package for shard in include for package in shard["packages"]]
        self.assertEqual(set(flattened), set(result["affected_packages"]))
        self.assertEqual(len(flattened), len(set(flattened)))
        self.assertEqual(len(flattened), 19)
        self.assertEqual(flattened.count("AppFeature"), 1)
        self.assertTrue(all(shard["packages"] for shard in include))

    def test_malformed_plan_is_rejected(self) -> None:
        result = self.make_plan([".github/workflows/pr-v2.yml"])
        malformed = copy.deepcopy(result)
        malformed["package_matrix"] = {"include": []}
        with self.assertRaises(plan.PlanError):
            plan.validate_plan(malformed, self.all_packages, self.graph)
        malformed = copy.deepcopy(result)
        malformed["run_ui_tests"] = "true"
        with self.assertRaises(plan.PlanError):
            plan.validate_plan(malformed, self.all_packages, self.graph)
        malformed = copy.deepcopy(result)
        del malformed["run_contract_semantics"]
        with self.assertRaises(plan.PlanError):
            plan.validate_plan(malformed, self.all_packages, self.graph)
        malformed = copy.deepcopy(result)
        malformed["run_contract_semantics"] = "true"
        with self.assertRaises(plan.PlanError):
            plan.validate_plan(malformed, self.all_packages, self.graph)


if __name__ == "__main__":
    unittest.main()
