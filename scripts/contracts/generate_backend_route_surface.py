#!/usr/bin/env python3
"""Generate the backend native-route surface for the in-scope iOS contracts.

WP-CONTRACT-02 deliverable (a): the comparison fixtures MUST be *generated from
or verifiably bound to* the backend source at the pinned revision — never
hand-authored guesses. This generator reads the backend Next.js App-Router
source (``app/app/api/book/**/route.ts``) at the pinned revision and emits a
machine-readable route surface for the finding-lead operations (CF-010,
CF2-017, CF2-023): notebook, ask, audio narration plan, quiz submit, quiz check.

Two layers of evidence, kept separate and honest:

1. **Mechanical** (derived directly from source bytes, high confidence):
   * HTTP methods actually exported (``export ... function GET|POST|...``);
   * the route template (from the on-disk directory, ``[x]`` -> ``{x}``);
   * the auth guard class (``requireActiveBookUser`` / ``requireBookUser`` /
     recent-auth), read from the route body;
   * the success *transport* shape (``bookOk`` envelope vs a raw
     ``NextResponse`` body vs a ``text/event-stream`` SSE stream).

2. **Recorded** (curated request/response key facts, each carrying a
   ``sourceRef`` line anchor a reviewer can re-open). The generator refuses to
   emit a recorded fact whose route+method is not present in the mechanical
   extraction, so the overlay cannot invent a method that does not exist.

The emitted JSON stamps the exact backend Git revision it read (``git rev-parse
HEAD`` of ``--backend-root``) plus the BASELINE_REPIN deployment assumption
(deployed == source pin per revisions/v05/BASELINE_REPIN.md). It records deployed
compatibility as a *recorded fact from the owner's deploy records*, never a
runtime probe — the deployed backend is never contacted.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys
from typing import Mapping


SCHEMA_VERSION = "chapterflow-backend-route-surface-v1"
BACKEND_REPOSITORY = "WillSoltani/ChapterFlow"
# BASELINE_REPIN.md (v05): source AND last-verified-deployed prod revision.
EXPECTED_BACKEND_REVISION = "ef6f6a7eea4fcba14c676e135b5567c77b911a64"
BASELINE_REFERENCE = "ChapterFlow-S-Tier-Plan/revisions/v05/BASELINE_REPIN.md#backend"
ROUTE_ROOT = "app/app/api/book"

# In-scope finding-lead operations. Each entry binds an operation id to the
# backend route file (relative to the backend repo root) and its route template.
IN_SCOPE_ROUTES: list[dict] = [
    {
        "matrixRowId": "notebook",
        "routeTemplate": "/book/me/notebook",
        "routeFile": "app/app/api/book/me/notebook/route.ts",
        "operations": {
            "GET": "notebook.get",
            "POST": "notebook.post",
            "PATCH": "notebook.patch",
            "DELETE": "notebook.delete",
        },
    },
    {
        "matrixRowId": "ask-the-book",
        "routeTemplate": "/book/books/{bookId}/ask",
        "routeFile": "app/app/api/book/books/[bookId]/ask/route.ts",
        "operations": {"POST": "ask-book.post"},
    },
    {
        "matrixRowId": "audio-narration-plan",
        "routeTemplate": "/book/books/{bookId}/chapters/{chapterNumber}/audio",
        "routeFile": (
            "app/app/api/book/books/[bookId]/chapters/[chapterNumber]/audio/route.ts"
        ),
        "operations": {"GET": "audio-plan.get"},
    },
    {
        "matrixRowId": "quiz-submit",
        "routeTemplate": "/book/me/quiz/{bookId}/{chapterNumber}/submit",
        "routeFile": "app/app/api/book/me/quiz/[bookId]/[chapterNumber]/submit/route.ts",
        "operations": {"POST": "quiz-submit.post"},
    },
    {
        "matrixRowId": "quiz-load-check-events",
        "routeTemplate": "/book/me/quiz/{bookId}/{chapterNumber}/check",
        "routeFile": "app/app/api/book/me/quiz/[bookId]/[chapterNumber]/check/route.ts",
        "operations": {"POST": "quiz-check.post"},
    },
]

# Curated request/response key facts. Each is anchored to a source line the
# reviewer can re-open in the pinned backend checkout. The generator validates
# that (routeFile, method) exists in the mechanical extraction before emitting.
RECORDED_FACTS: dict[str, dict[str, dict]] = {
    "notebook.get": {
        "queryKeys": ["bookId", "chapter", "search", "limit", "cursor"],
        "successEnvelopeKeys": [
            "entries", "items", "totalCount", "nextCursor", "hasMore",
        ],
        "sourceRef": "app/app/api/book/me/notebook/route.ts:66-208",
    },
    "notebook.post": {
        "bodyRequired": ["bookId", "chapterNumber", "color", "snippet", "anchor"],
        "bodyOptional": ["bookTitle", "chapterTitle", "type"],
        "successEnvelopeKeys": ["entry"],
        "successStatus": 201,
        "sourceRef": "app/app/api/book/_lib/notebook-highlights-core.ts:178-192",
    },
    "notebook.patch": {
        "bodyRequired": ["highlightId"],
        "bodyOptional": ["color", "snippet", "anchor"],
        "successEnvelopeKeys": ["entry"],
        "sourceRef": "app/app/api/book/me/notebook/route.ts:220-237",
    },
    "notebook.delete": {
        "queryKeys": ["id", "highlightId"],
        "successEnvelopeKeys": ["deleted"],
        "sourceRef": "app/app/api/book/me/notebook/route.ts:239-255",
    },
    "ask-book.post": {
        "bodyRequired": ["question"],
        "bodyOptional": ["history"],
        "successEnvelopeKeys": [],
        "sourceRef": "app/app/api/book/books/[bookId]/ask/route.ts:46-388",
    },
    "audio-plan.get": {
        "queryKeys": ["mode", "tone", "variant"],
        "successEnvelopeKeys": [],
        "sourceRef": (
            "app/app/api/book/books/[bookId]/chapters/[chapterNumber]/audio/route.ts:549"
        ),
    },
    "quiz-submit.post": {
        "bodyRequired": ["responses"],
        "bodyOptional": ["attemptNumber", "timeSpentSeconds", "tone", "timezone"],
        "successEnvelopeKeys": ["__learning_loop_payload__"],
        "sourceRef": "app/app/api/book/me/quiz/[bookId]/[chapterNumber]/submit/route.ts:61-74",
    },
    "quiz-check.post": {
        "bodyRequired": ["responses", "attemptNumber"],
        "successEnvelopeKeys": ["results"],
        "sourceRef": "app/app/api/book/me/quiz/[bookId]/[chapterNumber]/check/route.ts:217",
    },
}

_METHOD_RE = re.compile(
    r"export\s+(?:async\s+)?function\s+(GET|POST|PATCH|PUT|DELETE)\b"
)


def _run_git(backend_root: Path, *args: str) -> str:
    result = subprocess.run(
        ["git", "-C", str(backend_root), *args],
        check=True,
        capture_output=True,
        text=True,
    )
    return result.stdout.strip()


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _derive_route_template(route_file: str) -> str:
    """Convert an App-Router route.ts path into a normalized route template."""
    rel = PurePosixPath(route_file)
    parts = list(rel.parts)
    # Trim the leading "app/app/api" prefix and the trailing "route.ts".
    if parts[:3] != ["app", "app", "api"]:
        raise ValueError(f"unexpected route file prefix: {route_file}")
    segments = parts[3:-1]  # drop app/app/api ... route.ts
    template = "/" + "/".join(
        "{" + s[1:-1] + "}" if s.startswith("[") and s.endswith("]") else s
        for s in segments
    )
    return template


def _extract_methods(source: str) -> list[str]:
    return sorted({m.group(1) for m in _METHOD_RE.finditer(source)})


def _extract_auth_class(source: str) -> str:
    if "requireRecentAuth" in source or "recent_auth" in source:
        return "recent_auth_user"
    if "requireActiveBookUser" in source:
        return "active_user"
    if "requireBookUser" in source:
        return "user"
    return "unknown"


def _extract_success_transport(source: str, method: str) -> str:
    """Best-effort transport classification for the success path."""
    if "text/event-stream" in source:
        return "sse_stream"
    if "bookOk(" in source:
        # bookOk present: an envelope route. Raw NextResponse bodies co-exist
        # (e.g. audio's mode=plan) — prefer the raw signal when the route emits
        # a bare NextResponse(JSON.stringify(...)) success body.
        if re.search(r"new\s+NextResponse\(\s*JSON\.stringify", source):
            return "raw_json_body"
        return "book_ok_envelope"
    if re.search(r"new\s+NextResponse\(\s*JSON\.stringify", source):
        return "raw_json_body"
    return "unknown"


def build_surface(backend_root: Path) -> dict:
    backend_root = backend_root.resolve()
    if not (backend_root / ROUTE_ROOT).is_dir():
        raise SystemExit(f"backend route root missing under {backend_root}")

    revision = _run_git(backend_root, "rev-parse", "HEAD")
    revision_iso = _run_git(backend_root, "log", "-1", "--format=%cI")

    routes: list[dict] = []
    input_digest = hashlib.sha256()
    for spec in IN_SCOPE_ROUTES:
        route_file = spec["routeFile"]
        source_path = backend_root / route_file
        if not source_path.is_file():
            raise SystemExit(f"in-scope route file missing: {route_file}")
        source_bytes = source_path.read_bytes()
        input_digest.update(route_file.encode("utf-8"))
        input_digest.update(source_bytes)
        source = source_bytes.decode("utf-8")

        derived_template = _derive_route_template(route_file)
        if derived_template != spec["routeTemplate"]:
            raise SystemExit(
                f"route template drift for {route_file}: "
                f"derived {derived_template} != declared {spec['routeTemplate']}"
            )

        exported = _extract_methods(source)
        auth_class = _extract_auth_class(source)

        methods: dict[str, dict] = {}
        for method, operation_id in spec["operations"].items():
            if method not in exported:
                raise SystemExit(
                    f"declared method {method} for {operation_id} not exported "
                    f"by {route_file} (found {exported})"
                )
            entry: dict = {
                "operationId": operation_id,
                "auth": auth_class,
                "successTransport": _extract_success_transport(source, method),
            }
            facts = RECORDED_FACTS.get(operation_id)
            if facts is not None:
                entry["recorded"] = facts
            methods[method] = entry

        routes.append(
            {
                "matrixRowId": spec["matrixRowId"],
                "routeTemplate": derived_template,
                "sourcePath": route_file,
                "sourceSha256": _sha256(source_bytes),
                "exportedMethods": exported,
                "methods": methods,
            }
        )

    surface = {
        "schemaVersion": SCHEMA_VERSION,
        "backendRepository": BACKEND_REPOSITORY,
        "backendRevision": revision,
        "backendRevisionTimestamp": revision_iso,
        "expectedBackendRevision": EXPECTED_BACKEND_REVISION,
        "revisionMatchesPin": revision == EXPECTED_BACKEND_REVISION,
        "deployedAssumption": "deployed_equals_source_pin",
        "deployedEvidence": "recorded_fact",
        "baselineReference": BASELINE_REFERENCE,
        "generator": "scripts/contracts/generate_backend_route_surface.py",
        "routeRoot": ROUTE_ROOT,
        "inScopeInputDigestSha256": input_digest.hexdigest(),
        "routes": routes,
    }
    return surface


def _canonical_json(obj) -> str:
    return json.dumps(obj, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--backend-root",
        required=True,
        help="Path to a backend checkout pinned at the target revision.",
    )
    parser.add_argument(
        "--out",
        default="contracts/native-ios/v1/backend-route-surface.json",
        help="Output path (relative to CWD).",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Exit 1 if the committed output differs from a fresh generation.",
    )
    args = parser.parse_args(argv)

    surface = build_surface(Path(args.backend_root))
    rendered = _canonical_json(surface)
    out_path = Path(args.out)

    if args.check:
        if not out_path.is_file():
            print(f"missing surface fixture: {out_path}", file=sys.stderr)
            return 1
        current = out_path.read_text(encoding="utf-8")
        # The digest/revision fields are pin-bound; compare the whole document.
        if current != rendered:
            print(
                "backend-route-surface.json is stale; regenerate against the pin",
                file=sys.stderr,
            )
            return 1
        print("backend-route-surface.json matches the pinned backend source")
        return 0

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(rendered, encoding="utf-8")
    print(f"wrote {out_path} (backend {surface['backendRevision'][:12]})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
