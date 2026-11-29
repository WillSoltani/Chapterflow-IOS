#!/usr/bin/env python3
"""Generate the iOS-owned native request inventory from pinned Swift source.

The checked-in source mapping owns producer -> operation -> matrix relationships.
This generator verifies those relationships against production Swift source and
emits deterministic records that the backend can consume without becoming the
authority for the iOS inventory.
"""

from __future__ import annotations

import argparse
from collections import defaultdict
import hashlib
import io
import json
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys
from typing import Callable, Iterable, Mapping, Sequence


SOURCE_SCHEMA = "chapterflow-ios-native-inventory-source-v2"
MANIFEST_SCHEMA = "chapterflow-ios-native-inventory-v2"
IOS_REPOSITORY = "WillSoltani/Chapterflow-IOS"
SOURCE_MAPPING_PATH = "contracts/native-ios/v1/ios-native-contract-inventory-source.json"
GENERATOR_PATH = "scripts/contracts/generate_ios_native_inventory.py"
# Fail-closed census of the hand-owned mapping. It moves ONLY when a producer
# is deliberately added or removed, in the same change.
#
# 83 -> 82 operations, 92 -> 91 producers (WP-CONTRACT-04): the quiz-check.post
# record was removed with its producer. Endpoints.checkQuizAnswer aimed at
# /book/books/{bookId}/chapters/{n}/quiz/check, which the deployed backend does
# not serve, and had no production caller, so it was deleted rather than
# re-pointed — see the quiz-check.post entry in
# contracts/native-ios/v1/contract-drift-ledger.json. Leaving the census at 92
# would have made this generator refuse to run at all on a mapping that is now
# correct. matrixRowCount is unchanged: quiz.get and quiz-event.post still
# occupy the quiz-load-check-events row.
#
# 91 -> 92 producers, operations unchanged at 82 (W0-ENGAGE02 reopen):
# Endpoints.getReviewStats (GET /book/me/reviews?mode=stats, the App Group
# snapshot's due-review TOTAL) is a second producer of the existing reviews.get
# operation, declared in EngagementFeature's Endpoints+Engagement.swift and
# mapped as reviews.get:getreviewstats. Its query (mode=stats) is not part of
# the record; W8-CONTRACT-REPIN carries it into the regenerated manifest.
#
# 82 -> 83 operations, 92 -> 93 producers, matrix rows unchanged at 29
# (W1-SOCIAL-CONTRACT, CL-005 iOS half): Endpoints.patchMyProfile
# (PATCH /book/me/profile, the display-name save) is a new producer of the new
# operation own-profile.patch, declared in Networking's Endpoint+Profile.swift
# and mapped as own-profile.patch:patchmyprofile in the existing profile-social
# row. Its body ({"profile":{"displayName"}}) is not part of the record;
# W8-CONTRACT-REPIN registers the operation when it mirrors the final manifest.
#
# 83 -> 84 operations, 93 -> 94 producers, matrix rows unchanged at 29
# (W2-SURFACES stage 1, 2026-10-01, CR1-contract-decode-exhaustive-10):
# Endpoints.purchaseShopItem (POST /book/me/shop {itemId}, the cosmetic
# purchase) is the one producer of the new operation shop-purchase.post,
# declared in Networking's Endpoint+Shop.swift and mapped as
# shop-purchase.post:purchaseshopitem with matrixRowId null, like shop.get and
# flow-points-redeem.post. Its body ({"itemId"}) and the redeem body change
# ({"rewardId"} replacing {"itemId","action"}) are not part of the records;
# W8-CONTRACT-REPIN registers the operation and the corrected request fixtures.
#
# 84 -> 82 operations, 94 -> 92 producers, matrix rows unchanged at 29
# (W2-SURFACES stage 2, 2026-10-01, CL-044 / the CL-065 client halves, OD-07):
# Endpoints.getCommitment (GET /book/me/commitments/{id}: the deployed route
# exports PATCH only) and Endpoints.postEventProgress (POST
# /book/me/events/{id}/progress: the route is GET-only and event progress is
# server-derived) were deleted with their records commitment.get:getcommitment
# and event-progress.post:posteventprogress. Each was the only producer of its
# operation, so operations and producers each move by two; the commitments row
# keeps commitments.get, commitment.post and commitment.patch, and
# event-progress.post had no matrix row. The commitment.post and
# commitment.patch bodies changed ({bookId, chapterNumber, ifThenPlan,
# followUpDays}; {action, followThroughReflection?, outcome?}) under the same
# symbols and path expressions; W8-CONTRACT-REPIN carries the bodies.
#
# 82 -> 81 operations, 92 -> 91 producers, matrix rows unchanged at 29
# (W4-SETTINGS-ANALYTICS stage 1, CL-067): DefaultAnalyticsClient.Path.track
# (POST /book/me/analytics/track) was deleted with its record
# analytics-track.post:defaultanalyticsclient-path-track. The deployed track
# route accepts only seven reader-funnel events (track/route.ts:21-29), none of
# which any native signal is, and it rejected the native batch with 400; every
# signal now goes to the beacon route, one object per event, through
# AnalyticsWireMapping. The track operation had no other producer and no matrix
# row. The beacon producer keeps its symbol and path expression; its one send
# moved from deliverBeacon to sendMapped, and the transport now reads the
# response (`let (data, response) = try await session.data(for: request)`) so it
# can throw on every non-2xx. The beacon body ({type, event, occurredAt,
# <declared fields>}) is not part of the record; W8-CONTRACT-REPIN carries it.
#
# 81 -> 83 operations, 91 -> 93 producers, matrix rows unchanged at 29
# (W6-TERMS-ONBOARDING stage 1, NL-app-store-submission-09, OD-20):
# Endpoints.getTermsStatus (GET /book/me/terms) and
# Endpoints.postTermsAcceptance (POST /book/me/terms) are the one producer
# each of the new operations terms.get and terms.post, declared in
# Networking's Endpoint+Onboarding.swift with static paths and mapped as
# terms.get:gettermsstatus and terms.post:posttermsacceptance in the existing
# onboarding row. The route exists at backend f6c776d (not deployed until
# W8-BE-SHIP). The POST body ({"version","documents":["terms"|"conduct"]})
# and the status shape are not part of the records; W8-CONTRACT-REPIN
# registers both operations in the backend registry and the manifest.
#
# .github/workflows/pr-v2.yml pins the same census against the COMMITTED
# manifest, which is deliberately still at 83/92 (see regenerationDebt in the
# ledger); those two sites move when the regenerated manifest lands, not before.
EXPECTED_OPERATION_COUNT = 83
EXPECTED_PRODUCER_COUNT = 93
EXPECTED_MATRIX_ROW_COUNT = 29

EXPECTED_MATRIX_ROW_IDS = frozenset(
    {
        "account-deactivation",
        "account-deletion",
        "apns-device-registration",
        "apple-purchase-verification",
        "ask-the-book",
        "audio-narration-plan",
        "book-detail-manifest",
        "book-state-cursor-preferences",
        "catalog",
        "chapter-content",
        "commitments",
        "data-export",
        "entitlements-paywall",
        "fsrs-reviews",
        "gifts-referrals",
        "mobile-config",
        "notebook",
        "notification-inbox",
        "notification-preferences",
        "onboarding",
        "profile-social",
        "progress-overview",
        "quiz-load-check-events",
        "quiz-submit",
        "reading-pairs",
        "reading-sessions",
        "saved-books",
        "search-index",
        "start-book",
    }
)

RECORD_FIELDS = (
    "operationId",
    "method",
    "routeTemplate",
    "matrixRowId",
    "operationVariantId",
    "producerKind",
    "producerSymbol",
    "producerSourcePath",
    "stableVariantSuffix",
    "sourceMethodExpression",
    "sourcePathExpression",
)

DIRECT_PRODUCER_BINDINGS = {
    "Packages/PaywallFeature/Sources/PaywallFeature/LiveEntitlementRepository.swift": {
        "producerSymbol": "LiveEntitlementRepository.verifyAppleTransaction",
        "functionSymbol": "verifyAppleTransaction",
        "clientSymbol": "client",
        "initializerBraceDepth": 1,
        "sendBraceDepth": 1,
        "initializerScopePrefix": None,
        "sendScopePrefix": None,
    },
    "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenarioRepository.swift": {
        "producerSymbol": "ScenarioRepository.syncPendingUploads",
        "functionSymbol": "syncPendingUploads",
        "clientSymbol": "apiClient",
        "initializerBraceDepth": 2,
        "sendBraceDepth": 3,
        "initializerScopePrefix": "for ticket in pending",
        "sendScopePrefix": "do",
    },
}

ANALYTICS_SOURCE_PATH = (
    "Packages/CoreKit/Sources/CoreKit/Analytics/AnalyticsClient.swift"
)

ANALYTICS_PRODUCER_BINDINGS = {
    "beacon": {
        "functionSymbol": "sendMapped",
        "sendCount": 1,
        "sendBraceDepth": 2,
        "sendScopePrefix": "do",
    },
}


class InventoryError(ValueError):
    """The source mapping, Git provenance, or generated inventory is invalid."""


def _run_git(repo_root: Path, args: Sequence[str], *, binary: bool = False):
    try:
        result = subprocess.run(
            ["git", *args],
            cwd=repo_root,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=not binary,
        )
    except subprocess.CalledProcessError as error:
        stderr = error.stderr
        if isinstance(stderr, bytes):
            stderr = stderr.decode("utf-8", errors="replace")
        detail = (stderr or "").strip()
        raise InventoryError(f"git {' '.join(args)} failed: {detail}") from error
    return result.stdout


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _validate_full_sha(value: str, label: str) -> None:
    if not re.fullmatch(r"[0-9a-f]{40}", value):
        raise InventoryError(f"{label} must be a full lowercase Git SHA")


def _parse_json_object(data: bytes, label: str) -> dict:
    try:
        parsed = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise InventoryError(f"{label} is not valid UTF-8 JSON: {error}") from error
    if not isinstance(parsed, dict):
        raise InventoryError(f"{label} must be a JSON object")
    return parsed


def _is_production_swift_path(path: str) -> bool:
    parts = PurePosixPath(path).parts
    return (
        len(parts) >= 5
        and parts[0] == "Packages"
        and parts[2] == "Sources"
        and path.endswith(".swift")
    )


def _is_endpoint_definition_path(path: str) -> bool:
    name = PurePosixPath(path).name
    return name.startswith("Endpoint") or name == "BillingEndpoints.swift"


def _list_worktree_swift_paths(repo_root: Path) -> list[str]:
    packages = repo_root / "Packages"
    if not packages.is_dir():
        raise InventoryError(f"production Packages directory is missing: {packages}")
    return sorted(
        path.relative_to(repo_root).as_posix()
        for path in packages.glob("**/Sources/**/*.swift")
        if path.is_file() and _is_production_swift_path(path.relative_to(repo_root).as_posix())
    )


def _list_revision_swift_paths(repo_root: Path, revision: str) -> list[str]:
    output = _run_git(repo_root, ["ls-tree", "-r", "--name-only", revision, "--", "Packages"])
    return sorted(path for path in output.splitlines() if _is_production_swift_path(path))


def _git_object_bytes(repo_root: Path, revision: str, path: str) -> bytes:
    return _git_object_bytes_many(repo_root, revision, [path])[path]


def _git_object_bytes_many(
    repo_root: Path, revision: str, relative_paths: Iterable[str]
) -> dict[str, bytes]:
    paths = sorted(set(relative_paths))
    if not paths:
        return {}
    requests = "".join(f"{revision}:{path}\n" for path in paths).encode("utf-8")
    try:
        result = subprocess.run(
            ["git", "cat-file", "--batch"],
            cwd=repo_root,
            check=True,
            input=requests,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
    except subprocess.CalledProcessError as error:
        detail = error.stderr.decode("utf-8", errors="replace").strip()
        raise InventoryError(f"git cat-file --batch failed: {detail}") from error

    stream = io.BytesIO(result.stdout)
    objects: dict[str, bytes] = {}
    for path in paths:
        header = stream.readline().decode("utf-8", errors="replace").rstrip("\n")
        parts = header.split()
        if len(parts) == 2 and parts[1] == "missing":
            raise InventoryError(f"selected revision does not contain required input: {path}")
        if len(parts) != 3 or parts[1] != "blob" or not parts[2].isdigit():
            raise InventoryError(f"unexpected Git object response for {path}: {header}")
        size = int(parts[2])
        value = stream.read(size)
        if len(value) != size or stream.read(1) != b"\n":
            raise InventoryError(f"truncated Git object response for {path}")
        objects[path] = value
    if stream.read(1):
        raise InventoryError("unexpected trailing bytes from Git object batch")
    return objects


def load_worktree_source_bytes(repo_root: Path, mapping: Mapping) -> dict[str, bytes]:
    del mapping  # The discovery universe is intentionally independent of mapping membership.
    sources: dict[str, bytes] = {}
    for relative_path in _list_worktree_swift_paths(repo_root):
        sources[relative_path] = (repo_root / relative_path).read_bytes()
    return sources


def _load_revision_source_bytes(repo_root: Path, revision: str) -> dict[str, bytes]:
    paths = _list_revision_swift_paths(repo_root, revision)
    return _git_object_bytes_many(repo_root, revision, paths)


def _producer_symbol_for_factory(path: str, source_symbol: str) -> str:
    if source_symbol != "submitQuiz":
        return source_symbol
    if path == "Packages/QuizFeature/Sources/QuizFeature/Endpoints+Quiz.swift":
        return "submitQuiz.online"
    if path == "Packages/Networking/Sources/Networking/Endpoint+Sync.swift":
        return "submitQuiz.sync"
    raise InventoryError(f"unclassified submitQuiz producer: {path}")


def _swift_projection(source: str, *, mask_strings: bool) -> str:
    """Mask comments and, optionally, string literals without changing offsets."""
    projected = list(source)
    index = 0

    def mask(start: int, end: int) -> None:
        for position in range(start, end):
            if projected[position] not in {"\n", "\r"}:
                projected[position] = " "

    while index < len(source):
        following = source[index + 1] if index + 1 < len(source) else ""
        if source[index] == "/" and following == "/":
            end = source.find("\n", index + 2)
            if end < 0:
                end = len(source)
            mask(index, end)
            index = end
            continue
        if source[index] == "/" and following == "*":
            start = index
            depth = 1
            index += 2
            while index < len(source) and depth:
                following = source[index + 1] if index + 1 < len(source) else ""
                if source[index] == "/" and following == "*":
                    depth += 1
                    index += 2
                elif source[index] == "*" and following == "/":
                    depth -= 1
                    index += 2
                else:
                    index += 1
            if depth:
                raise InventoryError("unterminated Swift block comment")
            mask(start, index)
            continue

        hash_count = 0
        while index + hash_count < len(source) and source[index + hash_count] == "#":
            hash_count += 1
        quote_start = index + hash_count
        if quote_start < len(source) and source[quote_start] == '"':
            multiline = source.startswith('"""', quote_start)
            quote_width = 3 if multiline else 1
            closing = ('"' * quote_width) + ('#' * hash_count)
            start = index
            index = quote_start + quote_width
            while index < len(source):
                if source.startswith(closing, index):
                    index += len(closing)
                    break
                if hash_count == 0 and source[index] == "\\":
                    index = min(index + 2, len(source))
                else:
                    index += 1
            else:
                raise InventoryError("unterminated Swift string literal")
            if mask_strings:
                mask(start, index)
            continue
        index += 1
    return "".join(projected)


def _swift_without_comments(source: str) -> str:
    return _swift_projection(source, mask_strings=False)


def _swift_code_projection(source: str) -> str:
    return _swift_projection(source, mask_strings=True)


def discover_producers(sources: Mapping[str, bytes]) -> set[tuple[str, str, str]]:
    """Discover every production endpoint factory, direct Endpoint, and analytics path."""
    discovered: set[tuple[str, str, str]] = set()
    factory_pattern = re.compile(
        r"^\s*(?:public\s+)?static\s+func\s+([A-Za-z_][A-Za-z0-9_]*)",
        re.MULTILINE,
    )
    direct_pattern = re.compile(r"\bEndpoint\s*\(")

    for path, raw_source in sources.items():
        try:
            source = raw_source.decode("utf-8")
        except UnicodeDecodeError as error:
            raise InventoryError(f"production Swift source is not UTF-8: {path}") from error

        code = _swift_code_projection(source)
        if _is_endpoint_definition_path(path):
            for match in factory_pattern.finditer(code):
                source_symbol = match.group(1)
                if source_symbol == "getSession":
                    continue
                producer_symbol = _producer_symbol_for_factory(path, source_symbol)
                item = ("endpoint_factory", producer_symbol, path)
                if item in discovered:
                    raise InventoryError(f"duplicate discovered endpoint factory: {producer_symbol}@{path}")
                discovered.add(item)
            continue

        direct_matches = list(direct_pattern.finditer(code))
        if direct_matches:
            binding = DIRECT_PRODUCER_BINDINGS.get(path)
            if binding is None:
                line = source.count("\n", 0, direct_matches[0].start()) + 1
                raise InventoryError(f"unclassified direct Endpoint producer: {path}:{line}")
            if len(direct_matches) != 1:
                raise InventoryError(
                    f"direct Endpoint producer must be unique in {path}; found {len(direct_matches)}"
                )
            discovered.add(("direct_endpoint", binding["producerSymbol"], path))

    analytics_raw = sources.get(ANALYTICS_SOURCE_PATH)
    if analytics_raw is None:
        raise InventoryError(f"analytics producer source is missing: {ANALYTICS_SOURCE_PATH}")
    analytics_source = analytics_raw.decode("utf-8")
    analytics_paths = _analytics_path_declarations(analytics_source)
    if sorted(analytics_paths) != sorted(ANALYTICS_PRODUCER_BINDINGS):
        raise InventoryError("analytics path producer discovery must find exactly beacon")
    for symbol in analytics_paths:
        discovered.add(
            (
                "analytics_path",
                f"DefaultAnalyticsClient.Path.{symbol}",
                ANALYTICS_SOURCE_PATH,
            )
        )
    return discovered


def _closing_delimiter_index(
    source: str,
    opening_index: int,
    opening_character: str,
    closing_character: str,
    label: str,
) -> int:
    code = _swift_code_projection(source)
    if opening_index >= len(code) or code[opening_index] != opening_character:
        raise InventoryError(f"could not find opening delimiter for {label}")
    depth = 0
    index = opening_index
    while index < len(code):
        if code[index] == opening_character:
            depth += 1
        elif code[index] == closing_character:
            depth -= 1
            if depth == 0:
                return index
        index += 1
    raise InventoryError(f"could not find closing delimiter for {label}")


def _extract_delimited_region(
    source: str,
    opening_index: int,
    opening_character: str,
    closing_character: str,
    label: str,
) -> str:
    closing_index = _closing_delimiter_index(
        source,
        opening_index,
        opening_character,
        closing_character,
        label,
    )
    return source[opening_index:closing_index + 1]


def _extract_braced_region(source: str, opening_brace: int, label: str) -> str:
    return _extract_delimited_region(source, opening_brace, "{", "}", label)


def _declaration_region(source: str, pattern: re.Pattern[str], label: str) -> str:
    code = _swift_code_projection(source)
    matches = list(pattern.finditer(code))
    if len(matches) != 1:
        raise InventoryError(f"{label} must resolve to one declaration; found {len(matches)}")
    opening_brace = code.find("{", matches[0].end())
    if opening_brace < 0:
        raise InventoryError(f"{label} has no body")
    return _extract_braced_region(source, opening_brace, label)


def _factory_region(source: str, producer_symbol: str, path: str) -> str:
    source_symbol = producer_symbol.split(".", 1)[0]
    pattern = re.compile(
        rf"^\s*(?:public\s+)?static\s+func\s+{re.escape(source_symbol)}"
        r"(?:<[^>{}]*>)?\s*\(",
        re.MULTILINE,
    )
    code = _swift_code_projection(source)
    matches = list(pattern.finditer(code))
    if len(matches) != 1:
        raise InventoryError(
            f"producer symbol {producer_symbol} must resolve to one factory in {path}; "
            f"found {len(matches)}"
        )
    parameters = _function_parameters_from_declaration(
        source,
        matches[0],
        f"{producer_symbol}@{path}",
    )
    if re.search(r"\bEndpoint\b", _swift_code_projection(parameters)):
        raise InventoryError(
            f"{producer_symbol}@{path} factory parameter list may not shadow Endpoint"
        )
    region = _function_body_region(
        source,
        matches[0],
        f"{producer_symbol}@{path}",
    )
    code = _swift_code_projection(region)
    if re.search(r"\b(?:let|var|func|typealias|struct|class|enum)\s+Endpoint\b", code):
        raise InventoryError(f"{producer_symbol}@{path} factory body shadows Endpoint")
    return region


def _function_body_region(source: str, declaration: re.Match[str], label: str) -> str:
    code = _swift_code_projection(source)
    opening_parenthesis = code.find("(", declaration.start(), declaration.end())
    if opening_parenthesis < 0:
        raise InventoryError(f"{label} has no parameter list")
    closing_parenthesis = _closing_delimiter_index(
        source,
        opening_parenthesis,
        "(",
        ")",
        f"parameter list for {label}",
    )
    opening_brace = code.find("{", closing_parenthesis + 1)
    if opening_brace < 0:
        raise InventoryError(f"{label} has no function body")
    return _extract_braced_region(source, opening_brace, label)


def _function_declaration(
    source: str,
    function_symbol: str,
    label: str,
) -> re.Match[str]:
    pattern = re.compile(
        rf"^\s*(?:public\s+)?func\s+{re.escape(function_symbol)}"
        r"(?:<[^>{}]*>)?\s*\(",
        re.MULTILINE,
    )
    code = _swift_code_projection(source)
    matches = list(pattern.finditer(code))
    if len(matches) != 1:
        raise InventoryError(f"{label} must resolve to one function; found {len(matches)}")
    return matches[0]


def _function_region(source: str, function_symbol: str, label: str) -> str:
    declaration = _function_declaration(source, function_symbol, label)
    return _function_body_region(source, declaration, label)


def _function_parameters_region(source: str, function_symbol: str, label: str) -> str:
    declaration = _function_declaration(source, function_symbol, label)
    return _function_parameters_from_declaration(source, declaration, label)


def _function_parameters_from_declaration(
    source: str,
    declaration: re.Match[str],
    label: str,
) -> str:
    code = _swift_code_projection(source)
    opening_parenthesis = code.find("(", declaration.start(), declaration.end())
    return _extract_delimited_region(
        source,
        opening_parenthesis,
        "(",
        ")",
        f"parameter list for {label}",
    )


_PRODUCER_CONTROL_SCOPE = re.compile(
    r"^(?:[^{}\r\n]+:\s*)?"
    r"(?:if\b|else(?:\s+if\b)?|guard\b|switch\b|for\b|while\b|repeat\b|do\b|catch\b)"
)
_CONTROL_SCOPE_START = re.compile(
    r"^[ \t]*(?:[^{}\r\n]+:\s*)?"
    r"(if|else|guard|switch|for|while|repeat|do|catch)\b",
    re.MULTILINE,
)
_NESTED_DECLARATION_SCOPE = re.compile(
    r"^(?:func\b|struct\b|class\b|enum\b|actor\b|protocol\b|extension\b|"
    r"init\b|deinit\b|subscript\b|get\b|set\b|willSet\b|didSet\b)"
)
_SCOPE_START = re.compile(
    r"^[ \t]*(?:[^{}\r\n]+:\s*)?"
    r"(if|else|guard|switch|for|while|repeat|do|catch|defer|func|struct|"
    r"class|enum|actor|protocol|extension|init|deinit|subscript|let|var)\b",
    re.MULTILINE,
)


def _unmatched_call_delimiter_depth(code: str, start: int, end: int) -> int:
    depth = 0
    for character in code[start:end]:
        if character in {"(", "["}:
            depth += 1
        elif character in {")", "]"}:
            depth -= 1
            if depth < 0:
                return -1
    return depth


def _nested_scope_kind(code: str, opening_brace: int, parent_brace: int) -> str:
    """Classify a nested Swift brace for producer-return ownership.

    Control-flow bodies belong to the producer. Nested declarations and proven
    closure expressions do not. Anything else remains ambiguous so a return in
    that scope fails closed instead of being silently ignored.
    """

    line_start = code.rfind("\n", 0, opening_brace) + 1
    header = code[line_start:opening_brace].strip()
    header = re.sub(r"^(?:}\s*)+", "", header)
    delimiter_depth = _unmatched_call_delimiter_depth(
        code,
        parent_brace + 1,
        opening_brace,
    )
    if delimiter_depth < 0:
        return "ambiguous"
    if delimiter_depth > 0:
        return "excluded"
    if _PRODUCER_CONTROL_SCOPE.match(header):
        return "producer"
    if re.search(
        r"\b(?:if|else|guard|switch|for|while|repeat|do|catch)\b",
        header,
    ):
        return "producer"

    context = code[parent_brace + 1:opening_brace]
    control_starts = list(_CONTROL_SCOPE_START.finditer(context))
    if control_starts:
        control_tail = context[control_starts[-1].start():]
        if not re.search(r"[{};]", control_tail):
            # The brace ends a multiline producer control header. This includes
            # optional bindings whose final line begins with `let` or `var`.
            return "producer"
        preceding_lines = code[parent_brace + 1:line_start].rstrip()
        if (
            re.match(r"^(?:let|var)\b", header)
            and preceding_lines.endswith(",")
        ):
            # A closure or other brace appeared earlier in the same control
            # condition. Do not mistake the final optional binding for a local
            # closure declaration; ownership is ambiguous, so fail closed.
            return "ambiguous"

    if header.startswith("defer") or _NESTED_DECLARATION_SCOPE.match(header):
        return "excluded"
    if re.match(r"^(?:let|var)\b", header) or re.search(r"(?<![=!<>])=(?!=)", header):
        return "excluded"

    # Support declarations and control headers whose opening brace is placed on
    # a following line. A candidate is usable only if no intervening brace or
    # semicolon has already ended that construct.
    starts = list(_SCOPE_START.finditer(context))
    if starts:
        last = starts[-1]
        tail = context[last.start():]
        if not re.search(r"[{};]", tail):
            keyword = last.group(1)
            if keyword in {
                "if", "else", "guard", "switch", "for", "while", "repeat",
                "do", "catch",
            }:
                return "producer"
            return "excluded"
        if last.group(1) in {
            "if", "else", "guard", "switch", "for", "while", "repeat",
            "do", "catch",
        }:
            return "ambiguous"

    # A call, macro, member chain, or parenthesized expression followed by a
    # brace is a trailing closure, not a producer control-flow body.
    if header.startswith((")", "]")):
        return "ambiguous"
    if ":" in header:
        return "ambiguous"
    if re.search(r"(?:[A-Za-z_][A-Za-z0-9_]*|[)\]])\s*$", header):
        return "excluded"
    return "ambiguous"


def _return_expression(source: str, return_end: int) -> str:
    code = _swift_code_projection(source)
    cursor = return_end
    while cursor < len(code) and code[cursor].isspace():
        cursor += 1
    if cursor >= len(code) or code[cursor] in {";", "}"}:
        return ""

    start = cursor
    depths = {"(": 0, "[": 0, "{": 0}
    closing_to_opening = {")": "(", "]": "[", "}": "{"}
    while cursor < len(code):
        character = code[cursor]
        if character in depths:
            depths[character] += 1
        elif character in closing_to_opening:
            opening = closing_to_opening[character]
            if character == "}" and depths[opening] == 0 and all(
                depth == 0 for depth in depths.values()
            ):
                break
            depths[opening] -= 1
            if depths[opening] < 0:
                break
        elif character == ";" and all(depth == 0 for depth in depths.values()):
            break
        cursor += 1
    return source[start:cursor].strip()


def _producer_scope_returns(source: str, label: str) -> list[tuple[int, str]]:
    """Return producer-owned explicit normal returns from a function body."""

    code = _swift_code_projection(source)
    scopes: list[tuple[int, str]] = []
    returns: list[tuple[int, str]] = []
    for token in re.finditer(r"\breturn\b|[{}]", code):
        value = token.group(0)
        if value == "{":
            if not scopes:
                kind = "producer"
            else:
                kind = _nested_scope_kind(code, token.start(), scopes[-1][0])
            scopes.append((token.start(), kind))
            continue
        if value == "}":
            if not scopes:
                raise InventoryError(f"{label} has an unbalanced closing brace")
            scopes.pop()
            continue
        if not scopes:
            raise InventoryError(f"{label} has a return outside its function body")
        kinds = {kind for _, kind in scopes}
        if "excluded" in kinds:
            continue
        line = source.count("\n", 0, token.start()) + 1
        if "ambiguous" in kinds:
            raise InventoryError(
                f"{label} has a return in an ambiguous lexical scope at body line {line}"
            )
        returns.append((token.start(), _return_expression(source, token.end())))
    if scopes:
        raise InventoryError(f"{label} has an unbalanced opening brace")
    return returns


def _return_preview(expression: str) -> str:
    preview = re.sub(r"\s+", " ", expression).strip()
    return preview if len(preview) <= 160 else preview[:157] + "..."


def _returned_endpoint_initializer(expression: str, label: str) -> str | None:
    code = _swift_code_projection(expression)
    match = re.match(r"^\s*(?:try[!?]?\s+)?Endpoint\s*\(", code)
    if match is None:
        return None
    endpoint_token = code.find("Endpoint", 0, match.end())
    opening_parenthesis = code.find("(", endpoint_token)
    closing_parenthesis = _closing_delimiter_index(
        expression,
        opening_parenthesis,
        "(",
        ")",
        f"returned Endpoint initializer in {label}",
    )
    if code[closing_parenthesis + 1:].strip():
        return None
    return expression[opening_parenthesis:closing_parenthesis + 1]


def _factory_endpoint_initializer_region(source: str, label: str) -> str:
    code = _swift_code_projection(source)
    matches = list(re.finditer(r"\bEndpoint\s*\(", code))
    terminal: list[tuple[int, int]] = []
    for match in matches:
        endpoint_token = match.start()
        if _brace_depth_at(source, endpoint_token) != 1:
            continue
        line_start = code.rfind("\n", 0, endpoint_token) + 1
        prefix = code[line_start:endpoint_token].strip()
        if prefix not in {"", "try", "return", "return try"}:
            continue
        opening_parenthesis = code.find("(", endpoint_token)
        closing_parenthesis = _closing_delimiter_index(
            source,
            opening_parenthesis,
            "(",
            ")",
            f"Endpoint initializer in {label}",
        )
        if not code[closing_parenthesis + 1:-1].strip():
            terminal.append((opening_parenthesis, closing_parenthesis))
    if len(terminal) != 1:
        if matches and not terminal:
            raise InventoryError(
                f"{label} Endpoint initializer is not a top-level factory expression"
            )
        raise InventoryError(
            f"{label} must contain exactly one terminal factory Endpoint initializer; "
            f"found {len(terminal)}"
        )

    opening_parenthesis, closing_parenthesis = terminal[0]
    canonical = source[opening_parenthesis:closing_parenthesis + 1]
    canonical_arguments = _endpoint_arguments(canonical, label)
    for position, expression in _producer_scope_returns(source, label):
        line = source.count("\n", 0, position) + 1
        initializer = _returned_endpoint_initializer(expression, label)
        if initializer is None:
            raise InventoryError(
                f"{label} has an alternate normal return at body line {line}: "
                f"{_return_preview(expression) or '<bare return>'}"
            )
        arguments = _endpoint_arguments(initializer, label)
        if arguments != canonical_arguments:
            raise InventoryError(
                f"{label} has a conflicting Endpoint normal return at body line {line}: "
                f"{_return_preview(expression)}"
            )
    return canonical


def _endpoint_arguments(initializer: str, label: str) -> dict[str, str]:
    code = _swift_code_projection(initializer)
    boundaries = [1]
    depths = {"(": 0, "[": 0, "{": 0}
    closing_to_opening = {")": "(", "]": "[", "}": "{"}
    for index in range(1, len(code) - 1):
        character = code[index]
        if character in depths:
            depths[character] += 1
        elif character in closing_to_opening:
            opening = closing_to_opening[character]
            depths[opening] -= 1
            if depths[opening] < 0:
                raise InventoryError(f"unbalanced Endpoint argument in {label}")
        elif character == "," and all(depth == 0 for depth in depths.values()):
            boundaries.append(index + 1)
    boundaries.append(len(initializer))

    arguments: dict[str, str] = {}
    for start, end in zip(boundaries, boundaries[1:]):
        segment = _swift_without_comments(initializer[start:end - 1]).strip()
        if not segment:
            continue
        match = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+)", segment, re.DOTALL)
        if match is None:
            raise InventoryError(f"unlabelled Endpoint argument in {label}: {segment}")
        argument_label, expression = match.group(1), match.group(2).strip()
        if argument_label in arguments:
            raise InventoryError(f"duplicate Endpoint argument {argument_label} in {label}")
        arguments[argument_label] = expression
    return arguments


def _analytics_client_region(source: str) -> str:
    return _declaration_region(
        source,
        re.compile(r"^\s*public\s+actor\s+DefaultAnalyticsClient\b", re.MULTILINE),
        "DefaultAnalyticsClient",
    )


def _analytics_path_declarations(source: str) -> dict[str, str]:
    client_region = _analytics_client_region(source)
    path_region = _declaration_region(
        client_region,
        re.compile(r"^\s*enum\s+Path\b", re.MULTILINE),
        "DefaultAnalyticsClient.Path",
    )
    declarations: dict[str, str] = {}
    pattern = re.compile(
        r'^\s*static\s+let\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*("[^"\r\n]*")\s*$',
        re.MULTILINE,
    )
    for match in pattern.finditer(_swift_without_comments(path_region)):
        symbol, expression = match.groups()
        if symbol in declarations:
            raise InventoryError(f"duplicate analytics path declaration: {symbol}")
        declarations[symbol] = expression
    return declarations


def _analytics_method_region(source: str) -> str:
    transport_region = _declaration_region(
        source,
        re.compile(r"^\s*public\s+struct\s+URLSessionAnalyticsTransport\b", re.MULTILINE),
        "URLSessionAnalyticsTransport",
    )
    return _function_region(
        transport_region,
        "send",
        "URLSessionAnalyticsTransport.send",
    )


def _analytics_method_parameters(source: str) -> str:
    transport_region = _declaration_region(
        source,
        re.compile(r"^\s*public\s+struct\s+URLSessionAnalyticsTransport\b", re.MULTILINE),
        "URLSessionAnalyticsTransport",
    )
    return _function_parameters_region(
        transport_region,
        "send",
        "URLSessionAnalyticsTransport.send",
    )


def _validate_analytics_producer_sends(source: str, symbol: str) -> None:
    binding = ANALYTICS_PRODUCER_BINDINGS.get(symbol)
    if binding is None:
        raise InventoryError(f"unclassified analytics producer symbol: {symbol}")
    function_region = _function_region(
        _analytics_client_region(source),
        binding["functionSymbol"],
        f"DefaultAnalyticsClient.{binding['functionSymbol']}",
    )
    parameters = _swift_code_projection(
        _function_parameters_region(
            _analytics_client_region(source),
            binding["functionSymbol"],
            f"DefaultAnalyticsClient.{binding['functionSymbol']}",
        )
    )
    if re.search(r"\b(?:transport|Path)\b", parameters):
        raise InventoryError(
            f"DefaultAnalyticsClient.{binding['functionSymbol']} has a shadowing parameter"
        )
    code = _swift_code_projection(function_region)
    if re.search(r"\b(?:let|var)\s+transport\b", code):
        raise InventoryError(
            f"DefaultAnalyticsClient.{binding['functionSymbol']} must not shadow transport"
        )
    if re.search(r"\b(?:let|var|func|enum|struct|class|typealias)\s+Path\b", code):
        raise InventoryError(
            f"DefaultAnalyticsClient.{binding['functionSymbol']} must not shadow Path"
        )
    all_sends = list(re.finditer(r"\btransport\.send\s*\(", code))
    expected_sends = list(
        re.finditer(
            rf"\btransport\.send\s*\(\s*path:\s*Path\.{re.escape(symbol)}\s*,",
            code,
        )
    )
    expected_count = binding["sendCount"]
    if len(all_sends) != expected_count or len(expected_sends) != expected_count:
        raise InventoryError(
            f"DefaultAnalyticsClient.Path.{symbol} must feed all "
            f"{binding['functionSymbol']} transport sends"
        )
    for match in expected_sends:
        if _brace_depth_at(function_region, match.start()) != binding["sendBraceDepth"]:
            raise InventoryError(
                f"DefaultAnalyticsClient.Path.{symbol} transport send is not in its expected live scope"
            )
        if _enclosing_brace_prefix(function_region, match.start()) != binding["sendScopePrefix"]:
            raise InventoryError(
                f"DefaultAnalyticsClient.Path.{symbol} transport send has the wrong enclosing scope"
            )


def _single_live_statement_position(
    region: str,
    pattern: re.Pattern[str],
    label: str,
    *,
    brace_depth: int,
) -> int:
    code = _swift_code_projection(region)
    matches = list(pattern.finditer(code))
    if len(matches) != 1:
        raise InventoryError(f"{label} must occur exactly once; found {len(matches)}")
    position = matches[0].start()
    if _brace_depth_at(region, position) != brace_depth:
        raise InventoryError(f"{label} is not in its expected live scope")
    return position


def _validate_analytics_transport_dataflow(
    region: str,
    parameters: str,
    method_position: int,
) -> None:
    parameter_code = _swift_code_projection(parameters)
    if len(re.findall(r"\bpath\b", parameter_code)) != 1:
        raise InventoryError("analytics transport must have one path parameter")
    if re.search(r"\b(?:baseURL|session|url|request)\b", parameter_code):
        raise InventoryError("analytics transport has a shadowing request parameter")
    url_position = _single_live_statement_position(
        region,
        re.compile(
            r"^\s*let\s+url\s*=\s*baseURL\.appending\s*\(\s*path:\s*path\s*\)\s*$",
            re.MULTILINE,
        ),
        "analytics URL binding",
        brace_depth=1,
    )
    request_position = _single_live_statement_position(
        region,
        re.compile(
            r"^\s*var\s+request\s*=\s*URLRequest\s*\(\s*url:\s*url\s*\)\s*$",
            re.MULTILINE,
        ),
        "analytics URLRequest binding",
        brace_depth=1,
    )
    send_position = _single_live_statement_position(
        region,
        re.compile(
            r"^\s*let\s*\(\s*data\s*,\s*response\s*\)\s*=\s*try\s+await\s+session\.data\s*\(\s*for:\s*request\s*\)\s*$",
            re.MULTILINE,
        ),
        "analytics URLSession send",
        brace_depth=1,
    )
    code = _swift_code_projection(region)
    binding_counts = {
        symbol: len(re.findall(rf"\b(?:let|var)\s+{symbol}\b", code))
        for symbol in ("path", "baseURL", "session", "url", "request")
    }
    if binding_counts != {"path": 0, "baseURL": 0, "session": 0, "url": 1, "request": 1}:
        raise InventoryError(
            f"analytics transport has shadowed or rebound request dataflow: {binding_counts}"
        )
    if len(re.findall(r"\bsession\.data\s*\(", code)) != 1:
        raise InventoryError("analytics transport must contain exactly one URLSession send")
    if len(re.findall(r"\brequest\s*=", code)) != 1:
        raise InventoryError("analytics transport must not reassign request")
    if re.search(r"\brequest\.url\s*=", code):
        raise InventoryError("analytics transport must not replace the request URL")
    if not url_position < request_position < method_position < send_position:
        raise InventoryError("analytics transport request dataflow is out of order")


def _live_assignment(
    region: str,
    lhs: str,
    label: str,
    *,
    brace_depth: int,
) -> tuple[str, int]:
    code = _swift_code_projection(region)
    pattern = re.compile(rf"^\s*{re.escape(lhs)}\s*=", re.MULTILINE)
    matches = list(pattern.finditer(code))
    if len(matches) != 1:
        raise InventoryError(f"{label} must contain exactly one live assignment; found {len(matches)}")
    if _brace_depth_at(region, matches[0].start()) != brace_depth:
        raise InventoryError(f"{label} is not in its expected live scope")
    line_end = region.find("\n", matches[0].start())
    if line_end < 0:
        line_end = len(region)
    expression = _swift_without_comments(region[matches[0].start():line_end]).strip()
    return expression, matches[0].start()


def _brace_depth_at(source: str, position: int) -> int:
    code = _swift_code_projection(source)
    return code[:position].count("{") - code[:position].count("}")


def _enclosing_brace_prefix(source: str, position: int) -> str | None:
    code = _swift_code_projection(source)
    stack: list[int] = []
    for index, character in enumerate(code[:position]):
        if character == "{":
            stack.append(index)
        elif character == "}":
            if not stack:
                raise InventoryError("unbalanced Swift scope before contract evidence")
            stack.pop()
    if not stack:
        return None
    opening_brace = stack[-1]
    line_start = code.rfind("\n", 0, opening_brace) + 1
    return code[line_start:opening_brace].strip()


def _function_returns_void(
    source: str,
    declaration: re.Match[str],
    label: str,
) -> bool:
    code = _swift_code_projection(source)
    opening_parenthesis = code.find("(", declaration.start(), declaration.end())
    closing_parenthesis = _closing_delimiter_index(
        source,
        opening_parenthesis,
        "(",
        ")",
        f"parameter list for {label}",
    )
    opening_brace = code.find("{", closing_parenthesis + 1)
    if opening_brace < 0:
        raise InventoryError(f"{label} has no function body")
    suffix = code[closing_parenthesis + 1:opening_brace].strip()
    result = re.search(r"->\s*(.+?)(?:\s+where\b.*)?$", suffix, re.DOTALL)
    if result is None:
        return True
    return re.sub(r"\s+", "", result.group(1)) in {"Void", "Swift.Void", "()"}


def _validate_direct_normal_returns(
    function_region: str,
    producer_symbol: str,
    client_symbol: str,
    endpoint_binding_position: int,
    returns_void: bool,
) -> None:
    expected_send = re.compile(
        rf"^(?:try[!?]?\s+)?(?:await\s+)?{re.escape(client_symbol)}\.send\s*"
        r"\(\s*endpoint\s*\)$"
    )
    for position, expression in _producer_scope_returns(function_region, producer_symbol):
        line = function_region.count("\n", 0, position) + 1
        if not expression:
            if returns_void:
                continue
            raise InventoryError(
                f"{producer_symbol} has an alternate normal return at body line {line}: "
                "<bare return>"
            )
        normalized = re.sub(r"\s+", " ", _swift_code_projection(expression)).strip()
        if position <= endpoint_binding_position or expected_send.fullmatch(normalized) is None:
            raise InventoryError(
                f"{producer_symbol} has an alternate normal return at body line {line}: "
                f"{_return_preview(expression)}"
            )


def _direct_endpoint_initializer_region(
    source: str,
    producer_symbol: str,
    producer_source_path: str,
) -> str:
    binding = DIRECT_PRODUCER_BINDINGS.get(producer_source_path)
    if binding is None or binding["producerSymbol"] != producer_symbol:
        raise InventoryError(
            f"{producer_symbol}@{producer_source_path} has no direct producer binding"
        )
    declaration = _function_declaration(
        source,
        binding["functionSymbol"],
        producer_symbol,
    )
    function_region = _function_body_region(source, declaration, producer_symbol)
    parameters = _swift_code_projection(
        _function_parameters_from_declaration(
            source,
            declaration,
            producer_symbol,
        )
    )
    if re.search(rf"\b{re.escape(binding['clientSymbol'])}\b", parameters):
        raise InventoryError(
            f"{producer_symbol} has a shadowing transport parameter"
        )
    if re.search(r"\bEndpoint\b", parameters):
        raise InventoryError(f"{producer_symbol} has a shadowing Endpoint parameter")
    code = _swift_code_projection(function_region)
    if re.search(r"\b(?:let|var|func|typealias|struct|class|enum)\s+Endpoint\b", code):
        raise InventoryError(f"{producer_symbol} shadows Endpoint")
    if re.search(rf"\b(?:let|var)\s+{re.escape(binding['clientSymbol'])}\b", code):
        raise InventoryError(
            f"{producer_symbol} must not shadow transport {binding['clientSymbol']}"
        )
    endpoint_bindings = list(
        re.finditer(r"\blet\s+endpoint\s*=\s*(?:try\s+)?Endpoint\s*\(", code)
    )
    if len(endpoint_bindings) != 1:
        raise InventoryError(
            f"{producer_symbol} must bind exactly one direct Endpoint to endpoint; "
            f"found {len(endpoint_bindings)}"
        )
    endpoint_token = code.find("Endpoint", endpoint_bindings[0].start())
    if _brace_depth_at(function_region, endpoint_token) != binding["initializerBraceDepth"]:
        raise InventoryError(f"{producer_symbol} direct Endpoint is not in its expected live scope")
    initializer_scope_prefix = binding["initializerScopePrefix"]
    if (
        initializer_scope_prefix is not None
        and _enclosing_brace_prefix(function_region, endpoint_token) != initializer_scope_prefix
    ):
        raise InventoryError(f"{producer_symbol} direct Endpoint has the wrong enclosing scope")

    endpoint_declarations = list(re.finditer(r"\b(?:let|var)\s+endpoint\b", code))
    if len(endpoint_declarations) != 1:
        raise InventoryError(f"{producer_symbol} must not shadow or rebind endpoint")
    send_calls = list(re.finditer(r"\.[A-Za-z_]*send\s*\(", code))
    if len(send_calls) != 1:
        raise InventoryError(
            f"{producer_symbol} must contain exactly one transport send; found {len(send_calls)}"
        )
    expected_send = re.compile(
        rf"\b{re.escape(binding['clientSymbol'])}\.send\s*\(\s*endpoint\s*\)"
    )
    expected_send_matches = list(expected_send.finditer(code))
    if len(expected_send_matches) != 1:
        raise InventoryError(
            f"{producer_symbol} must send the bound endpoint through {binding['clientSymbol']}"
        )
    send_position = expected_send_matches[0].start()
    if _brace_depth_at(function_region, send_position) != binding["sendBraceDepth"]:
        raise InventoryError(f"{producer_symbol} transport send is not in its expected live scope")
    send_scope_prefix = binding["sendScopePrefix"]
    if (
        send_scope_prefix is not None
        and _enclosing_brace_prefix(function_region, send_position) != send_scope_prefix
    ):
        raise InventoryError(f"{producer_symbol} transport send has the wrong enclosing scope")
    if send_position <= endpoint_bindings[0].start():
        raise InventoryError(f"{producer_symbol} sends endpoint before binding it")

    _validate_direct_normal_returns(
        function_region,
        producer_symbol,
        binding["clientSymbol"],
        endpoint_bindings[0].start(),
        _function_returns_void(source, declaration, producer_symbol),
    )

    opening_parenthesis = code.find("(", endpoint_token)
    return _extract_delimited_region(
        function_region,
        opening_parenthesis,
        "(",
        ")",
        f"direct Endpoint initializer in {producer_symbol}",
    )


def _method_from_source_expression(expression: str, producer_kind: str) -> str:
    if producer_kind == "analytics_path":
        match = re.fullmatch(r'request\.httpMethod = "([A-Z]+)"', expression)
    else:
        match = re.fullmatch(r"method: \.([a-z]+)", expression)
    if match is None:
        raise InventoryError(f"invalid source method expression: {expression}")
    return match.group(1).upper()


def _route_from_source_expression(expression: str, route_template: str) -> str:
    if len(expression) < 2 or expression[0] != '"' or expression[-1] != '"':
        raise InventoryError(f"source path expression must be one exact Swift string literal: {expression}")
    source_path = expression[1:-1]
    interpolations = list(re.finditer(r"\\\([^)]*\)", source_path))
    placeholders = re.findall(r"\{[^{}]+\}", route_template)
    if len(interpolations) != len(placeholders):
        raise InventoryError(
            f"route placeholder count does not match source path expression: {route_template} / {expression}"
        )
    pieces: list[str] = []
    cursor = 0
    for match, placeholder in zip(interpolations, placeholders):
        pieces.append(source_path[cursor:match.start()])
        pieces.append(placeholder)
        cursor = match.end()
    pieces.append(source_path[cursor:])
    return "".join(pieces)


def _stable_suffix(producer_symbol: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", producer_symbol.lower()).strip("-")


def _validate_text_field(record: Mapping, field: str) -> str:
    value = record.get(field)
    if not isinstance(value, str) or not value:
        raise InventoryError(f"inventory record has invalid {field}")
    if "\t" in value or "\n" in value or "\r" in value:
        raise InventoryError(f"inventory record {field} contains a canonicalization delimiter")
    return value


def validate_inventory_source(mapping: Mapping, sources: Mapping[str, bytes]) -> list[dict]:
    if mapping.get("schemaVersion") != SOURCE_SCHEMA:
        raise InventoryError(f"source mapping schema must be {SOURCE_SCHEMA}")
    if mapping.get("iosRepository") != IOS_REPOSITORY:
        raise InventoryError(f"source mapping repository must be {IOS_REPOSITORY}")
    ios_base_revision = mapping.get("iosBaseRevision")
    if not isinstance(ios_base_revision, str):
        raise InventoryError("source mapping iosBaseRevision is missing")
    _validate_full_sha(ios_base_revision, "source mapping iosBaseRevision")

    matrix_row_ids = mapping.get("matrixRowIds")
    if not isinstance(matrix_row_ids, list) or any(not isinstance(item, str) for item in matrix_row_ids):
        raise InventoryError("source mapping matrixRowIds must be a string array")
    if len(matrix_row_ids) != len(set(matrix_row_ids)):
        raise InventoryError("source mapping matrixRowIds contains duplicates")
    if set(matrix_row_ids) != EXPECTED_MATRIX_ROW_IDS:
        raise InventoryError("source mapping must contain the exact authoritative 29 matrix rows")

    raw_records = mapping.get("records")
    if not isinstance(raw_records, list):
        raise InventoryError("source mapping records must be an array")
    if len(raw_records) != EXPECTED_PRODUCER_COUNT:
        raise InventoryError(
            f"source mapping must contain exactly {EXPECTED_PRODUCER_COUNT} producer records"
        )

    records: list[dict] = []
    variant_ids: set[str] = set()
    producer_identities: set[tuple[str, str, str]] = set()
    relational_lines: set[str] = set()
    operation_contracts: dict[str, tuple[str, str, str | None]] = {}

    for index, raw_record in enumerate(raw_records):
        if not isinstance(raw_record, dict):
            raise InventoryError(f"inventory record {index} must be an object")
        if set(raw_record) != set(RECORD_FIELDS):
            missing = sorted(set(RECORD_FIELDS) - set(raw_record))
            extra = sorted(set(raw_record) - set(RECORD_FIELDS))
            raise InventoryError(f"inventory record {index} fields differ; missing={missing} extra={extra}")
        record = {field: raw_record[field] for field in RECORD_FIELDS}
        operation_id = _validate_text_field(record, "operationId")
        method = _validate_text_field(record, "method")
        route_template = _validate_text_field(record, "routeTemplate")
        operation_variant_id = _validate_text_field(record, "operationVariantId")
        producer_kind = _validate_text_field(record, "producerKind")
        producer_symbol = _validate_text_field(record, "producerSymbol")
        producer_source_path = _validate_text_field(record, "producerSourcePath")
        stable_variant_suffix = _validate_text_field(record, "stableVariantSuffix")
        source_method_expression = _validate_text_field(record, "sourceMethodExpression")
        source_path_expression = _validate_text_field(record, "sourcePathExpression")
        matrix_row_id = record["matrixRowId"]

        if matrix_row_id is not None and not isinstance(matrix_row_id, str):
            raise InventoryError(f"{operation_id} matrixRowId must be a string or null")
        if matrix_row_id is not None and matrix_row_id not in EXPECTED_MATRIX_ROW_IDS:
            raise InventoryError(f"{operation_id} has an unknown matrix row: {matrix_row_id}")
        if not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*\.(?:get|post|patch|delete)", operation_id):
            raise InventoryError(f"inventory record has invalid operationId: {operation_id}")
        if method not in {"GET", "POST", "PATCH", "DELETE"}:
            raise InventoryError(f"{operation_id} has unsupported method: {method}")
        if not route_template.startswith("/book/"):
            raise InventoryError(f"{operation_id} has invalid route template: {route_template}")
        if producer_kind not in {"endpoint_factory", "direct_endpoint", "analytics_path"}:
            raise InventoryError(f"{operation_id} has invalid producer kind: {producer_kind}")
        if not _is_production_swift_path(producer_source_path):
            raise InventoryError(f"{operation_id} has invalid production source path: {producer_source_path}")
        if not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", stable_variant_suffix):
            raise InventoryError(f"{operation_id} has invalid stable variant suffix")
        if stable_variant_suffix != _stable_suffix(producer_symbol):
            raise InventoryError(
                f"{operation_id} stable variant suffix does not match producer symbol"
            )
        if operation_variant_id != f"{operation_id}:{stable_variant_suffix}":
            raise InventoryError(f"{operation_id} operation variant does not match its stable suffix")

        operation_contract = (method, route_template, matrix_row_id)
        previous_contract = operation_contracts.setdefault(operation_id, operation_contract)
        if previous_contract != operation_contract:
            raise InventoryError(f"{operation_id} producer records disagree on method, route, or matrix row")
        if operation_variant_id in variant_ids:
            raise InventoryError(f"duplicate operation variant: {operation_variant_id}")
        variant_ids.add(operation_variant_id)
        producer_identity = (producer_kind, producer_symbol, producer_source_path)
        if producer_identity in producer_identities:
            raise InventoryError(
                f"duplicate producer identity: {producer_symbol}@{producer_source_path}"
            )
        producer_identities.add(producer_identity)

        raw_source = sources.get(producer_source_path)
        if raw_source is None:
            raise InventoryError(f"producer source file is missing: {producer_source_path}")
        try:
            source = raw_source.decode("utf-8")
        except UnicodeDecodeError as error:
            raise InventoryError(f"producer source file is not UTF-8: {producer_source_path}") from error
        if producer_kind == "analytics_path":
            symbol_match = re.fullmatch(
                r"DefaultAnalyticsClient\.Path\.([A-Za-z_][A-Za-z0-9_]*)",
                producer_symbol,
            )
            if symbol_match is None:
                raise InventoryError(f"{operation_id} has invalid analytics producer symbol")
            path_declarations = _analytics_path_declarations(source)
            declared_path = path_declarations.get(symbol_match.group(1))
            if declared_path != source_path_expression:
                raise InventoryError(
                    f"{operation_id} analytics producer symbol does not bind to source path expression"
                )
            _validate_analytics_producer_sends(source, symbol_match.group(1))
            method_region = _analytics_method_region(source)
            method_assignment, method_position = _live_assignment(
                method_region,
                "request.httpMethod",
                "URLSessionAnalyticsTransport.send HTTP method",
                brace_depth=1,
            )
            if method_assignment != source_method_expression:
                raise InventoryError(
                    f"{operation_id} live analytics method assignment does not match "
                    "source method expression"
                )
            _validate_analytics_transport_dataflow(
                method_region,
                _analytics_method_parameters(source),
                method_position,
            )
        else:
            if producer_kind == "endpoint_factory":
                producer_region = _factory_region(source, producer_symbol, producer_source_path)
                initializer = _factory_endpoint_initializer_region(
                    producer_region,
                    f"{producer_symbol}@{producer_source_path}",
                )
            else:
                initializer = _direct_endpoint_initializer_region(
                    source,
                    producer_symbol,
                    producer_source_path,
                )
            arguments = _endpoint_arguments(
                initializer,
                f"{producer_symbol}@{producer_source_path}",
            )
            expected_method_argument = source_method_expression.removeprefix("method: ")
            if arguments.get("method") != expected_method_argument:
                raise InventoryError(
                    f"{operation_id} Endpoint method argument does not match source method expression"
                )
            if arguments.get("path") != source_path_expression:
                raise InventoryError(
                    f"{operation_id} Endpoint path argument does not match source path expression"
                )
        if method != _method_from_source_expression(source_method_expression, producer_kind):
            raise InventoryError(f"{operation_id} method does not match source expression")
        if route_template != _route_from_source_expression(source_path_expression, route_template):
            raise InventoryError(f"{operation_id} route does not match source path expression")

        line = canonical_record_line(record)
        if line in relational_lines:
            raise InventoryError(f"duplicate relational record: {line}")
        relational_lines.add(line)
        records.append(record)

    if len(operation_contracts) != EXPECTED_OPERATION_COUNT:
        raise InventoryError(
            f"source mapping must contain exactly {EXPECTED_OPERATION_COUNT} unique operations"
        )
    method_routes: dict[tuple[str, str], str] = {}
    for operation_id, (method, route_template, _) in operation_contracts.items():
        key = (method, route_template)
        previous_operation = method_routes.setdefault(key, operation_id)
        if previous_operation != operation_id:
            raise InventoryError(
                f"duplicate method and route mapping: {method} {route_template} "
                f"({previous_operation}, {operation_id})"
            )
    represented_matrix_rows = {
        matrix_row_id
        for _, _, matrix_row_id in operation_contracts.values()
        if matrix_row_id is not None
    }
    if represented_matrix_rows != EXPECTED_MATRIX_ROW_IDS:
        raise InventoryError("source mapping operations do not represent the exact 29 matrix rows")

    discovered = discover_producers(sources)
    if producer_identities != discovered:
        missing = sorted(producer_identities - discovered)
        unexpected = sorted(discovered - producer_identities)
        raise InventoryError(
            f"discovered producer set differs from mapping; missing={missing} unexpected={unexpected}"
        )
    return sorted(records, key=canonical_record_line)


def canonical_record_line(record: Mapping) -> str:
    values = []
    for field in RECORD_FIELDS:
        value = record[field]
        values.append("" if value is None else value)
    return "\t".join(values)


def canonical_record_bytes(records: Iterable[Mapping]) -> bytes:
    lines = sorted(canonical_record_line(record) for record in records)
    return ("\n".join(lines) + "\n").encode("utf-8")


def _sha256_sorted_lines(values: Iterable[str]) -> str:
    return _sha256(("\n".join(sorted(values)) + "\n").encode("utf-8"))


def _matrix_rows(records: Sequence[Mapping]) -> list[dict]:
    operation_rows: dict[str, str | None] = {}
    for record in records:
        operation_id = record["operationId"]
        matrix_row_id = record["matrixRowId"]
        existing = operation_rows.setdefault(operation_id, matrix_row_id)
        if existing != matrix_row_id:
            raise InventoryError(f"{operation_id} has inconsistent matrix membership")
    grouped: dict[str, list[str]] = defaultdict(list)
    for operation_id, matrix_row_id in operation_rows.items():
        if matrix_row_id is not None:
            grouped[matrix_row_id].append(operation_id)
    return [
        {"id": matrix_row_id, "operationIds": sorted(grouped[matrix_row_id])}
        for matrix_row_id in sorted(grouped)
    ]


def collect_revision_input_hashes(
    repo_root: Path, revision: str, relative_paths: Iterable[str]
) -> list[dict]:
    _validate_full_sha(revision, "iOS source revision")
    objects = _git_object_bytes_many(repo_root, revision, relative_paths)
    return [
        {"path": path, "sha256": _sha256(value)}
        for path, value in sorted(objects.items())
    ]


def revision_generation_input_paths(
    repo_root: Path,
    revision: str,
    mapping_relative_path: str = SOURCE_MAPPING_PATH,
) -> list[str]:
    """Return the complete Git-object closure read by committed generation."""
    return sorted(
        {
            mapping_relative_path,
            GENERATOR_PATH,
            *_list_revision_swift_paths(repo_root, revision),
        }
    )


def _worktree_input_hashes(repo_root: Path, relative_paths: Iterable[str]) -> list[dict]:
    inputs = []
    for path in sorted(set(relative_paths)):
        absolute_path = repo_root / path
        if not absolute_path.is_file():
            raise InventoryError(f"required worktree input is missing: {path}")
        inputs.append({"path": path, "sha256": _sha256(absolute_path.read_bytes())})
    return inputs


def _input_tree_sha256(inputs: Sequence[Mapping[str, str]]) -> str:
    lines = [f"{item['path']}\t{item['sha256']}" for item in inputs]
    return _sha256(("\n".join(sorted(lines)) + "\n").encode("utf-8"))


def assert_worktree_matches_revision(
    repo_root: Path, revision: str, relevant_paths: Iterable[str]
) -> None:
    _validate_full_sha(revision, "iOS source revision")
    paths = sorted(set(relevant_paths))
    untracked = _run_git(
        repo_root,
        ["ls-files", "--others", "--exclude-standard", "--", "Packages"],
    )
    untracked_sources = sorted(path for path in untracked.splitlines() if _is_production_swift_path(path))
    if untracked_sources:
        raise InventoryError(f"untracked production source may add a producer: {untracked_sources}")

    revision_source_paths = set(_list_revision_swift_paths(repo_root, revision))
    tracked_output = _run_git(repo_root, ["ls-files", "--cached", "--", "Packages"])
    current_tracked_source_paths = {
        path for path in tracked_output.splitlines() if _is_production_swift_path(path)
    }
    if current_tracked_source_paths != revision_source_paths:
        added = sorted(current_tracked_source_paths - revision_source_paths)
        removed = sorted(revision_source_paths - current_tracked_source_paths)
        raise InventoryError(
            f"production Swift path set differs from selected revision; "
            f"added={added} removed={removed}"
        )

    expected_objects = _git_object_bytes_many(repo_root, revision, paths)
    for path, expected in expected_objects.items():
        absolute_path = repo_root / path
        if not absolute_path.is_file() or absolute_path.read_bytes() != expected:
            raise InventoryError(f"relevant worktree input differs from selected revision: {path}")

    status = _run_git(
        repo_root,
        ["status", "--porcelain=v1", "--untracked-files=all", "--", *paths],
    )
    if status.strip():
        raise InventoryError(f"relevant worktree input is staged, modified, or untracked: {status.strip()}")


def _manifest(
    mapping: Mapping,
    records: list[dict],
    inputs: list[dict],
    source_revision: str | None,
    source_revision_phase: str,
) -> dict:
    operation_keys = {
        f"{record['operationId']}|{record['method']}|{record['routeTemplate']}"
        for record in records
    }
    variant_ids = [record["operationVariantId"] for record in records]
    producer_identities = [
        f"{record['producerKind']}|{record['producerSymbol']}|{record['producerSourcePath']}"
        for record in records
    ]
    matrix_rows = _matrix_rows(records)
    return {
        "schemaVersion": MANIFEST_SCHEMA,
        "iosRepository": IOS_REPOSITORY,
        "iosBaseRevision": mapping["iosBaseRevision"],
        "iosSourceRevision": source_revision,
        "iosSourceRevisionPhase": source_revision_phase,
        "canonicalization": (
            "UTF-8 records; fixed field order; TAB-separated fields; null matrix row is empty; "
            "lexicographically sorted lines joined with LF and a terminal LF"
        ),
        "operationKeyCount": len(operation_keys),
        "operationKeySha256": _sha256_sorted_lines(operation_keys),
        "producerVariantCount": len(variant_ids),
        "producerVariantIdSha256": _sha256_sorted_lines(variant_ids),
        "producerIdentitySha256": _sha256_sorted_lines(producer_identities),
        "matrixRowCount": len(matrix_rows),
        "relationalRecordCount": len(records),
        "relationalRecordSha256": _sha256(canonical_record_bytes(records)),
        "sourceInputTreeSha256": _input_tree_sha256(inputs),
        "sourceInputs": inputs,
        "records": records,
        "matrixRows": matrix_rows,
        "exactFactoryTestedProducerCount": 6,
        "bundleSuccessDecoderTestedOperationCount": 24,
        "backendRuntimeFactoryValidationPerformed": False,
        "evidence": [
            "The iOS repository owns the complete producer-to-operation-to-matrix mapping.",
            "Every producer record is checked against exact production Swift method and path expressions.",
            "Committed manifests hash generator, mapping, and every scanned production Swift input from the named Git object.",
            "The backend consumes these records but does not replace or regenerate iOS inventory authority.",
        ],
    }


def build_draft_manifest(repo_root: Path, mapping_path: Path) -> dict:
    mapping = _parse_json_object(mapping_path.read_bytes(), mapping_path.as_posix())
    sources = load_worktree_source_bytes(repo_root, mapping)
    records = validate_inventory_source(mapping, sources)
    input_paths = [
        SOURCE_MAPPING_PATH,
        GENERATOR_PATH,
        *sources.keys(),
    ]
    inputs = _worktree_input_hashes(repo_root, input_paths)
    return _manifest(mapping, records, inputs, None, "uncommitted_contract_branch")


def build_committed_manifest(
    repo_root: Path, mapping_relative_path: str, source_revision: str
) -> dict:
    _validate_full_sha(source_revision, "iOS source revision")
    _run_git(repo_root, ["cat-file", "-e", f"{source_revision}^{{commit}}"])
    mapping_bytes = _git_object_bytes(repo_root, source_revision, mapping_relative_path)
    mapping = _parse_json_object(mapping_bytes, f"{source_revision}:{mapping_relative_path}")
    revision_sources = _load_revision_source_bytes(repo_root, source_revision)
    records = validate_inventory_source(mapping, revision_sources)
    input_paths = revision_generation_input_paths(
        repo_root,
        source_revision,
        mapping_relative_path,
    )
    assert_worktree_matches_revision(repo_root, source_revision, input_paths)

    current_sources = load_worktree_source_bytes(repo_root, mapping)
    current_records = validate_inventory_source(mapping, current_sources)
    if canonical_record_bytes(current_records) != canonical_record_bytes(records):
        raise InventoryError("current worktree producer relationships differ from selected revision")

    inputs = collect_revision_input_hashes(repo_root, source_revision, input_paths)
    return _manifest(
        mapping,
        records,
        inputs,
        source_revision,
        "committed_contract_branch",
    )


def serialize_manifest(manifest: Mapping) -> str:
    return json.dumps(manifest, ensure_ascii=False, indent=2) + "\n"


def _default_repo_root() -> Path:
    return Path(__file__).resolve().parents[2]


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo-root", type=Path, default=_default_repo_root())
    parser.add_argument("--mapping", default=SOURCE_MAPPING_PATH)
    source_group = parser.add_mutually_exclusive_group(required=True)
    source_group.add_argument("--source-revision")
    source_group.add_argument("--worktree-draft", action="store_true")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args(argv)

    repo_root = args.repo_root.resolve()
    mapping_relative_path = PurePosixPath(args.mapping).as_posix()
    mapping_path = repo_root / mapping_relative_path
    if args.worktree_draft:
        manifest = build_draft_manifest(repo_root, mapping_path)
    else:
        manifest = build_committed_manifest(repo_root, mapping_relative_path, args.source_revision)
    serialized = serialize_manifest(manifest)

    if args.check:
        if not args.output.is_file():
            raise InventoryError(f"inventory output is missing: {args.output}")
        if args.output.read_text(encoding="utf-8") != serialized:
            raise InventoryError(f"inventory output has drifted: {args.output}")
        print(
            f"iOS native inventory is current "
            f"({manifest['operationKeyCount']} operations / "
            f"{manifest['producerVariantCount']} producers / "
            f"{manifest['matrixRowCount']} matrix rows)"
        )
        return 0

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(serialized, encoding="utf-8")
    print(
        f"wrote {args.output} "
        f"({manifest['operationKeyCount']} operations / "
        f"{manifest['producerVariantCount']} producers / "
        f"{manifest['matrixRowCount']} matrix rows)"
    )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except InventoryError as error:
        print(f"error: {error}", file=sys.stderr)
        raise SystemExit(1) from error
