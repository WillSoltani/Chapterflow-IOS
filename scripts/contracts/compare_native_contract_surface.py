#!/usr/bin/env python3
"""Mechanically compare iOS native producers against the backend route surface.

WP-CONTRACT-02 primary outcome: *current iOS producers and backend source
contracts are mechanically compared without false compatibility claims.*

This lane is deterministic and offline. It never contacts the deployed backend.
It reads three committed artifacts plus live iOS Swift source:

* ``contracts/native-ios/v1/backend-route-surface.json`` — the backend truth,
  generated from and bound to the pinned backend revision by
  ``generate_backend_route_surface.py``;
* the live iOS producer surface for the in-scope operations, derived from
  ``Packages/Networking/Sources/Networking/Endpoint.swift`` (Networking-hosted
  producers) and ``contracts/native-ios/v1/contract-bundle.json`` (producers
  owned by feature packages the Networking parser does not cover);
* ``contracts/native-ios/v1/contract-drift-ledger.json`` — the documented-drift
  allowlist: every known drift with its routed owner and fix spec.

Comparison dimensions that drive the exit code are **mechanical**: HTTP method
and the structural route template (path parameters normalized to ``{}``). Any
method/path drift that is NOT documented in the ledger is *undocumented drift*
and the lane exits 1. Semantic (request-body / query-key / response-transport)
facts are emitted into the drift report for review but do not by themselves gate
the exit code — they are recorded, never silently claimed compatible.

The lane emits ``contracts/native-ios/v1/native-contract-drift-report.json``. In
``--check`` mode it also asserts the committed report equals a fresh comparison,
so the committed evidence can never drift from the code.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import sys
from typing import Mapping


SCHEMA_VERSION = "chapterflow-native-contract-drift-report-v1"
LEDGER_SCHEMA = "chapterflow-native-contract-drift-ledger-v1"

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[1]

SURFACE_PATH = REPO_ROOT / "contracts/native-ios/v1/backend-route-surface.json"
BUNDLE_PATH = REPO_ROOT / "contracts/native-ios/v1/contract-bundle.json"
LEDGER_PATH = REPO_ROOT / "contracts/native-ios/v1/contract-drift-ledger.json"
REPORT_PATH = REPO_ROOT / "contracts/native-ios/v1/native-contract-drift-report.json"
SCOPE_PATH = REPO_ROOT / "scripts/ci/contract-drift-scope.json"
ENDPOINT_SWIFT = REPO_ROOT / "Packages/Networking/Sources/Networking/Endpoint.swift"

# Operation id -> Networking Endpoint.swift factory symbol. Producers absent
# here are read from the committed contract bundle (they live in feature
# packages outside the Networking parser's scope).
NETWORKING_PRODUCERS: dict[str, str] = {
    "notebook.get": "getNotebook",
    "notebook.post": "postNotebookEntry",
    "notebook.patch": "patchNotebookEntry",
    "notebook.delete": "deleteNotebookEntry",
    "ask-book.post": "askBook",
    "audio-plan.get": "getAudioPlan",
}

class ComparisonError(Exception):
    """Raised on a structurally invalid input (fail-closed, not a drift)."""


def _load_json(path: Path) -> dict:
    if not path.is_file():
        raise ComparisonError(f"missing required input: {path}")
    return json.loads(path.read_text(encoding="utf-8"))


def _normalize_path(template: str) -> str:
    """Collapse every ``{param}`` to ``{}`` so param names never falsely drift."""
    return re.sub(r"\{[^}]*\}", "{}", template)


def _method_of(operation_id: str) -> str:
    return operation_id.rsplit(".", 1)[1].upper()


# ── iOS Networking producer parsing ──────────────────────────────────────────

_FUNC_RE_CACHE: dict[str, str] = {}


def _endpoint_source() -> str:
    if "src" not in _FUNC_RE_CACHE:
        if not ENDPOINT_SWIFT.is_file():
            raise ComparisonError(f"missing Networking source: {ENDPOINT_SWIFT}")
        _FUNC_RE_CACHE["src"] = ENDPOINT_SWIFT.read_text(encoding="utf-8")
    return _FUNC_RE_CACHE["src"]


def _factory_window(source: str, symbol: str) -> str:
    """Return the source slice from ``func <symbol>(`` to the next factory."""
    start = re.search(rf"\bstatic\s+func\s+{re.escape(symbol)}\s*[(<]", source)
    if not start:
        raise ComparisonError(f"Networking factory not found: {symbol}")
    nxt = re.search(r"\n    (?:public )?static\s+func\s+", source[start.end():])
    end = start.end() + nxt.start() if nxt else len(source)
    return source[start.start():end]


_SWIFT_INTERP_RE = re.compile(r"\\\(([^)]*)\)")


def _parse_networking_producer(symbol: str) -> dict:
    window = _factory_window(_endpoint_source(), symbol)
    method_m = re.search(r"method:\s*\.(get|post|patch|put|delete)\b", window)
    path_m = re.search(r'path:\s*"([^"]*)"', window)
    if not method_m or not path_m:
        raise ComparisonError(f"cannot resolve method/path for {symbol}")
    method = method_m.group(1).upper()
    # Swift interpolation \(param) -> {param} (readable), then {param} -> {}
    # for the structural comparison so param names never falsely drift.
    path_template = _SWIFT_INTERP_RE.sub(r"{\1}", path_m.group(1))
    query_keys = sorted(set(re.findall(r'URLQueryItem\(name:\s*"([^"]*)"', window)))
    return {
        "method": method,
        "pathTemplate": path_template,
        "normalizedPath": _normalize_path(path_template),
        "queryKeys": query_keys,
        "producer": f"Endpoints.{symbol}@Packages/Networking/Sources/Networking/Endpoint.swift",
        "surfaceSource": "networking_swift",
    }


def _parse_bundle_producer(operation_id: str, bundle: Mapping) -> dict:
    op = next((o for o in bundle["operations"] if o["id"] == operation_id), None)
    if op is None:
        raise ComparisonError(f"operation absent from bundle: {operation_id}")
    evidence = [
        e for fx in op.get("nativeRequestFixtures", []) for e in fx.get("producerEvidence", [])
    ]
    raw_path = op["routeTemplate"]
    return {
        "method": op["method"].upper(),
        "pathTemplate": raw_path,
        "normalizedPath": _normalize_path(raw_path),
        "queryKeys": [],
        "producer": evidence[0] if evidence else operation_id,
        "surfaceSource": "contract_bundle",
    }


def _ios_surface(operation_id: str, bundle: Mapping) -> dict:
    if operation_id in NETWORKING_PRODUCERS:
        return _parse_networking_producer(NETWORKING_PRODUCERS[operation_id])
    return _parse_bundle_producer(operation_id, bundle)


# ── comparison ───────────────────────────────────────────────────────────────


def _backend_index(surface: Mapping) -> dict[str, dict]:
    index: dict[str, dict] = {}
    for route in surface["routes"]:
        for method, entry in route["methods"].items():
            index[entry["operationId"]] = {
                "method": method,
                "routeTemplate": route["routeTemplate"],
                "normalizedPath": _normalize_path(route["routeTemplate"]),
                "auth": entry["auth"],
                "successTransport": entry["successTransport"],
                "recorded": entry.get("recorded", {}),
            }
    return index


def compare(surface: Mapping, bundle: Mapping, ledger: Mapping) -> dict:
    backend = _backend_index(surface)
    documented = {
        (d["operationId"], d["dimension"]): d
        for d in ledger.get("documentedDrifts", [])
    }

    comparisons: list[dict] = []
    mechanical_drifts: list[dict] = []
    undocumented: list[dict] = []
    matched_ledger_keys: set[tuple[str, str]] = set()

    bundle_ids = _bundle_operation_ids(bundle)
    for operation_id in sorted(backend.keys() & bundle_ids):
        backend_entry = backend[operation_id]
        ios = _ios_surface(operation_id, bundle)

        method_match = ios["method"] == backend_entry["method"]
        path_match = ios["normalizedPath"] == backend_entry["normalizedPath"]

        drifts_here: list[dict] = []
        for dimension, matched, ios_val, be_val in (
            ("method", method_match, ios["method"], backend_entry["method"]),
            ("path", path_match, ios["pathTemplate"], backend_entry["routeTemplate"]),
        ):
            if matched:
                continue
            key = (operation_id, dimension)
            record = {
                "operationId": operation_id,
                "dimension": dimension,
                "iosValue": ios_val,
                "backendValue": be_val,
                "iosProducer": ios["producer"],
                "documented": key in documented,
            }
            if key in documented:
                doc = documented[key]
                matched_ledger_keys.add(key)
                record["ledgerSeverity"] = doc.get("severity")
                record["resolutionOwner"] = doc.get("resolutionOwner")
                record["routedTo"] = doc.get("routedTo")
            else:
                undocumented.append(record)
            drifts_here.append(record)
            mechanical_drifts.append(record)

        comparisons.append(
            {
                "operationId": operation_id,
                "method": backend_entry["method"],
                "backendRoute": backend_entry["routeTemplate"],
                "iosRoute": ios["pathTemplate"],
                "iosSurfaceSource": ios["surfaceSource"],
                "iosProducer": ios["producer"],
                "auth": backend_entry["auth"],
                "backendSuccessTransport": backend_entry["successTransport"],
                "methodMatch": method_match,
                "pathMatch": path_match,
                "mechanicalDrifts": [d["dimension"] for d in drifts_here],
                "iosQueryKeys": ios["queryKeys"],
                "backendRecorded": backend_entry["recorded"],
            }
        )

    # Ledger entries claiming a mechanical drift that no longer reproduces are
    # "resolved" — surfaced (so a fixed producer is visible) but never fatal.
    resolved: list[dict] = []
    for (op_id, dimension), doc in documented.items():
        if dimension not in ("method", "path"):
            continue
        if (op_id, dimension) not in matched_ledger_keys:
            resolved.append(
                {"operationId": op_id, "dimension": dimension, "ledger": doc}
            )

    semantic_findings = [
        d for d in ledger.get("documentedDrifts", [])
        if d["dimension"] not in ("method", "path")
    ]

    report = {
        "schemaVersion": SCHEMA_VERSION,
        "generatedBy": "scripts/contracts/compare_native_contract_surface.py",
        "backendRevision": surface["backendRevision"],
        "backendRevisionMatchesPin": surface.get("revisionMatchesPin", False),
        "deployedAssumption": surface.get("deployedAssumption"),
        "deployedEvidence": surface.get("deployedEvidence"),
        "inScopeOperationCount": len(comparisons),
        "mechanicalDriftCount": len(mechanical_drifts),
        "undocumentedDriftCount": len(undocumented),
        "resolvedLedgerDriftCount": len(resolved),
        "semanticFindingCount": len(semantic_findings),
        "comparisons": comparisons,
        "mechanicalDrifts": mechanical_drifts,
        "undocumentedDrifts": undocumented,
        "resolvedLedgerDrifts": resolved,
        "semanticRoutedFindings": semantic_findings,
    }
    return report


def _bundle_operation_ids(bundle: Mapping) -> set[str]:
    operations = [operation["id"] for operation in bundle["operations"]]
    if len(operations) != len(set(operations)):
        raise ComparisonError("duplicate operation ids in the contract bundle")
    return set(operations)


def comparison_scope(report: Mapping, bundle: Mapping) -> dict:
    bundle_ids = _bundle_operation_ids(bundle)
    compared = {row["operationId"] for row in report["comparisons"]}
    if not compared <= bundle_ids:
        raise ComparisonError("comparison contains an operation absent from the bundle")
    return {
        "generatedBy": report["generatedBy"],
        "bundleOperationCount": len(bundle_ids),
        "compared": sorted(compared),
        "uncovered": [
            {
                "operationId": operation,
                "reason": "Outside the pinned backend route surface for this comparison lane.",
            }
            for operation in sorted(bundle_ids - compared)
        ],
    }


def _canonical_json(obj) -> str:
    return json.dumps(obj, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def run(check: bool, scope_only: bool = False) -> int:
    surface = _load_json(SURFACE_PATH)
    bundle = _load_json(BUNDLE_PATH)
    ledger = _load_json(LEDGER_PATH)
    if ledger.get("schemaVersion") != LEDGER_SCHEMA:
        raise ComparisonError(f"unexpected ledger schema: {ledger.get('schemaVersion')}")

    report = compare(surface, bundle, ledger)
    rendered = _canonical_json(report)

    scope = _canonical_json(comparison_scope(report, bundle))

    # Undocumented drift is the primary, most-actionable failure; report it
    # before the (secondary) stale-committed-evidence check.
    undocumented = report["undocumentedDrifts"]
    if undocumented:
        print(
            f"UNDOCUMENTED CONTRACT DRIFT ({len(undocumented)}):",
            file=sys.stderr,
        )
        for drift in undocumented:
            print(
                f"  - {drift['operationId']} [{drift['dimension']}]: "
                f"iOS {drift['iosValue']!r} != backend {drift['backendValue']!r}",
                file=sys.stderr,
            )
        print(
            "Document each drift in contracts/native-ios/v1/contract-drift-ledger.json "
            "(with routed owner + fix spec) or correct the producer.",
            file=sys.stderr,
        )
        return 1

    if check:
        if not SCOPE_PATH.is_file() or SCOPE_PATH.read_text(encoding="utf-8") != scope:
            print("contract-drift-scope.json is missing or stale; re-run with --scope-only", file=sys.stderr)
            return 1
        if not REPORT_PATH.is_file():
            print(f"missing committed drift report: {REPORT_PATH}", file=sys.stderr)
            return 1
        committed = REPORT_PATH.read_text(encoding="utf-8")
        if committed != rendered:
            print(
                "native-contract-drift-report.json is stale; re-run the "
                "comparison lane to regenerate it",
                file=sys.stderr,
            )
            return 1

    else:
        SCOPE_PATH.write_text(scope, encoding="utf-8")
        if not scope_only:
            REPORT_PATH.write_text(rendered, encoding="utf-8")

    print(
        f"native contract surface OK: {report['inScopeOperationCount']} operations, "
        f"{report['mechanicalDriftCount']} documented mechanical drift(s), "
        f"{report['semanticFindingCount']} routed semantic finding(s), "
        f"backend {report['backendRevision'][:12]}"
    )
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify the committed drift report matches a fresh comparison.",
    )
    parser.add_argument("--scope-only", action="store_true", help="Write only the generated scope inventory.")
    args = parser.parse_args(argv)
    if args.check and args.scope_only:
        parser.error("--check and --scope-only are mutually exclusive")
    try:
        return run(check=args.check, scope_only=args.scope_only)
    except ComparisonError as error:
        print(f"comparison lane failed (fail-closed): {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
