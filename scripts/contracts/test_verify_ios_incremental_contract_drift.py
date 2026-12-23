#!/usr/bin/env python3
"""Canaries for historical provenance and incremental iOS contract drift."""

from __future__ import annotations

import copy
import json
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest import mock

import generate_ios_native_inventory as inventory
import verify_ios_incremental_contract_drift as drift


SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[1]
MANIFEST_PATH = (
    REPO_ROOT / "contracts/native-ios/v1/ios-source-inventory-manifest.json"
)
MAPPING_PATH = (
    REPO_ROOT / "contracts/native-ios/v1/ios-native-contract-inventory-source.json"
)
GENERATOR_PATH = REPO_ROOT / "scripts/contracts/generate_ios_native_inventory.py"
POLICY_PATH = REPO_ROOT / "contracts/native-ios/v1/incremental-drift-policy.json"
VERIFIER_PATH = REPO_ROOT / "scripts/contracts/verify_ios_incremental_contract_drift.py"


class IOSIncrementalContractDriftCanaries(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
        cls.mapping_bytes = MAPPING_PATH.read_bytes()
        cls.generator_bytes = GENERATOR_PATH.read_bytes()
        cls.mapping = json.loads(cls.mapping_bytes.decode("utf-8"))
        cls.sources = drift._load_current_worktree_sources(REPO_ROOT)
        cls.historical_sources = inventory._load_revision_source_bytes(
            REPO_ROOT,
            cls.manifest["iosSourceRevision"],
        )

    def assert_sources_accepted(self, mutate) -> None:
        candidate = copy.deepcopy(self.sources)
        mutate(candidate)
        drift.compare_worktree_semantics(
            manifest=self.manifest,
            mapping_bytes=self.mapping_bytes,
            generator_bytes=self.generator_bytes,
            current_sources=candidate,
            historical_sources=self.historical_sources,
        )

    def assert_sources_rejected(self, mutate, message_pattern: str) -> None:
        candidate = copy.deepcopy(self.sources)
        mutate(candidate)
        with self.assertRaisesRegex(drift.DriftError, message_pattern):
            drift.compare_worktree_semantics(
                manifest=self.manifest,
                mapping_bytes=self.mapping_bytes,
                generator_bytes=self.generator_bytes,
                current_sources=candidate,
                historical_sources=self.historical_sources,
            )

    @staticmethod
    def replace_once(candidate: dict[str, bytes], path: str, old: str, new: str) -> None:
        source = candidate[path].decode("utf-8")
        if source.count(old) != 1:
            raise AssertionError(f"expected exactly one canary target in {path}: {old}")
        candidate[path] = source.replace(old, new, 1).encode("utf-8")

    def test_unrelated_swiftui_view_body_change_passes(self) -> None:
        path = (
            "Packages/LibraryFeature/Sources/LibraryFeature/Views/Components/"
            "BookCoverView.swift"
        )

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "            .accessibilityHidden(true)\n"
                "    }\n\n"
                "    // MARK: - Width-filling cover (editorial grid)\n",
                "            .accessibilityHidden(true)\n"
                "            .opacity(1)\n"
                "    }\n\n"
                "    // MARK: - Width-filling cover (editorial grid)\n",
            )

        self.assert_sources_accepted(mutate)

    def test_every_production_swift_root_is_scanned(self) -> None:
        expected = {
            "Packages/Networking/Sources/Networking/Endpoint.swift",
            "ChapterFlow/ChapterFlowApp.swift",
            "ChapterflowWidgets/ChapterflowWidgetsBundle.swift",
            "NotificationService/NotificationServiceExtension.swift",
            "NotificationContent/NotificationViewController.swift",
            "ShareExtension/ShareView.swift",
            "ActionExtension/ActionView.swift",
            "SharedExtensionKit/ExtensionOutboxWriter.swift",
        }
        self.assertTrue(expected.issubset(self.sources))
        self.assertFalse(
            drift._is_current_production_swift_path(
                "ChapterFlowUITests/ChapterFlowUITests.swift"
            )
        )

    def test_contract_workflow_is_narrow_after_fast_semantic_split(self) -> None:
        workflow = (
            REPO_ROOT / ".github/workflows/contract-drift.yml"
        ).read_text(encoding="utf-8")
        required_paths = {
            "contracts/native-ios/**",
            "scripts/contracts/**",
            "scripts/refresh-fixtures.sh",
            "scripts/verify-backend-contract-provenance.sh",
            "scripts/test-backend-contract-provenance.sh",
            ".github/workflows/contract-drift.yml",
            "Packages/Models/Tests/**/*Contract*.swift",
            "Packages/Networking/Tests/**/*Contract*.swift",
            "Packages/SocialFeature/Tests/**/*Contract*.swift",
        }
        for path in required_paths:
            self.assertIn(f'      - "{path}"', workflow)

        broad_paths = {
            "Packages/Models/**",
            "Packages/Networking/**",
            "Packages/SocialFeature/**",
            "Packages/**/Sources/**/*.swift",
            *(f"{root}/**/*.swift" for root in drift.CURRENT_PRODUCTION_SWIFT_ROOTS[1:]),
        }
        for path in broad_paths:
            self.assertNotIn(f'      - "{path}"', workflow)
        for package in ("Models", "Networking", "SocialFeature"):
            contract_tests = list(
                (REPO_ROOT / "Packages" / package / "Tests").rglob("*Contract*.swift")
            )
            self.assertTrue(contract_tests, f"no contract tests found for {package}")
        self.assertIn("  schedule:", workflow)
        self.assertIn("  workflow_dispatch:", workflow)

    def test_design_system_implementation_change_passes(self) -> None:
        path = "Packages/DesignSystem/Sources/DesignSystem/Spacing+CF.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "static let cfSpacing2:  CGFloat = 2",
                "static let cfSpacing2:  CGFloat = 2.0",
            )

        self.assert_sources_accepted(mutate)

    def test_model_implementation_change_passes(self) -> None:
        path = "Packages/Models/Sources/Models/Common/ToneKey.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "case .unknown(let s): return s",
                "case .unknown(let value): return value",
            )

        self.assert_sources_accepted(mutate)

    def test_producer_documentation_change_passes(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "    public static func getBooks() -> Endpoint {",
                (
                    "    /// See <Documentation> for editorial notes only.\n"
                    "    public static func getBooks() -> Endpoint {"
                ),
            )

        self.assert_sources_accepted(mutate)

    def test_non_endpoint_static_helper_beside_producer_passes(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint+Config.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "    }\n}\n\n// MARK: - Response model",
                (
                    "    }\n\n"
                    "    static func contractDebugLabel() -> String { \"config\" }\n"
                    "}\n\n// MARK: - Response model"
                ),
            )

        self.assert_sources_accepted(mutate)

    def test_same_named_non_request_type_in_other_module_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/AppleVerifyBody.swift"
            ] = (
                "private struct AppleVerifyBody: Encodable {\n"
                "    let localOnly: String\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_file_private_same_named_request_type_in_same_module_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/Networking/Sources/Networking/DebugNotebookRequest.swift"
            ] = (
                "private struct NotebookEntryRequest: Encodable {\n"
                "    let debugOnly: String\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_unimported_public_endpoint_alias_does_not_leak_modules(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/Networking/Sources/Networking/PublicAliasCanary.swift"
            ] = b"public typealias Foreign = Endpoint\n"
            candidate[
                "Packages/Models/Sources/Models/ForeignType.swift"
            ] = b"struct Foreign {}\n"
            candidate[
                "Packages/Models/Sources/Models/ForeignUse.swift"
            ] = b"func debugForeign() -> Foreign { Foreign() }\n"

        self.assert_sources_accepted(mutate)

    def test_file_private_closure_alias_does_not_leak_sibling_file(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/PrivateFactory.swift"
            ] = (
                "import Networking\n"
                "private typealias F = @Sendable () -> Endpoint\n"
            ).encode("utf-8")
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/PrivateString.swift"
            ] = (
                "private typealias F = String\n"
                'struct DebugHolder { static let debug: F = "not a request" }\n'
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_computed_request_property_does_not_change_wire_identity(self) -> None:
        path = "Packages/Networking/Sources/Networking/NotebookEntryRequest.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "    public let anchor: Anchor?\n\n    public init(\n",
                (
                    "    public let anchor: Anchor?\n\n"
                    "    public var contractDebugLabel: String { bookId }\n\n"
                    "    public init(\n"
                ),
            )

        self.assert_sources_accepted(mutate)

    def test_inferred_stored_request_property_changes_wire_identity(self) -> None:
        path = "Packages/Networking/Sources/Networking/NotebookEntryRequest.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "    public let anchor: Anchor?\n\n    public init(\n",
                (
                    "    public let anchor: Anchor?\n"
                    '    public let unexpectedWireKey = "surprise"\n\n'
                    "    public init(\n"
                ),
            )

        # Either notebook producer is a correct report: `patchNotebookEntry`'s
        # wire body carries `NotebookEntryRequest.Anchor`, so a change to this
        # file moves both producers' request semantics and the verifier names
        # whichever variant sorts first.
        self.assert_sources_rejected(
            mutate, "request semantics.*(?:post|patch)NotebookEntry"
        )

    def test_multiline_inferred_property_default_is_witnessed(self) -> None:
        before, _ = drift._stored_property_witnesses(
            "struct Body: Encodable {\n    let wireVersion =\n        2\n}\n"
        )
        after, _ = drift._stored_property_witnesses(
            "struct Body: Encodable {\n    let wireVersion =\n        3\n}\n"
        )
        self.assertNotEqual(before, after)

    def test_multi_binding_property_tail_is_witnessed(self) -> None:
        before, _ = drift._stored_property_witnesses(
            "struct Body: Encodable {\n    let first = 1, second = 2\n}\n"
        )
        after, _ = drift._stored_property_witnesses(
            "struct Body: Encodable {\n    let first = 1, second = 3\n}\n"
        )
        self.assertNotEqual(before, after)

    def test_property_wrapper_changes_request_wire_witness(self) -> None:
        before, _ = drift._type_wire_witness(
            "struct Body: Encodable { let value: String }",
            (),
        )
        after, _ = drift._type_wire_witness(
            "struct Body: Encodable { @Wire var value: String }",
            (),
        )
        self.assertNotEqual(before, after)

    def test_non_contract_analytics_log_change_passes(self) -> None:
        path = "Packages/CoreKit/Sources/CoreKit/Analytics/AnalyticsClient.swift"

        # Re-anchored by W4-SETTINGS-ANALYTICS (CL-067): the batch flush log
        # line is gone; the per-event delivery log line is the non-contract target.
        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                'log.error("analytics delivery retained the queue")',
                'log.error("analytics delivery held the queue")',
            )

        self.assert_sources_accepted(mutate)

    def test_non_contract_logic_in_producer_file_passes(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "public enum HTTPMethod: String, Sendable {\n",
                (
                    "public enum HTTPMethod: String, Sendable {\n"
                    "    public var isContractCanary: Bool { true }\n"
                ),
            )

        self.assert_sources_accepted(mutate)

    def test_non_contract_endpoint_computed_property_passes(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "    public let requiresAuth: Bool\n",
                (
                    "    public let requiresAuth: Bool\n"
                    "    public var contractDebugLabel: String { path }\n"
                ),
            )

        self.assert_sources_accepted(mutate)

    def test_non_contract_endpoint_stored_property_passes(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "    public let requiresAuth: Bool\n",
                (
                    "    public let requiresAuth: Bool\n"
                    "    public let debugTag: String? = nil\n"
                ),
            )

        self.assert_sources_accepted(mutate)

    def test_shared_json_decoder_change_passes(self) -> None:
        path = "Packages/Networking/Sources/Networking/JSONCoding.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                (
                    "if let date = try? Date.ISO8601FormatStyle("
                    "includingFractionalSeconds: true).parse(string)"
                ),
                (
                    "if let date = try? Date.ISO8601FormatStyle("
                    "includingFractionalSeconds: false).parse(string)"
                ),
            )

        self.assert_sources_accepted(mutate)

    def test_local_query_diagnostic_read_passes(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                (
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", "
                    "query: query)\n"
                ),
                (
                    "        let diagnosticCount = query.count\n"
                    "        _ = diagnosticCount\n"
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", "
                    "query: query)\n"
                ),
            )

        self.assert_sources_accepted(mutate)

    def test_mapped_endpoint_method_change_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                'Endpoint(method: .get, path: "/book/books", requiresAuth: false)',
                'Endpoint(method: .post, path: "/book/books", requiresAuth: false)',
            )

        self.assert_sources_rejected(mutate, "method|semantic")

    def test_http_method_raw_value_change_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                'case get = "GET"',
                'case get = "POST"',
            )

        self.assert_sources_rejected(mutate, "request semantics|HTTPMethod")

    def test_mapped_route_change_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                'Endpoint(method: .get, path: "/book/books", requiresAuth: false)',
                'Endpoint(method: .get, path: "/book/catalog", requiresAuth: false)',
            )

        self.assert_sources_rejected(mutate, "path|route|semantic")

    def test_authentication_change_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                'Endpoint(method: .get, path: "/book/books", requiresAuth: false)',
                'Endpoint(method: .get, path: "/book/books", requiresAuth: true)',
            )

        self.assert_sources_rejected(mutate, "request semantics.*getBooks")

    def test_query_identity_change_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                'URLQueryItem(name: "mode", value: $0)',
                'URLQueryItem(name: "format", value: $0)',
            )

        self.assert_sources_rejected(mutate, "request semantics.*getChapter")

    def test_local_query_condition_change_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                (
                    "if let bookId { query.append(URLQueryItem(name: \"bookId\", value: bookId)) }\n"
                    "        if let chapter { query.append(URLQueryItem(name: \"chapter\", "
                    "value: String(chapter))) }\n"
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", query: query)"
                ),
                (
                    "if let chapter { query.append(URLQueryItem(name: \"bookId\", "
                    "value: String(chapter))) }\n"
                    "        if let chapter { query.append(URLQueryItem(name: \"chapter\", "
                    "value: String(chapter))) }\n"
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", query: query)"
                ),
            )

        self.assert_sources_rejected(mutate, "request semantics.*getNotebook")

    def test_local_query_reordering_call_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                (
                    "        if let chapter { query.append(URLQueryItem(name: \"chapter\", "
                    "value: String(chapter))) }\n"
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", "
                    "query: query)\n"
                ),
                (
                    "        if let chapter { query.append(URLQueryItem(name: \"chapter\", "
                    "value: String(chapter))) }\n"
                    "        query.swapAt(0, 1)\n"
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", "
                    "query: query)\n"
                ),
            )

        self.assert_sources_rejected(mutate, "request semantics.*getNotebook")

    def test_local_query_custom_mutator_call_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            candidate[
                "Packages/Networking/Sources/Networking/QueryCanary.swift"
            ] = (
                "import Foundation\n"
                "extension Array where Element == URLQueryItem {\n"
                "    mutating func scrambleForContract() { reverse() }\n"
                "}\n"
            ).encode("utf-8")
            self.replace_once(
                candidate,
                path,
                (
                    "        if let chapter { query.append(URLQueryItem(name: \"chapter\", "
                    "value: String(chapter))) }\n"
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", "
                    "query: query)\n"
                ),
                (
                    "        if let chapter { query.append(URLQueryItem(name: \"chapter\", "
                    "value: String(chapter))) }\n"
                    "        query.scrambleForContract()\n"
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", "
                    "query: query)\n"
                ),
            )

        self.assert_sources_rejected(mutate, "request semantics.*getNotebook")

    def test_local_query_trailing_closure_sort_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                (
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", "
                    "query: query)\n"
                ),
                (
                    "        query.sort { $0.name < $1.name }\n"
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", "
                    "query: query)\n"
                ),
            )

        self.assert_sources_rejected(mutate, "request semantics.*getNotebook")

    def test_local_query_element_member_assignment_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                (
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", "
                    "query: query)\n"
                ),
                (
                    '        query[0].value = "surprise"\n'
                    "        return Endpoint(method: .get, path: \"/book/me/notebook\", "
                    "query: query)\n"
                ),
            )

        self.assert_sources_rejected(mutate, "request semantics.*getNotebook")

    def test_shared_json_encoder_change_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/JSONCoding.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                (
                    "container.encode(date.formatted(Date.ISO8601FormatStyle("
                    "includingFractionalSeconds: true)))"
                ),
                (
                    "container.encode(date.formatted(Date.ISO8601FormatStyle("
                    "includingFractionalSeconds: false)))"
                ),
            )

        self.assert_sources_rejected(mutate, "request semantics|endpoint_core")

    def test_generic_request_body_model_change_fails(self) -> None:
        path = "Packages/SocialFeature/Sources/SocialFeature/Models/OwnProfile.swift"

        def mutate(candidate) -> None:
            # Anchor follows W1-SOCIAL-CONTRACT's UpdateSettingsBody (now the
            # nested settings.privacy.publicProfile body, CL-005 iOS half); the
            # mutation and the expected rejection are unchanged.
            self.replace_once(
                candidate,
                path,
                (
                    "    let showStreak: Bool\n"
                    "    let showBooksFinished: Bool\n"
                ),
                (
                    "    let showStreak: Bool\n"
                    "    let showBooksFinished: Bool\n"
                    "    public let unexpectedWireKey: String? = nil\n"
                ),
            )

        self.assert_sources_rejected(mutate, "request semantics.*updateSettings")

    def test_request_body_identity_change_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"
        body_path = "Packages/Networking/Sources/Networking/EndpointWireBodies.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                body_path,
                "    let bookId: String\n    let saved: Bool\n",
                "    let bookId: String\n    let isSaved: Bool\n",
            )
            self.replace_once(
                candidate,
                path,
                "SavedToggleBody(bookId: bookId, saved: saved)",
                "SavedToggleBody(bookId: bookId, isSaved: saved)",
            )

        self.assert_sources_rejected(mutate, "request semantics.*toggleSaved")

    def test_custom_request_encoder_change_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/NotebookEntryRequest.swift"

        def mutate(candidate) -> None:
            source = candidate[path].decode("utf-8")
            source += (
                "\nextension NotebookEntryRequest {\n"
                "    public func encode(to encoder: any Encoder) throws {\n"
                "        var container = encoder.singleValueContainer()\n"
                "        try container.encode(bookId)\n"
                "    }\n"
                "}\n"
            )
            candidate[path] = source.encode("utf-8")

        # Either notebook producer is a correct report: `patchNotebookEntry`'s
        # wire body carries `NotebookEntryRequest.Anchor`, so a change to this
        # file moves both producers' request semantics and the verifier names
        # whichever variant sorts first.
        self.assert_sources_rejected(
            mutate, "request semantics.*(?:post|patch)NotebookEntry"
        )

    def test_new_endpoint_producer_in_new_file_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/Networking/Sources/Networking/Endpoint+Surprise.swift"
            ] = (
                "extension Endpoints {\n"
                "    static func surprise() -> Endpoint {\n"
                '        Endpoint(method: .get, path: "/book/surprise")\n'
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "unexpected|producer set")

    def test_indirect_endpoint_producer_in_arbitrary_file_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/IndirectContract.swift"
            ] = (
                "import Networking\n"
                "extension Endpoints {\n"
                "    static func surpriseAlias() -> Endpoint {\n"
                "        Endpoints.getBooks()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surpriseAlias")

    def test_computed_endpoint_property_in_arbitrary_file_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ComputedContract.swift"
            ] = (
                "import Networking\n"
                "extension Endpoints {\n"
                "    static var surprise: Endpoint { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_inferred_static_endpoint_property_in_arbitrary_file_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/InferredContract.swift"
            ] = (
                "import Networking\n"
                "extension Endpoints {\n"
                "    static let surprise = Endpoints.getBooks()\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_inferred_endpoint_factory_reference_property_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/FactoryReference.swift"
            ] = (
                "import Networking\n"
                "struct ContractHolder {\n"
                "    static let surprise = Endpoints.getBooks\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_inferred_endpoint_initializer_reference_property_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/InitReference.swift"
            ] = (
                "import Networking\n"
                "struct ContractHolder {\n"
                "    static let surprise = Endpoint.init\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_endpoint_typealias_returning_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/AliasedContract.swift"
            ] = (
                "import Networking\n"
                "typealias APIEndpoint = (Endpoint)\n"
                "func surpriseAlias() -> APIEndpoint { Endpoints.getBooks() }\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surpriseAlias")

    def test_generic_endpoint_closure_alias_returning_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericFunctionContract.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = @Sendable () -> Value\n"
                "func surpriseGeneric() -> Producer<Endpoint> {\n"
                "    { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surpriseGeneric",
        )

    def test_nested_generic_constraint_function_head_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NestedGenericHead.swift"
            ] = (
                "import Networking\n"
                "class Box<Value> {}\n"
                "typealias Producer<Value> = () -> Value\n"
                "func surpriseNestedHead<Value: Box<Int>>() -> Producer<Endpoint> {\n"
                "    { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surpriseNestedHead",
        )

    def test_endpoint_closure_alias_returning_operator_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/OperatorContract.swift"
            ] = (
                "import Networking\n"
                "prefix operator +++\n"
                "typealias Producer<Value> = () -> Value\n"
                "prefix func +++(value: Int) -> Producer<Endpoint> {\n"
                "    { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            r"current all-source producer set differs.*\+\+\+",
        )

    def test_optional_endpoint_returning_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/OptionalContract.swift"
            ] = (
                "import Networking\n"
                "func surpriseOptional() -> Optional<Endpoint> { Endpoints.getBooks() }\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surpriseOptional")

    def test_parenthesized_endpoint_returning_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ParenContract.swift"
            ] = (
                "import Networking\n"
                "func surpriseParen() -> (Endpoint) { Endpoints.getBooks() }\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surpriseParen")

    def test_sending_endpoint_returning_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/SendingContract.swift"
            ] = (
                "import Networking\n"
                "func surpriseSending() -> sending Endpoint { Endpoints.getBooks() }\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surpriseSending")

    def test_nested_endpoint_alias_returning_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NestedAliasContract.swift"
            ] = (
                "import Networking\n"
                "enum API { typealias Request = Endpoint }\n"
                "func surpriseNested() -> API.Request { Endpoints.getBooks() }\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surpriseNested")

    def test_backticked_endpoint_returning_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/BacktickContract.swift"
            ] = (
                "import Networking\n"
                "func `switch`() -> Endpoint { Endpoints.getBooks() }\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|switch")

    def test_endpoint_returning_subscript_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/SubscriptContract.swift"
            ] = (
                "import Networking\n"
                "struct RequestTable {\n"
                "    subscript(index: Int) -> Endpoint { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|subscript")

    def test_generic_endpoint_closure_alias_returning_subscript_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericSubscriptContract.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct RequestTable {\n"
                "    subscript(index: Int) -> Producer<Endpoint> {\n"
                "        { Endpoints.getBooks() }\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*subscript",
        )

    def test_generic_subscript_endpoint_closure_alias_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericSubscriptHead.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct RequestTable {\n"
                "    subscript<Key>(key: Key) -> Producer<Endpoint> {\n"
                "        { Endpoints.getBooks() }\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*subscript",
        )

    def test_endpoint_shorthand_initializer_in_arbitrary_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ShorthandContract.swift"
            ] = (
                "import Networking\n"
                "func surpriseRequest() {\n"
                "    let endpoint: Endpoint = .init(method: .get, path: \"/surprise\")\n"
                "    _ = endpoint\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|unmapped")

    def test_endpoint_qualified_initializer_in_arbitrary_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/QualifiedContract.swift"
            ] = (
                "import Networking\n"
                "func surpriseRequest() {\n"
                "    _ = Networking.Endpoint.init(method: .get, path: \"/surprise\")\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|unmapped")

    def test_endpoint_shorthand_initializer_reassignment_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ReassignedContract.swift"
            ] = (
                "import Networking\n"
                "func surpriseRequest() {\n"
                "    var endpoint: Endpoint\n"
                "    endpoint = .init(method: .get, path: \"/surprise\")\n"
                "    _ = endpoint\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|unmapped")

    def test_endpoint_metatype_function_is_not_a_producer(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/EndpointMetatype.swift"
            ] = (
                "import Networking\n"
                "func endpointMetatype() -> Endpoint.Type { Endpoint.self }\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_new_endpoint_producer_in_app_host_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate["ChapterFlow/SurpriseEndpoint.swift"] = (
                "import Networking\n"
                "func surpriseHostRequest() -> Endpoint { Endpoints.getBooks() }\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surpriseHostRequest")

    def test_instance_stored_endpoint_property_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/StoredContract.swift"
            ] = (
                "import Networking\n"
                "struct ContractHolder {\n"
                "    let surprise: Endpoint = Endpoints.getBooks()\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_endpoint_returning_closure_property_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ClosureContract.swift"
            ] = (
                "import Networking\n"
                "struct ContractHolder {\n"
                "    static let surprise: @Sendable () -> Endpoint = { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_endpoint_returning_closure_typealias_property_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ClosureAliasContract.swift"
            ] = (
                "import Networking\n"
                "typealias EndpointFactory = @Sendable () -> Endpoint\n"
                "struct ContractHolder {\n"
                "    static let surprise: EndpointFactory = { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_generic_endpoint_closure_typealias_property_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericClosureAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Factory<T> = @Sendable () -> T\n"
                "struct H {\n"
                "    static let surprise: Factory<Endpoint> = {\n"
                "        Endpoints.getBooks()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_generic_alias_resolver_substitutes_endpoint_and_string_arguments(self) -> None:
        path = (
            "Packages/LibraryFeature/Sources/LibraryFeature/ResolverCanary.swift"
        )
        sources = {
            path: (
                "import Networking\n"
                "typealias Producer<Value> = @Sendable () -> Value\n"
            ).encode("utf-8")
        }
        resolver = drift._SwiftAliasResolver(sources, {path: {"Endpoint"}})
        endpoint = resolver.parse_and_resolve(
            "Producer<Endpoint>",
            path=path,
            position=len(sources[path]),
        )
        string = resolver.parse_and_resolve(
            "Producer<String>",
            path=path,
            position=len(sources[path]),
        )
        self.assertTrue(
            resolver.endpoint_relation(endpoint, path=path, position=len(sources[path]))
        )
        self.assertFalse(
            resolver.endpoint_relation(string, path=path, position=len(sources[path]))
        )

    def test_generic_endpoint_closure_direct_factory_reference_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericFactoryReference.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = @Sendable () -> Value\n"
                "struct H {\n"
                "    static let surprise: Producer<Endpoint> = Endpoints.getBooks\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_generic_factory_endpoint_alias_argument_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericEndpointAlias.swift"
            ] = (
                "import Networking\n"
                "typealias E = Endpoint\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct H {\n"
                "    static let surprise: Producer<E> = { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_chained_generic_endpoint_closure_alias_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericAliasChain.swift"
            ] = (
                "import Networking\n"
                "typealias First<Value> = Second<Value>\n"
                "typealias Second<Output> = @Sendable () -> Output\n"
                "struct H {\n"
                "    static let surprise: First<Endpoint> = { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_async_throwing_generic_endpoint_closure_alias_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/AsyncGenericAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = @Sendable () async throws -> Value\n"
                "struct H {\n"
                "    static let surprise: Producer<Endpoint> = { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_optional_endpoint_generic_return_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/OptionalGenericAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value?\n"
                "struct H {\n"
                "    static let surprise: Producer<Endpoint> = { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_result_endpoint_generic_return_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ResultGenericAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Result<Value, Error>\n"
                "struct H {\n"
                "    static let surprise: Producer<Endpoint> = {\n"
                "        .success(Endpoints.getBooks())\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_tuple_endpoint_generic_return_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/TupleGenericAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> (Int, Value)\n"
                "struct H {\n"
                "    static let surprise: Producer<Endpoint> = {\n"
                "        (1, Endpoints.getBooks())\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_qualified_endpoint_generic_return_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/QualifiedGenericAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct H {\n"
                "    static let surprise: Producer<Networking.Endpoint> = {\n"
                "        Endpoints.getBooks()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_multiline_constrained_generic_endpoint_alias_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/MultilineGenericAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value: Sendable> =\n"
                "    @Sendable\n"
                "    () async throws\n"
                "    -> Value\n"
                "struct H {\n"
                "    static let surprise: Producer<Endpoint> = { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_nearest_nested_generic_alias_resolving_endpoint_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NestedGenericAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> String\n"
                "struct H {\n"
                "    typealias Producer<Value> = () -> Value\n"
                "    static let surprise: Producer<Endpoint> = { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_generic_alias_cycle_with_endpoint_evidence_fails_closed(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/CyclicGenericAlias.swift"
            ] = (
                "import Networking\n"
                "typealias First<Value> = Second<Value>\n"
                "typealias Second<Value> = First<Value>\n"
                "struct H {\n"
                "    static let surprise: First<Endpoint> = { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "alias cycle|proof is incomplete")

    def test_generic_alias_arity_mismatch_with_endpoint_evidence_fails_closed(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ArityGenericAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct H {\n"
                "    static let surprise: Producer<Endpoint, String> = {\n"
                "        Endpoints.getBooks()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "arity mismatch|proof is incomplete")

    def test_unresolved_enclosing_generic_parameter_with_endpoint_evidence_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/OuterGenericAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct H<Value> {\n"
                "    let surprise: Producer<Value> = { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "unresolved enclosing generic parameter|proof is incomplete")

    def test_generic_alias_direct_endpoint_construction_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericDirectEndpoint.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct H {\n"
                "    static let surprise: Producer<Endpoint> = {\n"
                "        Endpoint(method: .get, path: \"/surprise\")\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_generic_alias_typed_computed_property_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericComputed.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct H {\n"
                "    static var surprise: Producer<Endpoint> {\n"
                "        { Endpoints.getBooks() }\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_same_module_member_alias_concealing_endpoint_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/AliasNamespace.swift"
            ] = (
                "import Networking\n"
                "enum API {\n"
                "    typealias Producer<Value> = () -> Endpoint\n"
                "}\n"
            ).encode("utf-8")
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/CrossFileAliasUse.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let surprise: API.Producer<String> = {\n"
                "        Endpoints.getBooks()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_stored_generic_closure_alternate_endpoint_returns_fail(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/AlternateGenericReturns.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = (Bool) -> Value\n"
                "struct H {\n"
                "    static let surprise: Producer<Endpoint> = { flag in\n"
                "        if flag { return Endpoints.getBooks() }\n"
                "        return Endpoints.getSession()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_endpoint_closure_passed_to_unresolved_api_fails_closed(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/UnresolvedEscape.swift"
            ] = (
                "import Networking\n"
                "func retainUnknown<Value>(_ value: Value) -> Value { value }\n"
                "struct H {\n"
                "    static let surprise = retainUnknown { Endpoints.getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_nested_endpoint_closure_passed_to_unresolved_api_fails_closed(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NestedUnresolvedEscape.swift"
            ] = (
                "import Networking\n"
                "func retainUnknown<Value>(_ value: Value) -> Value { value }\n"
                "struct H {\n"
                "    static let surprise: () -> String = {\n"
                "        let local = { Endpoints.getBooks() }\n"
                "        _ = retainUnknown(local)\n"
                "        return \"debug\"\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "proof is incomplete|unresolved escape")

    def test_anonymous_endpoint_closure_passed_to_unresolved_api_fails_closed(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/AnonymousEscape.swift"
            ] = (
                "import Networking\n"
                "func retainUnknown<Value>(_ value: Value) -> Value { value }\n"
                "struct H {\n"
                "    static let debug: () -> String = {\n"
                "        _ = retainUnknown { Endpoints.getBooks() }\n"
                "        return \"debug\"\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "proof is incomplete|unresolved escape")

    def test_returned_nested_endpoint_closure_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ReturnedNestedClosure.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let surprise = {\n"
                "        let local = { Endpoints.getBooks() }\n"
                "        return local\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_inferred_local_endpoint_value_returned_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ReturnedLocalValue.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let surprise = {\n"
                "        let value = Endpoints.getBooks()\n"
                "        return value\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_inferred_local_factory_reference_invoked_and_returned_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ReturnedLocalFactory.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let surprise = {\n"
                "        let make = Endpoints.getBooks\n"
                "        return make()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_second_stored_binding_endpoint_closure_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/SecondStoredBinding.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct H {\n"
                "    static let debug = 1, surprise: Producer<Endpoint> = {\n"
                "        Endpoints.getBooks()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_unqualified_factory_reference_inside_endpoints_owner_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/Networking/Sources/Networking/UnqualifiedFactory.swift"
            ] = (
                "extension Endpoints {\n"
                "    static let surprise = getBooks\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_unqualified_factory_call_inside_endpoints_owner_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/Networking/Sources/Networking/UnqualifiedFactoryCall.swift"
            ] = (
                "extension Endpoints {\n"
                "    static let surprise = { getBooks() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_multiline_inferred_factory_reference_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/MultilineFactoryRef.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let surprise = Endpoints\n"
                "        .getBooks\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_generic_alias_producer_in_unrelated_production_source_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/DesignSystem/Sources/DesignSystem/ContractEscape.swift"
            ] = (
                "import Networking\n"
                "typealias DesignProducer<Value> = () -> Value\n"
                "enum ContractEscape {\n"
                "    static let surprise: DesignProducer<Endpoint> = {\n"
                "        Endpoints.getBooks()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_generic_non_endpoint_closure_alias_property_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericStringAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = @Sendable () -> Value\n"
                "struct H { static let debug: Producer<String> = { \"debug\" } }\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_endpoint_closure_parameter_with_non_endpoint_result_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/EndpointConsumerAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Consumer = (() -> Endpoint) -> String\n"
                "struct H { static let debug: Consumer = { _ in \"debug\" } }\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_same_module_member_alias_resolving_non_endpoint_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ConsumerNamespace.swift"
            ] = (
                "enum API {\n"
                "    typealias Consumer<Value> = () -> String\n"
                "}\n"
            ).encode("utf-8")
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/CrossFileConsumer.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let debug: API.Consumer<Endpoint> = { \"debug\" }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_function_generic_parameter_shadows_endpoint_alias_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericShadow.swift"
            ] = (
                "import Networking\n"
                "typealias Output = () -> Endpoint\n"
                "func debug<Output>() -> Output { fatalError() }\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_nearest_nested_generic_alias_resolving_non_endpoint_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NestedStringAlias.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct H {\n"
                "    typealias Producer<Value> = () -> String\n"
                "    static let debug: Producer<Endpoint> = { \"debug\" }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_local_direct_call_only_generic_endpoint_closure_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/LocalGenericClosure.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "func debugLocalClosure() {\n"
                "    let local: Producer<Endpoint> = { Endpoints.getBooks() }\n"
                "    _ = local()\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_nested_local_endpoint_closure_direct_call_discarded_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NestedLocalClosure.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let debug: () -> String = {\n"
                "        let local: () -> Endpoint = {\n"
                "            return Endpoints.getBooks()\n"
                "        }\n"
                "        _ = local()\n"
                "        return \"debug\"\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_nested_local_endpoint_function_direct_call_discarded_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NestedLocalFunction.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct H {\n"
                "    static let debug: () -> String = {\n"
                "        func local() -> Producer<Endpoint> {\n"
                "            { Endpoints.getBooks() }\n"
                "        }\n"
                "        _ = local()()\n"
                "        return \"debug\"\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_immediately_invoked_endpoint_closure_discarded_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ImmediateClosure.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let debug: () -> String = {\n"
                "        _ = ({ () -> Endpoint in return Endpoints.getBooks() })()\n"
                "        return \"debug\"\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_comparison_only_stored_closure_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ComparisonClosure.swift"
            ] = (
                "struct H { static let debug = { 1 < 2 } }\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_endpoint_side_effect_confined_to_property_observer_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ObserverSideEffect.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static var debug = \"debug\" {\n"
                "        didSet { _ = Endpoints.getBooks() }\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_discarded_endpoint_call_in_string_closure_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/DiscardedEndpoint.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "struct H {\n"
                "    static let debug: Producer<String> = {\n"
                "        _ = Endpoints.getBooks()\n"
                "        return \"debug\"\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_discarded_endpoint_call_in_inferred_string_closure_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/DiscardedInferredEndpoint.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let debug = {\n"
                "        _ = Endpoints.getBooks()\n"
                "        return \"debug\"\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_generic_alias_examples_in_comments_and_strings_pass(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericAliasText.swift"
            ] = (
                "// typealias Producer<T> = () -> T\n"
                "// static let surprise: Producer<Endpoint> = { Endpoints.getBooks() }\n"
                "struct AliasText {\n"
                "    static let ordinary = \"Factory<Endpoint> = Endpoints.getBooks\"\n"
                "    static let raw = #\"Factory<Endpoint> { Endpoints.getBooks() }\"#\n"
                "    static let multiline = \"\"\"\n"
                "    typealias Producer<T> = () -> T\n"
                "    static let surprise: Producer<Endpoint> = { Endpoints.getBooks() }\n"
                "    \"\"\"\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_private_endpoint_typealias_shadow_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/LocalAlias.swift"
            ] = (
                "private typealias Endpoint = String\n"
                'private func debugLabel() -> Endpoint { "debug" }\n'
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_private_endpoint_struct_shadow_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/LocalEndpoint.swift"
            ] = (
                "private struct Endpoint {}\n"
                "private func debugValue() -> Endpoint { Endpoint() }\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_nested_endpoint_struct_shadow_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NestedEndpoint.swift"
            ] = (
                "import Networking\n"
                "struct DebugNamespace {\n"
                "    struct Endpoint {}\n"
                "    func debugValue() -> Endpoint { Endpoint() }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_protocol_endpoint_requirements_are_not_producers(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/EndpointProtocol.swift"
            ] = (
                "import Networking\n"
                "protocol EndpointProviding {\n"
                "    var endpoint: Endpoint { get }\n"
                "    func makeEndpoint() -> Endpoint\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_computed_endpoint_property_with_local_did_set_name_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ComputedDidSet.swift"
            ] = (
                "import Networking\n"
                "struct ContractHolder {\n"
                "    static var surprise: Endpoint {\n"
                "        let didSet = false\n"
                "        _ = didSet\n"
                "        return Endpoints.getBooks()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(mutate, "all-source producer set|surprise")

    def test_scenario_outbox_body_construction_change_fails(self) -> None:
        path = (
            "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/"
            "ScenarioRepository.swift"
        )

        # W2-SURFACES (CL-109): the enqueue path is gone; the inert drainer's
        # body construction is the outbox body that remains to be witnessed.
        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "guard let bodyData = ticket.requestJSON.data(using: .utf8) else { continue }",
                'guard let bodyData = Optional(Data("{\\\"surprise\\\":true}".utf8)) else { continue }',
            )

        self.assert_sources_rejected(mutate, "request semantics.*syncPendingUploads")

    def test_scenario_outbox_persisted_payload_change_fails(self) -> None:
        path = (
            "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/"
            "ScenarioRepository.swift"
        )

        # W2-SURFACES (CL-109): no production path persists a ticket; a ticket
        # write re-added to submitScenario is a persisted-payload change.
        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                (
                    "let endpoint = try Endpoints.postScenario(bookId: bookId, "
                    "chapterNumber: chapterNumber, body: body)\n"
                ),
                (
                    "let endpoint = try Endpoints.postScenario(bookId: bookId, "
                    "chapterNumber: chapterNumber, body: body)\n"
                    '        _ = PendingScenarioUpload(localScenarioId: "x", bookId: bookId, '
                    'chapterNumber: chapterNumber, requestJSON: "{}")\n'
                ),
            )

        self.assert_sources_rejected(mutate, "request semantics.*syncPendingUploads")

    def test_scenario_submit_endpoint_handoff_change_fails(self) -> None:
        path = (
            "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/"
            "ScenarioRepository.swift"
        )

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                (
                    "let endpoint = try Endpoints.postScenario(bookId: bookId, "
                    "chapterNumber: chapterNumber, body: body)"
                ),
                "let endpoint = Endpoints.getBooks()",
            )

        self.assert_sources_rejected(mutate, "request semantics.*syncPendingUploads")

    def test_scenario_persisted_payload_assignment_change_fails(self) -> None:
        path = "Packages/Persistence/Sources/Persistence/PendingScenarioUpload.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                "self.requestJSON = requestJSON",
                'self.requestJSON = "{}"',
            )

        self.assert_sources_rejected(mutate, "request semantics.*syncPendingUploads")

    def test_analytics_encoder_strategy_change_fails(self) -> None:
        # Re-anchored by W4-SETTINGS-ANALYTICS (CL-067): the analytics body is
        # no longer a JSONEncoder batch in AnalyticsClient.swift; its date
        # encoding is the beacon's occurredAt in AnalyticsWireMapping.swift.
        path = "Packages/CoreKit/Sources/CoreKit/Analytics/AnalyticsWireMapping.swift"

        def mutate(candidate) -> None:
            self.replace_once(
                candidate,
                path,
                'object["occurredAt"] = record.timestamp.formatted(.iso8601)',
                'object["occurredAt"] = String(record.timestamp.timeIntervalSince1970)',
            )

        # Tightened by root grant S118 class A: only beacon-body drift can
        # match; the retired encoder error cannot.
        self.assert_sources_rejected(
            mutate,
            r"^current request semantics drifted for DefaultAnalyticsClient\.Path\.beacon "
            r"\(analytics-beacon\.post:defaultanalyticsclient-path-beacon\); ",
        )

    def test_duplicate_producer_becomes_ambiguous_and_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint.swift"

        def mutate(candidate) -> None:
            source = candidate[path].decode("utf-8")
            source += (
                "\nextension Endpoints {\n"
                "    static func getBooks() -> Endpoint {\n"
                "        Endpoint(method: .get, path: \"/book/books\")\n"
                "    }\n"
                "}\n"
            )
            candidate[path] = source.encode("utf-8")

        self.assert_sources_rejected(mutate, "ambiguous|getBooks")

    def test_removed_producer_fails(self) -> None:
        path = "Packages/Networking/Sources/Networking/Endpoint+Config.swift"

        def mutate(candidate) -> None:
            source = candidate[path].decode("utf-8")
            start = source.index("    public static func getIOSConfig")
            end = source.index("    }", start) + len("    }")
            candidate[path] = (source[:start] + source[end:]).encode("utf-8")

        self.assert_sources_rejected(mutate, "getIOSConfig|producer")

    def test_producer_source_path_move_fails(self) -> None:
        old_path = "Packages/Networking/Sources/Networking/Endpoint+Config.swift"
        new_path = "Packages/Networking/Sources/Networking/Endpoint+ConfigMoved.swift"

        def mutate(candidate) -> None:
            candidate[new_path] = candidate.pop(old_path)

        self.assert_sources_rejected(mutate, "source file is missing|producer")

    def test_operation_or_matrix_reassignment_fails(self) -> None:
        candidate = copy.deepcopy(self.mapping)
        record = next(
            item for item in candidate["records"]
            if item["operationId"] == "commitments.get"
        )
        record["matrixRowId"] = "catalog"
        mapping_bytes = (json.dumps(candidate, indent=2) + "\n").encode("utf-8")
        with self.assertRaisesRegex(
            drift.DriftError,
            "source mapping changed.*coordinated evidence regeneration",
        ):
            drift.compare_worktree_semantics(
                manifest=self.manifest,
                mapping_bytes=mapping_bytes,
                generator_bytes=self.generator_bytes,
                current_sources=self.sources,
                historical_sources=self.historical_sources,
            )

    def test_operation_reassignment_requires_mapping_regeneration(self) -> None:
        candidate = copy.deepcopy(self.mapping)
        record = next(
            item for item in candidate["records"]
            if item["operationId"] == "commitments.get"
        )
        record["operationId"] = "catalog.get"
        mapping_bytes = (json.dumps(candidate, indent=2) + "\n").encode("utf-8")
        with self.assertRaisesRegex(
            drift.DriftError,
            "source mapping changed.*coordinated evidence regeneration",
        ):
            drift.compare_worktree_semantics(
                manifest=self.manifest,
                mapping_bytes=mapping_bytes,
                generator_bytes=self.generator_bytes,
                current_sources=self.sources,
                historical_sources=self.historical_sources,
            )

    def test_generator_change_requires_coordinated_regeneration(self) -> None:
        with self.assertRaisesRegex(
            drift.DriftError,
            "inventory generator changed.*coordinated evidence regeneration",
        ):
            drift.compare_worktree_semantics(
                manifest=self.manifest,
                mapping_bytes=self.mapping_bytes,
                generator_bytes=self.generator_bytes + b"\n# canary\n",
                current_sources=self.sources,
                historical_sources=self.historical_sources,
            )

    def test_incremental_verifier_change_requires_policy_regeneration(self) -> None:
        with self.assertRaisesRegex(
            drift.DriftError,
            "incremental drift verifier changed.*policy regeneration",
        ):
            drift.assert_incremental_policy_lock(
                POLICY_PATH.read_bytes(),
                VERIFIER_PATH.read_bytes() + b"\n# canary\n",
            )

    def test_incremental_policy_declares_local_use_boundary(self) -> None:
        policy = json.loads(POLICY_PATH.read_text(encoding="utf-8"))
        classification = policy["classification"]
        self.assertIn("immediate syntactic callee", classification["localDirectInvocation"])
        self.assertIn("bare argument", classification["functionValueEscape"])
        self.assertEqual(classification["unsupportedOrAmbiguous"], "fail-closed")
        self.assertIn(
            "general Swift type-system",
            policy["verificationBoundary"]["doesNotClaim"],
        )

    def test_mapping_change_requires_coordinated_regeneration(self) -> None:
        with self.assertRaisesRegex(
            drift.DriftError,
            "source mapping changed.*coordinated evidence regeneration",
        ):
            drift.compare_worktree_semantics(
                manifest=self.manifest,
                mapping_bytes=self.mapping_bytes + b"\n",
                generator_bytes=self.generator_bytes,
                current_sources=self.sources,
                historical_sources=self.historical_sources,
            )

    def test_old_gate_rejects_but_incremental_gate_accepts_unrelated_view_change(self) -> None:
        with tempfile.TemporaryDirectory(
            prefix="chapterflow-ios-incremental-repro."
        ) as temporary:
            clone = Path(temporary) / "repo"
            subprocess.run(
                [
                    "git", "clone", "--quiet", "--shared", "--no-checkout",
                    str(REPO_ROOT), str(clone),
                ],
                check=True,
            )
            head = subprocess.run(
                ["git", "rev-parse", "HEAD"],
                cwd=REPO_ROOT,
                check=True,
                stdout=subprocess.PIPE,
                text=True,
            ).stdout.strip()
            subprocess.run(
                ["git", "checkout", "--quiet", "--detach", head],
                cwd=clone,
                check=True,
            )
            for relative_path in (
                Path(drift.INCREMENTAL_POLICY_PATH),
                Path(drift.INCREMENTAL_VERIFIER_PATH),
            ):
                destination = clone / relative_path
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.write_bytes((REPO_ROOT / relative_path).read_bytes())
            relative = (
                "Packages/LibraryFeature/Sources/LibraryFeature/Views/Components/"
                "BookCoverView.swift"
            )
            target = clone / relative
            source = target.read_text(encoding="utf-8")
            target.write_text(
                source.replace(
                    "            .accessibilityHidden(true)\n"
                    "    }\n\n"
                    "    // MARK: - Width-filling cover (editorial grid)\n",
                    "            .accessibilityHidden(true)\n"
                    "            .opacity(1)\n"
                    "    }\n\n"
                    "    // MARK: - Width-filling cover (editorial grid)\n",
                    1,
                ),
                encoding="utf-8",
            )
            input_paths = inventory.revision_generation_input_paths(
                clone,
                self.manifest["iosSourceRevision"],
            )
            with self.assertRaisesRegex(
                inventory.InventoryError,
                r"(?:production Swift path set differs from selected revision"
                r"|relevant worktree input differs from selected revision)",
            ):
                inventory.assert_worktree_matches_revision(
                    clone,
                    self.manifest["iosSourceRevision"],
                    input_paths,
                )
            drift.verify_current_worktree_semantics(
                clone,
                clone / MANIFEST_PATH.relative_to(REPO_ROOT),
            )

    def test_type_erased_endpoint_function_body_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/TypeErasedFunction.swift"
            ] = (
                "import Networking\n"
                "func surprise() -> Any { Endpoints.getBooks }\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_type_erased_endpoint_computed_property_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/TypeErasedProperty.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static var surprise: Any { Endpoints.getBooks }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_type_erased_endpoint_subscript_body_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/TypeErasedSubscript.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    subscript(index: Int) -> Any { Endpoints.getBooks }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*subscript",
        )

    def test_generic_type_erased_endpoint_closure_body_fails_closed(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/GenericTypeErasure.swift"
            ] = (
                "import Networking\n"
                "typealias Producer<Value> = () -> Value\n"
                "func surprise<Value>() -> Producer<Value> {\n"
                "    { Endpoints.getBooks() as! Value }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "Endpoint producer proof is incomplete.*surprise",
        )

    def test_multiline_trailing_endpoint_closure_initializer_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/TrailingClosureEscape.swift"
            ] = (
                "import Networking\n"
                "func retainUnknown<Value>(\n"
                "    _ value: @escaping () -> Value\n"
                ") -> () -> Value { value }\n"
                "struct H {\n"
                "    static let surprise = retainUnknown\n"
                "    {\n"
                "        Endpoints.getBooks()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise|"
            "Endpoint producer proof is incomplete.*surprise",
        )

    def test_nested_endpoint_function_direct_call_then_escape_fails_closed(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NestedFunctionEscape.swift"
            ] = (
                "import Networking\n"
                "func retainUnknown<Value>(_ value: Value) -> Value { value }\n"
                "struct H {\n"
                "    static let debug: () -> String = {\n"
                "        func local() -> Endpoint { Endpoints.getBooks() }\n"
                "        _ = local()\n"
                "        _ = retainUnknown(local)\n"
                "        return \"debug\"\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "nested Endpoint-producing function local has an unresolved escape",
        )

    def test_endpoint_factory_namespace_metatype_indirection_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NamespaceFactory.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let namespace = Endpoints.self\n"
                "    static let surprise = namespace.getBooks\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_local_endpoint_factory_namespace_metatype_escape_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/LocalNamespaceFactory.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let surprise = {\n"
                "        let namespace = Endpoints.self\n"
                "        return namespace.getBooks()\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_local_endpoint_factory_namespace_discarded_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/DiscardedNamespaceFactory.swift"
            ] = (
                "import Networking\n"
                "struct H {\n"
                "    static let debug: () -> String = {\n"
                "        let namespace = Endpoints.self\n"
                "        _ = namespace.getBooks()\n"
                "        return \"debug\"\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_preconcurrency_import_endpoint_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/AttributedImport.swift"
            ] = (
                "@preconcurrency import Networking\n"
                "func surprise() -> Endpoint { Endpoints.getBooks() }\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_access_level_import_endpoint_function_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/AccessImport.swift"
            ] = (
                "internal import Networking\n"
                "func surprise() -> Endpoint { Endpoints.getBooks() }\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_concrete_carrier_function_factory_escape_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ConcreteCarrierFunction.swift"
            ] = (
                "import Networking\n"
                "struct EndpointCarrier { let make: () -> Endpoint }\n"
                "func surprise() -> EndpointCarrier {\n"
                "    EndpointCarrier(make: Endpoints.getBooks)\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_concrete_carrier_computed_property_factory_escape_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ConcreteCarrierProperty.swift"
            ] = (
                "import Networking\n"
                "struct EndpointCarrier { let make: () -> Endpoint }\n"
                "struct H {\n"
                "    static var surprise: EndpointCarrier {\n"
                "        EndpointCarrier(make: Endpoints.getBooks)\n"
                "    }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_concrete_carrier_local_factory_escape_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/LocalCarrierFactory.swift"
            ] = (
                "import Networking\n"
                "struct EndpointCarrier { let make: () -> Endpoint }\n"
                "func surprise() -> EndpointCarrier {\n"
                "    let make = Endpoints.getBooks\n"
                "    return EndpointCarrier(make: make)\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "Endpoint producer proof is incomplete.*surprise|"
            "local Endpoint-producing binding make has an unresolved escape",
        )

    def test_concrete_carrier_nested_endpoint_closure_fails_closed(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/NestedCarrierClosure.swift"
            ] = (
                "import Networking\n"
                "struct EndpointCarrier { let make: () -> Endpoint }\n"
                "func surprise() -> EndpointCarrier {\n"
                "    EndpointCarrier(make: { Endpoints.getBooks() })\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "Endpoint producer proof is incomplete.*surprise|"
            "current all-source producer set differs.*surprise",
        )

    def test_concrete_response_consuming_endpoint_request_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/EndpointConsumer.swift"
            ] = (
                "import Networking\n"
                "struct Response {}\n"
                "func send(_ endpoint: Endpoint) -> Response { Response() }\n"
                "func debug() -> Response { send(Endpoints.getBooks()) }\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_local_factory_async_direct_invocation_inside_return_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/AsyncEndpointConsumer.swift"
            ] = (
                "import Networking\n"
                "struct Response {}\n"
                "func send(_ endpoint: Endpoint) async throws -> Response { Response() }\n"
                "func debug() async throws -> Response {\n"
                "    let make = Endpoints.getBooks\n"
                "    return try await send(make())\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_local_factory_direct_invocation_matrix_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/LocalFactoryConsumers.swift"
            ] = (
                "import Networking\n"
                "struct LocalFactoryResponse {}\n"
                "func sendSync(_ endpoint: Endpoint) -> LocalFactoryResponse { .init() }\n"
                "func sendAsync(_ endpoint: Endpoint) async throws -> LocalFactoryResponse { .init() }\n"
                "func exact() -> LocalFactoryResponse {\n"
                "    let construct = Endpoints.getBooks\n"
                "    return sendSync(construct())\n"
                "}\n"
                "func separateValue() async throws -> LocalFactoryResponse {\n"
                "    let construct = Endpoints.getBooks\n"
                "    let endpoint = construct()\n"
                "    return try await sendAsync(endpoint)\n"
                "}\n"
                "func parenthesized() -> LocalFactoryResponse {\n"
                "    let construct = Endpoints.getBooks\n"
                "    return sendSync((construct)())\n"
                "}\n"
                "func repeated(_ flag: Bool) -> LocalFactoryResponse {\n"
                "    let construct = Endpoints.getBooks\n"
                "    if flag { _ = construct() } else { _ = construct() }\n"
                "    _ = construct()\n"
                "    return sendSync(construct())\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_local_factory_endpoint_returning_wrapper_still_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/LocalFactoryWrapper.swift"
            ] = (
                "import Networking\n"
                "func wrapper() -> Endpoint {\n"
                "    let construct = Endpoints.getBooks\n"
                "    return construct()\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*wrapper",
        )

    def test_generic_identity_alias_endpoint_property_fails(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/IdentityEndpoint.swift"
            ] = (
                "import Networking\n"
                "typealias Identity<Value> = Value\n"
                "struct H {\n"
                "    static let surprise: Identity<Endpoint> =\n"
                "        unsafeBitCast(0, to: Endpoint.self)\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_rejected(
            mutate,
            "current all-source producer set differs.*surprise",
        )

    def test_generic_identity_alias_non_endpoint_property_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/IdentityString.swift"
            ] = (
                "typealias Identity<Value> = Value\n"
                "struct H { static let debug: Identity<String> = \"debug\" }\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_type_erased_callable_discarded_endpoint_side_effect_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ErasedSideEffect.swift"
            ] = (
                "import Networking\n"
                "func debug() -> Any {\n"
                "    _ = Endpoints.getBooks()\n"
                "    return \"debug\"\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_protocol_associatedtype_named_endpoint_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/AssociatedTypeShadow.swift"
            ] = (
                "import Networking\n"
                "protocol LocalProvider {\n"
                "    associatedtype Endpoint\n"
                "}\n"
                "extension LocalProvider {\n"
                "    static var debug: () -> Endpoint { { fatalError() } }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_extension_inherited_generic_parameter_named_endpoint_passes(self) -> None:
        def mutate(candidate) -> None:
            candidate[
                "Packages/LibraryFeature/Sources/LibraryFeature/ExtensionGenericShadow.swift"
            ] = (
                "import Networking\n"
                "struct GenericHolder<Endpoint> {}\n"
                "extension GenericHolder {\n"
                "    var debug: () -> Endpoint { { fatalError() } }\n"
                "}\n"
            ).encode("utf-8")

        self.assert_sources_accepted(mutate)

    def test_current_unmodified_worktree_passes(self) -> None:
        drift.verify_current_worktree_semantics(REPO_ROOT, MANIFEST_PATH)


class IOSLocalFunctionValueUseClassifierCanaries(unittest.TestCase):
    def assert_roles(
        self,
        source: str,
        expected: list[str],
        *,
        symbol: str = "construct",
    ) -> None:
        uses = drift._classify_local_function_value_uses(source, symbol)
        self.assertEqual([use.role for use in uses], expected)

    def test_immediate_callee_forms_are_direct_invocations(self) -> None:
        direct_sources = {
            "plain": "construct()",
            "try": "try construct()",
            "optional_try": "try? construct()",
            "forced_try": "try! construct()",
            "await": "await construct()",
            "try_await": "try await construct()",
            "nested_argument": "return send(construct())",
            "async_nested_argument": "return try await send(construct())",
            "local_result": "let endpoint = construct()\nreturn send(endpoint)",
            "parenthesized": "return send((construct)())",
        }
        for label, source in direct_sources.items():
            with self.subTest(label=label):
                self.assert_roles(source, ["direct_invocation"])

    def test_every_occurrence_must_be_a_direct_invocation(self) -> None:
        self.assert_roles(
            "_ = construct()\nlet first = construct()\nreturn send(construct())",
            ["direct_invocation"] * 3,
        )
        self.assert_roles(
            "if flag { construct() } else { return send(construct()) }",
            ["direct_invocation", "direct_invocation"],
        )
        self.assert_roles(
            "let count = 1\n"
            "if flag &&\n"
            "    otherFlag\n"
            "{\n"
            "    construct()\n"
            "}",
            ["direct_invocation"],
        )

    def test_bare_value_roles_fail_closed_as_escapes(self) -> None:
        escape_sources = {
            "bare_return": "return construct",
            "parenthesized_return": "return (construct)",
            "yield": "yield construct",
            "bare_argument": "consumeFactory(construct)",
            "member_storage": "self.factory = construct",
            "global_storage": "globalFactory = construct",
            "local_alias": "let other = construct",
            "collection": "let factories = [construct]",
            "tuple": "let pair = (construct, value)",
            "stored_capture": "escapingClosure = { construct() }",
            "returned_capture": "return { construct() }",
            "call_as_function": "construct.callAsFunction()",
            "returned_argument_then_call": "receiver(construct)()",
        }
        for label, source in escape_sources.items():
            with self.subTest(label=label):
                self.assert_roles(source, ["escape"])

    def test_labels_members_comments_and_strings_are_not_local_uses(self) -> None:
        self.assert_roles(
            "consume(construct: other)\n"
            "self.construct()\n"
            "// construct\n"
            "let text = \"construct\"\n",
            [],
        )

    def test_structural_role_does_not_depend_on_example_identifier(self) -> None:
        self.assert_roles(
            "return send(builder())",
            ["direct_invocation"],
            symbol="builder",
        )
        self.assert_roles(
            "consumeFactory(builder)",
            ["escape"],
            symbol="builder",
        )


class IOSComputedPropertyLetMemberCanaries(unittest.TestCase):
    """Root grant S118 class L: a `let` member is never a computed-property candidate.

    Synthetic in-memory sources call computed-property discovery directly. Every
    `var` shape keeps today's discovery and today's fail-closed message.
    """

    PATH = (
        "Packages/SocialFeature/Sources/SocialFeature/Views/Reflections/"
        "ClassLCanary.swift"
    )
    FACTORIES = frozenset({"getBooks", "getReflections"})
    # The member shape of ReflectionSaveFlow.swift: stored members with no
    # initializer, then a function that sends a mapped factory's Endpoint.
    HISTORY = (
        "\n"
        "    // MARK: - History\n"
        "\n"
        "    func history(bookId: String, chapterN: Int) async throws -> [ChapterReflection] {\n"
        "        let response: ReflectionsResponse = try await client.send(\n"
        "            Endpoints.getReflections(bookId: bookId, chapterN: chapterN)\n"
        "        )\n"
        "        return response.reflections\n"
        "    }\n"
    )

    def source(self, members: str) -> str:
        return "import Networking\nstruct ClassLCanary: Sendable {\n" + members + "}\n"

    def discover(self, members: str) -> list[tuple[str, int, int]]:
        source = self.source(members)
        sources = {self.PATH: source.encode("utf-8")}
        endpoint_types = drift._endpoint_type_names_by_path(sources)
        return drift._resolved_endpoint_computed_properties(
            source,
            self.PATH,
            resolver=drift._SwiftAliasResolver(sources, endpoint_types),
            endpoint_type_names=endpoint_types[self.PATH],
            endpoint_factory_names=set(self.FACTORIES),
        )

    def assert_discovered(self, members: str, expected: list[str]) -> None:
        self.assertEqual(
            [symbol for symbol, _, _ in self.discover(members)],
            expected,
        )

    def assert_computed_type_fails(
        self,
        members: str,
        *,
        symbol: str,
        line: int,
        reason: str,
    ) -> None:
        # Only computed-property discovery writes this alias and remediation.
        pattern = (
            "^Endpoint producer proof is incomplete: "
            + re.escape(f"path={self.PATH}; declaration={symbol}@line-{line}; ")
            + re.escape("alias=computed property type; reason=")
            + reason
            + re.escape(
                "; remediation=use a supported bounded computed property type "
                "and add mapping/evidence"
            )
            + "$"
        )
        with self.assertRaisesRegex(drift.DriftError, pattern):
            self.discover(members)

    def type_and_body(self, members: str, declaration: str) -> str:
        source = self.source(members)
        start = source.index(declaration) + len(declaration)
        computed = drift._computed_property_type_and_body(
            source,
            start,
            "class L canary",
        )
        self.assertIsNotNone(computed)
        return computed[0]

    def test_let_members_before_a_sending_function_are_not_computed(self) -> None:
        members = (
            "    let client: any APIClientProtocol\n"
            "    let outbox: ReflectionOutbox\n"
            "    let workPermit: SessionWorkPermit\n"
            + self.HISTORY
        )
        self.assert_discovered(members, [])
        for single in (
            "    let client: any APIClientProtocol\n",
            "    let outbox: ReflectionOutbox\n",
            "    public static let workPermit: SessionWorkPermit\n",
        ):
            with self.subTest(single=single):
                self.assert_discovered(single + self.HISTORY, [])

    def test_var_members_before_a_sending_function_still_fail_closed(self) -> None:
        members = (
            "    var client: any APIClientProtocol\n"
            "    var outbox: ReflectionOutbox\n"
            "    var workPermit: SessionWorkPermit\n"
            + self.HISTORY
        )
        self.assert_computed_type_fails(
            members,
            symbol="client",
            line=3,
            reason=re.escape(
                "unsupported trailing Swift type syntax: "
                "var outbox : ReflectionOutbox var workPermit : SessionWorkPermit"
            ),
        )
        self.assert_computed_type_fails(
            "    var workPermit: SessionWorkPermit\n" + self.HISTORY,
            symbol="workPermit",
            line=3,
            reason=re.escape(
                "unsupported trailing Swift type syntax: "
                "func history ( bookId : String , chapterN"
            ),
        )

    def test_let_before_var_does_not_hide_the_var_computed_property(self) -> None:
        self.assert_discovered(
            "    let client: any APIClientProtocol\n"
            "    var surprise: Endpoint\n"
            "    { Endpoints.getBooks() }\n",
            ["surprise"],
        )

    def test_var_endpoint_computed_property_on_one_line_is_discovered(self) -> None:
        self.assert_discovered(
            "    var surprise: Endpoint { Endpoints.getBooks() }\n",
            ["surprise"],
        )

    def test_var_brace_on_the_next_line_is_discovered(self) -> None:
        self.assert_discovered(
            "    var surprise: Endpoint\n"
            "    { Endpoints.getBooks() }\n",
            ["surprise"],
        )

    def test_var_function_type_split_over_lines_is_discovered(self) -> None:
        members = (
            "    var make: () async\n"
            "        throws -> Endpoint { { Endpoints.getBooks() } }\n"
        )
        self.assert_discovered(members, ["make"])
        self.assertEqual(
            self.type_and_body(members, "var make:"),
            "() async\n        throws -> Endpoint",
        )

    def test_var_type_continuations_are_not_cut_at_the_newline(self) -> None:
        cases = {
            "ampersand": (
                "    var surprise: any P\n"
                "        & EndpointProviding { Endpoints.getBooks() }\n",
                "any P\n        & EndpointProviding",
                ["surprise"],
            ),
            "member": (
                "    var surprise: Foo\n"
                "        .Bar { Endpoints.getBooks() }\n",
                "Foo\n        .Bar",
                [],
            ),
            "generic": (
                "    var surprise: Result<\n"
                "        Endpoint, Error> { .success(Endpoints.getBooks()) }\n",
                "Result<\n        Endpoint, Error>",
                ["surprise"],
            ),
        }
        for label, (members, type_source, discovered) in cases.items():
            with self.subTest(label=label):
                self.assertEqual(
                    self.type_and_body(members, "var surprise:"),
                    type_source,
                )
                self.assert_discovered(members, discovered)

    def test_var_unparseable_type_before_a_sending_function_fails(self) -> None:
        self.assert_computed_type_fails(
            "    var other: Foo<Bar\n" + self.HISTORY,
            symbol="other",
            line=3,
            reason=re.escape("expected '>' in Swift type"),
        )

    def test_var_one_line_invalid_declarations_fail(self) -> None:
        self.assert_computed_type_fails(
            "    var client: Foo var other: Bar { Endpoints.getBooks() }\n",
            symbol="client",
            line=3,
            reason=re.escape("unsupported trailing Swift type syntax: var other : Bar"),
        )

    def test_var_accessor_behind_conditional_compilation_fails(self) -> None:
        self.assert_computed_type_fails(
            "    var surprise: Endpoint\n"
            "    #if DEBUG\n"
            "    { Endpoints.getBooks() }\n"
            "    #endif\n",
            symbol="surprise",
            line=3,
            reason=re.escape("unsupported token '#' in Swift type"),
        )

    def test_type_parser_still_rejects_a_swallowed_declaration(self) -> None:
        with self.assertRaisesRegex(
            drift._TypeProofError,
            "^unsupported trailing Swift type syntax: ",
        ):
            drift._parse_swift_type(
                "any APIClientProtocol\n    let outbox: ReflectionOutbox"
            )

    def test_let_endpoint_stored_property_stays_with_the_stored_scan(self) -> None:
        source = self.source(
            "    static let surprise: Endpoint = Endpoints.getBooks()\n"
        )
        sources = {self.PATH: source.encode("utf-8")}
        endpoint_types = drift._endpoint_type_names_by_path(sources)
        stored = drift._resolved_endpoint_stored_properties(
            source,
            self.PATH,
            resolver=drift._SwiftAliasResolver(sources, endpoint_types),
            endpoint_type_names=endpoint_types[self.PATH],
            endpoint_factory_names=set(self.FACTORIES),
        )
        self.assertEqual([symbol for symbol, _, _ in stored], ["surprise"])
        self.assert_discovered(
            "    static let surprise: Endpoint = Endpoints.getBooks()\n",
            [],
        )


class IOSMemberStaticQueryCanaries(unittest.TestCase):
    """Root grant S118 class Q: a bare query NAME may name one literal member `static let`.

    Synthetic in-memory sources call `_request_context` (the changed function)
    directly. Every rejection asserts the class-Q reason, which no other path
    writes; shapes outside the bare single-use branch keep today's behaviour.
    """

    MODULE = "Packages/ClassQKit/Sources/ClassQKit"
    PATH = MODULE + "/Endpoint+ClassQ.swift"
    TYPE_PATH = MODULE + "/Endpoint.swift"
    OTHER_PATH = MODULE + "/Endpoint+Other.swift"
    DECLARATION = '    static let downloadPrefetchQuery = [URLQueryItem(name: "prefetch", value: "1")]\n'
    CHAPTER = (
        "    static func getChapterForDownload(bookId: String, chapterNumber: Int) -> Endpoint {\n"
        "        Endpoint(\n"
        "            method: .get,\n"
        "            path: \"/book/books/\\(bookId)/chapters/\\(chapterNumber)\",\n"
        "            query: downloadPrefetchQuery,\n"
        "            requiresAuth: true\n"
        "        )\n"
        "    }\n"
    )
    QUIZ = (
        "    static func getQuizForDownload(bookId: String, chapterNumber: Int) -> Endpoint {\n"
        "        Endpoint(\n"
        "            method: .get,\n"
        "            path: \"/book/books/\\(bookId)/chapters/\\(chapterNumber)/quiz\",\n"
        "            query: downloadPrefetchQuery,\n"
        "            requiresAuth: true\n"
        "        )\n"
        "    }\n"
    )
    PREFIX = (
        "request semantics cannot resolve local query downloadPrefetchQuery@getChapterForDownload; "
        "found 0 declarations; member static query rule (root grant S118 class Q) rejected it: "
    )
    TODAY = (
        "^request semantics cannot resolve local query downloadPrefetchQuery@getChapterForDownload; "
        "found 0 declarations$"
    )

    def source(
        self,
        *,
        declaration: str | None = None,
        chapter: str | None = None,
        before: str = "",
        after: str = "",
    ) -> str:
        return (
            "import Foundation\n\n"
            + before
            + "public extension Endpoints {\n\n"
            + (self.DECLARATION if declaration is None else declaration)
            + "\n"
            + (self.CHAPTER if chapter is None else chapter)
            + "\n"
            + self.QUIZ
            + "}\n"
            + after
        )

    def context(
        self,
        source: str,
        *,
        extra: dict[str, str] | None = None,
        with_type: bool = True,
        symbol: str = "getChapterForDownload",
    ) -> dict:
        files = {self.PATH: source}
        if with_type:
            files[self.TYPE_PATH] = "public enum Endpoints {}\n"
        files.update(extra or {})
        sources = {path: text.encode("utf-8") for path, text in files.items()}
        type_index, extension_index = drift._request_type_indexes(sources)
        parameters, body, arguments, generic_clause = drift._factory_parts(
            source,
            symbol,
            self.PATH,
        )
        return drift._request_context(
            arguments=arguments,
            parameters=parameters,
            body=body,
            producer_symbol=symbol,
            producer_source_path=self.PATH,
            producer_source=source,
            generic_clause=generic_clause,
            type_index=type_index,
            extension_index=extension_index,
        )

    def assert_rejected(self, source: str, reason: str, **kwargs) -> None:
        with self.assertRaisesRegex(
            drift.DriftError,
            "^" + re.escape(self.PREFIX) + reason + "$",
        ):
            self.context(source, **kwargs)

    def member_witness(self, source: str, **kwargs) -> dict:
        dependencies = self.context(source, **kwargs)["dependencies"]
        self.assertEqual(len(dependencies), 1)
        self.assertEqual(set(dependencies[0]), {"memberStaticQuery"})
        return dependencies[0]["memberStaticQuery"]

    # Accepted shapes.

    def test_literal_member_static_query_is_witnessed(self) -> None:
        witness = self.member_witness(self.source())
        self.assertEqual(witness["type"], "Endpoints")
        self.assertEqual(
            witness["declaration"],
            drift._canonical_swift_tokens(self.DECLARATION),
        )
        quiz = self.member_witness(self.source(), symbol="getQuizForDownload")
        self.assertEqual(quiz, witness)

    def test_member_static_query_value_and_name_changes_change_the_witness(self) -> None:
        base = self.member_witness(self.source())
        value = self.member_witness(
            self.source(declaration=self.DECLARATION.replace('value: "1"', 'value: "0"'))
        )
        name = self.member_witness(
            self.source(declaration=self.DECLARATION.replace('name: "prefetch"', 'name: "mode"'))
        )
        self.assertNotEqual(base, value)
        self.assertNotEqual(base, name)
        self.assertNotEqual(value, name)

    def test_member_static_query_nil_value_items_and_annotation_accepted(self) -> None:
        declaration = (
            "    private static let downloadPrefetchQuery: [URLQueryItem] = [\n"
            '        URLQueryItem(name: "prefetch", value: "1"),  // read-only mode\n'
            '        URLQueryItem(name: "flag", value: nil),\n'
            "    ]\n"
        )
        witness = self.member_witness(self.source(declaration=declaration))
        self.assertEqual(
            witness["declaration"],
            drift._canonical_swift_tokens(declaration),
        )

    def test_member_static_query_in_same_file_extension_or_type_accepted(self) -> None:
        extension = self.source(
            declaration="",
            after="\nextension Endpoints {\n" + self.DECLARATION + "}\n",
        )
        self.assertEqual(self.member_witness(extension)["type"], "Endpoints")
        declared_here = self.source(
            declaration="",
            before="public enum Endpoints {\n" + self.DECLARATION + "}\n\n",
        )
        self.assertEqual(
            self.member_witness(declared_here, with_type=False)["type"],
            "Endpoints",
        )

    def test_same_name_in_another_module_does_not_count(self) -> None:
        other = "Packages/OtherKit/Sources/OtherKit/Other.swift"
        witness = self.member_witness(
            self.source(),
            extra={other: "enum Other {\n" + self.DECLARATION + "}\n"},
        )
        self.assertEqual(witness["type"], "Endpoints")

    # Shapes outside the bare single-use branch keep today's behaviour.

    def test_tuple_shadow_in_the_body_raises_as_today(self) -> None:
        chapter = self.CHAPTER.replace(
            "        Endpoint(\n",
            "        let (downloadPrefetchQuery, _) = "
            '([URLQueryItem(name: "prefetch", value: "0")], 0)\n'
            "        return Endpoint(\n",
            1,
        )
        with self.assertRaisesRegex(drift.DriftError, self.TODAY):
            self.context(self.source(chapter=chapter))

    def test_closure_or_pattern_binding_in_the_body_raises_as_today(self) -> None:
        for binding in (
            "        for downloadPrefetchQuery in [[URLQueryItem]()] { _ = downloadPrefetchQuery }\n",
            "        if case let downloadPrefetchQuery? = Optional([URLQueryItem]()) {}\n",
            "        _ = { (downloadPrefetchQuery: [URLQueryItem]) in downloadPrefetchQuery }\n",
        ):
            with self.subTest(binding=binding):
                chapter = self.CHAPTER.replace(
                    "        Endpoint(\n",
                    binding + "        return Endpoint(\n",
                    1,
                )
                with self.assertRaisesRegex(drift.DriftError, self.TODAY):
                    self.context(self.source(chapter=chapter))

    def test_local_declaration_keeps_the_local_witness(self) -> None:
        chapter = self.CHAPTER.replace(
            "        Endpoint(\n",
            '        let downloadPrefetchQuery = [URLQueryItem(name: "prefetch", value: "0")]\n'
            "        return Endpoint(\n",
            1,
        )
        dependencies = self.context(self.source(chapter=chapter))["dependencies"]
        self.assertEqual(len(dependencies), 1)
        self.assertEqual(set(dependencies[0]), {"declaration", "mutations"})

    def test_parameter_query_is_not_resolved(self) -> None:
        chapter = self.CHAPTER.replace(
            "chapterNumber: Int) -> Endpoint",
            "chapterNumber: Int, downloadPrefetchQuery: [URLQueryItem]) -> Endpoint",
            1,
        )
        self.assertEqual(self.context(self.source(chapter=chapter))["dependencies"], [])

    def test_qualified_reference_is_not_resolved_by_class_q(self) -> None:
        # Disclosed gap (grant S118 class Q): Self.- and type-qualified
        # references stay token-only, exactly as before the grant.
        for qualifier in ("Self.", "Endpoints."):
            with self.subTest(qualifier=qualifier):
                chapter = self.CHAPTER.replace(
                    "query: downloadPrefetchQuery,",
                    f"query: {qualifier}downloadPrefetchQuery,",
                )
                context = self.context(self.source(chapter=chapter))
                self.assertEqual(context["dependencies"], [])
                self.assertEqual(
                    context["arguments"]["query"],
                    drift._canonical_swift_tokens(f"{qualifier}downloadPrefetchQuery"),
                )

    def test_composite_query_is_not_accepted_on_the_static(self) -> None:
        chapter = self.CHAPTER.replace(
            "query: downloadPrefetchQuery,",
            "query: downloadPrefetchQuery + extraItems,",
        )
        context = self.context(self.source(chapter=chapter), symbol="getChapterForDownload")
        self.assertEqual(context["dependencies"], [])
        # The same composite elsewhere in the module is another unqualified use.
        after = (
            "\nfunc composite(extraItems: [URLQueryItem]) -> Endpoint {\n"
            '    Endpoint(method: .get, path: "/x", query: downloadPrefetchQuery + extraItems)\n'
            "}\n"
        )
        self.assert_rejected(
            self.source(after=after),
            re.escape(
                "found 2 declarations or other unqualified uses of downloadPrefetchQuery in "
                f"{self.MODULE} besides Endpoint query arguments; exactly one in {self.PATH} "
                "is required"
            ),
        )

    # Rule conditions and near misses: each rejected with its class-Q reason.

    def test_static_var_rejected(self) -> None:
        self.assert_rejected(
            self.source(declaration=self.DECLARATION.replace("static let", "static var")),
            re.escape("the declaration of downloadPrefetchQuery is not a plain static let"),
        )

    def test_computed_static_var_rejected(self) -> None:
        declaration = (
            "    static var downloadPrefetchQuery: [URLQueryItem] { "
            '[URLQueryItem(name: "prefetch", value: "1")] }\n'
        )
        self.assert_rejected(
            self.source(declaration=declaration),
            re.escape("the declaration of downloadPrefetchQuery is not a plain static let"),
        )

    def test_instance_let_attribute_and_multi_binding_rejected(self) -> None:
        for declaration in (
            '    let downloadPrefetchQuery = [URLQueryItem(name: "prefetch", value: "1")]\n',
            '    @MainActor static let downloadPrefetchQuery = [URLQueryItem(name: "prefetch", value: "1")]\n',
            '    nonisolated(unsafe) static let downloadPrefetchQuery = [URLQueryItem(name: "prefetch", value: "1")]\n',
            '    static let other = 1, downloadPrefetchQuery = [URLQueryItem(name: "prefetch", value: "1")]\n',
        ):
            with self.subTest(declaration=declaration):
                self.assert_rejected(
                    self.source(declaration=declaration),
                    re.escape("the declaration of downloadPrefetchQuery is not a plain static let"),
                )

    def test_non_literal_initializer_rejected(self) -> None:
        reason = re.escape(
            "the initializer of downloadPrefetchQuery is not an array literal of "
            'URLQueryItem(name: "<literal>", value: "<literal>" | nil)'
        )
        for initializer in (
            "makePrefetch()",
            "Config.prefetchItems",
            "[]",
            '[URLQueryItem(name: "prefetch", value: flag)]',
            '[URLQueryItem(name: "prefetch", value: "\\(flag)")]',
            '[URLQueryItem(name: "prefetch", value: #"1"#)]',
            '[URLQueryItem(name: prefetchName, value: "1")]',
            '[URLQueryItem(name: "prefetch", value: "1"), extra]',
            '[URLQueryItem(name: "prefetch", value: "1")].reversed()',
            '[.init(name: "prefetch", value: "1")]',
        ):
            with self.subTest(initializer=initializer):
                self.assert_rejected(
                    self.source(
                        declaration=f"    static let downloadPrefetchQuery = {initializer}\n"
                    ),
                    reason,
                )

    def test_initializer_continuation_rejected(self) -> None:
        reason = re.escape(
            "the declaration of downloadPrefetchQuery continues past its literal initializer"
        )
        for continuation in (
            "        + extraItems\n",
            "        .reversed()\n",
            "        ?? []\n",
            "        as [URLQueryItem]\n",
        ):
            with self.subTest(continuation=continuation):
                self.assert_rejected(
                    self.source(declaration=self.DECLARATION + continuation),
                    reason,
                )

    def test_second_declaration_rejected(self) -> None:
        reason = re.escape(
            "found 2 declarations or other unqualified uses of downloadPrefetchQuery in "
            f"{self.MODULE} besides Endpoint query arguments; exactly one in {self.PATH} "
            "is required"
        )
        second = '    static let downloadPrefetchQuery = [URLQueryItem(name: "prefetch", value: "0")]\n'
        cases = {
            "another same-file extension": {
                "after": "\nextension Endpoints {\n" + second + "}\n",
            },
            "nested type": {
                "after": "\nextension Endpoints {\n    enum Nested {\n" + second + "    }\n}\n",
            },
            "module-scope global": {
                "before": 'let downloadPrefetchQuery = [URLQueryItem(name: "prefetch", value: "0")]\n\n',
            },
            "other file of the module": {
                "extra": {self.OTHER_PATH: "extension Endpoints {\n" + second + "}\n"},
            },
            "other type in another file": {
                "extra": {self.OTHER_PATH: "struct Unrelated {\n" + second + "}\n"},
            },
            "if-else variants": {
                "before": "",
                "declaration": "#if DEBUG\n" + second + "#else\n" + self.DECLARATION + "#endif\n",
            },
            "use inside a string": {
                "after": 'let label = "\\(downloadPrefetchQuery)"\n',
            },
        }
        for label, parts in cases.items():
            with self.subTest(case=label):
                extra = parts.get("extra")
                source = self.source(
                    declaration=parts.get("declaration"),
                    before=parts.get("before", ""),
                    after=parts.get("after", ""),
                )
                self.assert_rejected(source, reason, extra=extra)

    def test_declaration_only_in_another_file_rejected(self) -> None:
        self.assert_rejected(
            self.source(declaration=""),
            re.escape(
                "found 1 declarations or other unqualified uses of downloadPrefetchQuery in "
                f"{self.MODULE} besides Endpoint query arguments; exactly one in {self.PATH} "
                "is required"
            ),
            extra={self.OTHER_PATH: "extension Endpoints {\n" + self.DECLARATION + "}\n"},
        )

    def test_declaration_under_conditional_compilation_rejected(self) -> None:
        self.assert_rejected(
            self.source(declaration="#if DEBUG\n" + self.DECLARATION + "#endif\n"),
            re.escape("the declaration of downloadPrefetchQuery is under #if"),
        )

    def test_declaration_outside_the_factory_type_rejected(self) -> None:
        reason = re.escape(
            "downloadPrefetchQuery is not declared as a direct member of Endpoints or of a "
            "same-file extension of Endpoints"
        )
        cases = (
            {"declaration": "", "after": "\nenum Other {\n" + self.DECLARATION + "}\n"},
            {"declaration": "    enum Nested {\n" + self.DECLARATION + "    }\n"},
            {"declaration": "", "after": "\nextension Endpoints.Nested {\n" + self.DECLARATION + "}\n"},
        )
        for parts in cases:
            with self.subTest(parts=parts):
                self.assert_rejected(self.source(**parts), reason)

    def test_factory_type_outside_the_module_rejected(self) -> None:
        self.assert_rejected(
            self.source(),
            re.escape(
                f"the factory's type Endpoints is not a struct, enum or class of {self.MODULE}"
            ),
            with_type=False,
        )

    def test_factory_not_a_direct_member_of_a_top_level_type_rejected(self) -> None:
        source = (
            "import Foundation\n\npublic extension Endpoints {\n"
            + self.DECLARATION
            + "    enum Inner {\n"
            + self.CHAPTER
            + "    }\n}\n"
        )
        self.assert_rejected(
            source,
            re.escape("the factory is not a direct member of a top-level type or extension"),
        )

    def test_factory_body_not_unique_rejected(self) -> None:
        source = self.source().replace("/chapters/\\(chapterNumber)/quiz", "/chapters/\\(chapterNumber)")
        self.assert_rejected(
            source,
            re.escape("the factory body is not unique in its source file"),
        )

    def test_instance_method_producer_rejected(self) -> None:
        source = (
            "import Foundation\n\npublic struct Sender {\n"
            + self.DECLARATION
            + "    func send() -> Endpoint {\n"
            '        Endpoint(method: .get, path: "/x", query: downloadPrefetchQuery)\n'
            "    }\n}\n"
        )
        sources = {self.PATH: source.encode("utf-8")}
        type_index, extension_index = drift._request_type_indexes(sources)
        opening = source.index("{", source.index("func send"))
        body = source[opening:source.index("    }\n}", opening) + 5]
        with self.assertRaisesRegex(
            drift.DriftError,
            "^"
            + re.escape(
                "request semantics cannot resolve local query downloadPrefetchQuery@Sender.send; "
                "found 0 declarations; member static query rule (root grant S118 class Q) "
                "rejected it: the producer is not a static func"
            )
            + "$",
        ):
            drift._request_context(
                arguments={"method": ".get", "path": '"/x"', "query": "downloadPrefetchQuery"},
                parameters="()",
                body=body,
                producer_symbol="Sender.send",
                producer_source_path=self.PATH,
                producer_source=source,
                generic_clause="",
                type_index=type_index,
                extension_index=extension_index,
            )


class IOSAnalyticsBeaconBodyCanaries(unittest.TestCase):
    """Root grant S118 class A: the analytics beacon body is witnessed on its CL-067 shape.

    Synthetic in-memory CoreKit sources call `_analytics_request_witnesses`
    (the changed function) directly. Every rejection asserts the class-A
    reason, which no other path writes; every body-deciding edit must change
    the witness (so the worktree layer reports drift); log lines do not.
    """

    MODULE = "Packages/CoreKit/Sources/CoreKit"
    CLIENT_PATH = inventory.ANALYTICS_SOURCE_PATH
    WIRE_PATH = MODULE + "/Analytics/AnalyticsWireMapping.swift"
    EVENT_PATH = MODULE + "/Analytics/AnalyticsEvent.swift"
    SURFACE_PATH = MODULE + "/Analytics/AnalyticsCollectionInventory.swift"
    QUEUE_PATH = MODULE + "/Analytics/DiskQueue.swift"
    OTHER_PATH = MODULE + "/Analytics/AnalyticsLegacy.swift"
    PREFIX = "analytics beacon request proof (root grant S118 class A) failed: "
    CLIENT = (
        "import Foundation\n\n"
        "public protocol AnalyticsTransport: Sendable {\n"
        "    func send(path: String, payload: Data) async throws\n"
        "}\n\n"
        "public actor DefaultAnalyticsClient {\n"
        "    /// The one analytics route (``AnalyticsWireMapping``).\n"
        "    enum Path {\n"
        '        static let beacon = "/book/me/analytics/beacon"\n'
        "    }\n\n"
        "    private let transport: AnalyticsTransport\n"
        "    private let log = AppLog(category: .analytics)\n\n"
        "    public init(transport: AnalyticsTransport) {\n"
        "        self.transport = transport\n"
        "    }\n\n"
        "    func canRecord(name: String, properties: [String: String]) -> Bool {\n"
        "        AnalyticsWireMapping.canMap(name: name, properties: properties)\n"
        "    }\n\n"
        "    private func deliver(_ snapshot: [QueuedAnalyticsEvent]) async {\n"
        "        for queued in snapshot {\n"
        "            switch AnalyticsWireMapping.body(for: queued.signal) {\n"
        "            case .failure:\n"
        '                log.error("queued analytics record has no deployed request; discarded")\n'
        "            case .success(let body):\n"
        "                switch await sendMapped(body) {\n"
        "                case .delivered:\n"
        '                    log.info("analytics event delivered")\n'
        "                case .retained:\n"
        '                    log.error("analytics delivery retained the queue")\n'
        "                    return\n"
        "                }\n"
        "            }\n"
        "        }\n"
        "    }\n\n"
        "    enum SendOutcome {\n"
        "        case delivered, retained\n"
        "    }\n\n"
        "    func sendMapped(_ body: Data) async -> SendOutcome {\n"
        "        do {\n"
        "            try await transport.send(path: Path.beacon, payload: body)\n"
        "            return .delivered\n"
        "        } catch {\n"
        "            return .retained\n"
        "        }\n"
        "    }\n"
        "}\n\n"
        "public struct URLSessionAnalyticsTransport: AnalyticsTransport {\n"
        "    private let baseURL: URL\n"
        "    private let session: URLSession\n\n"
        "    public func send(path: String, payload: Data) async throws {\n"
        "        var request = URLRequest(url: baseURL.appending(path: path))\n"
        '        request.httpMethod = "POST"\n'
        "        request.httpBody = payload\n"
        "        _ = try await session.data(for: request)\n"
        "    }\n"
        "}\n"
    )
    WIRE = (
        "import Foundation\n\n"
        "public enum AnalyticsBeaconType: String, Sendable {\n"
        '    case sessionContext = "session_context"\n'
        "    case navigation\n"
        "}\n\n"
        "enum AnalyticsWireMapping {\n"
        "    static let signalsByName: [String: AnalyticsCollectionSurface.Signal] = Dictionary(\n"
        "        AnalyticsCollectionSurface.optionalAnalytics.map { ($0.name, $0) },\n"
        "        uniquingKeysWith: { first, _ in first }\n"
        "    )\n\n"
        "    static func body(for record: AnalyticsSignalRecord) -> Result<Data, Error> {\n"
        "        guard let signal = signalsByName[record.name], let type = signal.beaconType else {\n"
        "            return .failure(MappingError.unknown)\n"
        "        }\n"
        "        var object: [String: String] = record.properties\n"
        '        object["type"] = type.rawValue\n'
        '        object["event"] = record.name\n'
        '        object["occurredAt"] = record.timestamp.formatted(.iso8601)\n'
        "        return Result { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }\n"
        "    }\n\n"
        "    static func canMap(name: String, properties: [String: String]) -> Bool {\n"
        "        signalsByName[name] != nil\n"
        "    }\n"
        "}\n\n"
        "extension AnalyticsEvent {\n"
        "    var beaconType: AnalyticsBeaconType? {\n"
        "        switch self {\n"
        "        case .chapterOpened: return .navigation\n"
        "        case .appOpen: return .sessionContext\n"
        "        }\n"
        "    }\n"
        "}\n"
    )
    EVENT = (
        "public enum AnalyticsEvent: Sendable, Equatable {\n"
        "    case appOpen\n"
        "    case chapterOpened(bookId: String)\n\n"
        "    public var name: String {\n"
        "        switch self {\n"
        '        case .appOpen: return "app_open"\n'
        '        case .chapterOpened: return "chapter_opened"\n'
        "        }\n"
        "    }\n\n"
        '    public static let funnelSurface: [AnalyticsEvent] = [.appOpen, .chapterOpened(bookId: "")]\n\n'
        "    public var properties: [String: String] {\n"
        "        switch self {\n"
        "        case .appOpen: return [:]\n"
        '        case .chapterOpened(let bookId): return ["bookId": bookId]\n'
        "        }\n"
        "    }\n"
        "}\n"
    )
    SURFACE = (
        "public enum AnalyticsCollectionSurface {\n"
        "    public struct Signal: Sendable, Equatable {\n"
        "        public let name: String\n"
        "        public let fields: [String]\n"
        "        public let beaconType: AnalyticsBeaconType?\n"
        "    }\n\n"
        "    public static let customAndBeaconSignals: [Signal] = [\n"
        '        Signal(name: "app_background", fields: [], beaconType: .sessionContext)\n'
        "    ]\n\n"
        "    public static var optionalAnalytics: [Signal] {\n"
        "        let funnel = AnalyticsEvent.funnelSurface.map { event in\n"
        "            Signal(name: event.name, fields: Array(event.properties.keys), beaconType: event.beaconType)\n"
        "        }\n"
        "        return funnel + customAndBeaconSignals\n"
        "    }\n"
        "}\n"
    )
    QUEUE = (
        "import Foundation\n\n"
        "struct AnalyticsSignalRecord: Codable, Sendable, Equatable {\n"
        "    let name: String\n"
        "    let properties: [String: String]\n"
        "    let timestamp: Date\n"
        "}\n\n"
        "struct QueuedAnalyticsEvent: Codable, Sendable, Equatable {\n"
        "    let id: UUID\n"
        "    let signal: AnalyticsSignalRecord\n"
        "}\n"
    )

    def files(self) -> dict[str, str]:
        return {
            self.CLIENT_PATH: self.CLIENT,
            self.WIRE_PATH: self.WIRE,
            self.EVENT_PATH: self.EVENT,
            self.SURFACE_PATH: self.SURFACE,
            self.QUEUE_PATH: self.QUEUE,
        }

    @staticmethod
    def edit(files: dict[str, str], path: str, old: str, new: str) -> dict[str, str]:
        if files[path].count(old) != 1:
            raise AssertionError(f"expected exactly one class-A fixture target in {path}: {old}")
        changed = dict(files)
        changed[path] = files[path].replace(old, new, 1)
        return changed

    @staticmethod
    def witness_of(files: dict[str, str]) -> dict:
        sources = {path: text.encode("utf-8") for path, text in files.items()}
        type_index, extension_index = drift._request_type_indexes(sources)
        return drift._analytics_request_witnesses(
            files[inventory.ANALYTICS_SOURCE_PATH],
            type_index,
            extension_index,
        )

    def assert_rejected(self, files: dict[str, str], reason: str) -> None:
        with self.assertRaisesRegex(drift.DriftError, "^" + re.escape(self.PREFIX) + reason + "$"):
            self.witness_of(files)

    def assert_witness_changes(self, path: str, old: str, new: str) -> None:
        files = self.files()
        self.assertNotEqual(self.witness_of(files), self.witness_of(self.edit(files, path, old, new)))

    def assert_witness_kept(self, path: str, old: str, new: str) -> None:
        files = self.files()
        self.assertEqual(self.witness_of(files), self.witness_of(self.edit(files, path, old, new)))

    @staticmethod
    def real_files() -> dict[str, str]:
        root = REPO_ROOT / "Packages/CoreKit/Sources/CoreKit"
        return {
            str(path.relative_to(REPO_ROOT)): path.read_text(encoding="utf-8")
            for path in sorted(root.rglob("*.swift"))
        }

    # Accepted shapes and what the witness holds.

    def test_fixture_beacon_body_is_witnessed(self) -> None:
        witness = self.witness_of(self.files())
        self.assertEqual(set(witness), {"beacon"})
        beacon = witness["beacon"]
        self.assertEqual(set(beacon), {"parameters", "producerCalls", "transport", "beaconBody"})
        self.assertNotIn("encoder", beacon["transport"])
        self.assertEqual(
            beacon["beaconBody"]["caller"],
            {
                "subject": drift._canonical_swift_tokens(
                    "switch AnalyticsWireMapping.body(for: queued.signal)"
                ),
                "pattern": drift._canonical_swift_tokens("case .success(let body):"),
                "call": drift._canonical_swift_tokens("sendMapped(body)"),
            },
        )
        self.assertEqual(
            set(beacon["beaconBody"]["declarations"]),
            {
                "AnalyticsWireMapping",
                "AnalyticsBeaconType",
                "AnalyticsCollectionSurface",
                "AnalyticsEvent",
                "AnalyticsSignalRecord",
            },
        )
        self.assertEqual(
            beacon["beaconBody"]["declarations"]["AnalyticsEvent"]["extensions"],
            [drift._canonical_swift_tokens(self.WIRE[self.WIRE.index("extension AnalyticsEvent"):].rstrip())],
        )

    def test_real_corekit_analytics_sources_are_witnessed(self) -> None:
        beacon = self.witness_of(self.real_files())["beacon"]
        self.assertEqual(
            beacon["producerCalls"],
            [drift._canonical_swift_tokens("transport.send(path: Path.beacon, payload: body)")],
        )
        self.assertEqual(
            beacon["beaconBody"]["caller"]["pattern"],
            drift._canonical_swift_tokens("case .success(let body):"),
        )
        self.assertEqual(
            {name: item["path"] for name, item in beacon["beaconBody"]["declarations"].items()},
            {
                "AnalyticsWireMapping": self.WIRE_PATH,
                "AnalyticsBeaconType": self.WIRE_PATH,
                "AnalyticsCollectionSurface": self.SURFACE_PATH,
                "AnalyticsEvent": self.EVENT_PATH,
                "AnalyticsSignalRecord": self.QUEUE_PATH,
            },
        )

    def test_real_wire_key_rename_changes_witness(self) -> None:
        files = self.real_files()
        changed = self.edit(files, self.WIRE_PATH, 'object["event"] = record.name', 'object["name"] = record.name')
        self.assertNotEqual(self.witness_of(files), self.witness_of(changed))

    def test_real_event_name_rename_changes_witness(self) -> None:
        files = self.real_files()
        changed = self.edit(
            files,
            self.EVENT_PATH,
            'case .chapterOpened: return "chapter_opened"',
            'case .chapterOpened: return "chapter_open"',
        )
        self.assertNotEqual(self.witness_of(files), self.witness_of(changed))

    def test_deliver_log_lines_and_comments_keep_the_witness(self) -> None:
        self.assert_witness_kept(
            self.CLIENT_PATH,
            'log.error("analytics delivery retained the queue")',
            'log.error("analytics delivery held the queue")',
        )
        self.assert_witness_kept(
            self.CLIENT_PATH,
            'log.error("queued analytics record has no deployed request; discarded")',
            'log.error("queued analytics record dropped")',
        )
        self.assert_witness_kept(
            self.CLIENT_PATH,
            "    /// The one analytics route (``AnalyticsWireMapping``).\n",
            "    /// The beacon route.\n",
        )

    def test_decoy_encoder_does_not_hide_a_body_change(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "    private let transport: AnalyticsTransport\n",
            "    private let transport: AnalyticsTransport\n    private let encoder = JSONEncoder()\n",
        )
        renamed = self.edit(files, self.WIRE_PATH, 'object["event"] = record.name', 'object["name"] = record.name')
        self.assertNotEqual(self.witness_of(files), self.witness_of(renamed))

    # Every edit that decides the body bytes is drift.

    def test_wire_key_rename_changes_witness(self) -> None:
        self.assert_witness_changes(self.WIRE_PATH, 'object["event"] = record.name', 'object["name"] = record.name')

    def test_occurred_at_format_change_changes_witness(self) -> None:
        self.assert_witness_changes(
            self.WIRE_PATH,
            'object["occurredAt"] = record.timestamp.formatted(.iso8601)',
            'object["occurredAt"] = String(record.timestamp.timeIntervalSince1970)',
        )

    def test_event_name_rename_changes_witness(self) -> None:
        self.assert_witness_changes(
            self.EVENT_PATH,
            'case .chapterOpened: return "chapter_opened"',
            'case .chapterOpened: return "chapter_open"',
        )

    def test_event_properties_change_changes_witness(self) -> None:
        self.assert_witness_changes(self.EVENT_PATH, 'return ["bookId": bookId]', 'return ["book": bookId]')

    def test_funnel_surface_change_changes_witness(self) -> None:
        self.assert_witness_changes(
            self.EVENT_PATH,
            '[.appOpen, .chapterOpened(bookId: "")]',
            "[.appOpen]",
        )

    def test_beacon_type_extension_change_changes_witness(self) -> None:
        self.assert_witness_changes(
            self.WIRE_PATH,
            "case .chapterOpened: return .navigation",
            "case .chapterOpened: return .sessionContext",
        )

    def test_beacon_type_raw_value_change_changes_witness(self) -> None:
        self.assert_witness_changes(
            self.WIRE_PATH,
            'case sessionContext = "session_context"',
            'case sessionContext = "session"',
        )

    def test_collection_surface_changes_change_witness(self) -> None:
        self.assert_witness_changes(
            self.SURFACE_PATH,
            'Signal(name: "app_background", fields: [], beaconType: .sessionContext)',
            'Signal(name: "app_background", fields: ["reason"], beaconType: .sessionContext)',
        )
        self.assert_witness_changes(
            self.SURFACE_PATH,
            "        return funnel + customAndBeaconSignals\n",
            "        return funnel\n",
        )

    def test_signal_record_change_changes_witness(self) -> None:
        self.assert_witness_changes(self.QUEUE_PATH, "    let timestamp: Date\n", "    let timestamp: String\n")

    def test_switch_subject_argument_change_changes_witness(self) -> None:
        self.assert_witness_changes(
            self.CLIENT_PATH,
            "AnalyticsWireMapping.body(for: queued.signal)",
            "AnalyticsWireMapping.body(for: queued.legacySignal)",
        )

    # (i) The send function and its single transport send.

    def test_labeled_or_retyped_body_parameter_fails(self) -> None:
        reason = re.escape("sendMapped must take exactly one unlabeled Data body parameter")
        for new in (
            "func sendMapped(body: Data)",
            "func sendMapped(_ body: [UInt8])",
            "func sendMapped(_ body: Data, _ extra: Data)",
        ):
            with self.subTest(new=new):
                files = self.edit(self.files(), self.CLIENT_PATH, "func sendMapped(_ body: Data)", new)
                self.assert_rejected(files, reason)

    def test_send_of_another_payload_or_path_fails(self) -> None:
        for new in (
            "transport.send(path: Path.beacon, payload: Data())",
            'transport.send(path: "/book/me/analytics/track", payload: body)',
            "transport.send(payload: body, path: Path.beacon)",
        ):
            with self.subTest(new=new):
                files = self.edit(
                    self.files(),
                    self.CLIENT_PATH,
                    "transport.send(path: Path.beacon, payload: body)",
                    new,
                )
                self.assert_rejected(
                    files,
                    re.escape(
                        "sendMapped must make exactly one transport.send(path: Path.beacon, "
                        "payload: body); found 1 transport sends"
                    ),
                )

    def test_second_send_in_send_function_fails(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "            return .delivered\n        } catch {",
            "            try await transport.send(path: Path.beacon, payload: body)\n"
            "            return .delivered\n        } catch {",
        )
        self.assert_rejected(
            files,
            re.escape(
                "sendMapped must make exactly one transport.send(path: Path.beacon, "
                "payload: body); found 2 transport sends"
            ),
        )

    def test_rebinding_body_in_send_function_fails(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "        do {\n            try await transport.send",
            "        do {\n            let body = Data()\n            try await transport.send",
        )
        self.assert_rejected(
            files,
            re.escape("sendMapped must use its body parameter only in its transport send; found 2 mentions"),
        )

    def test_shadowing_transport_or_path_in_send_function_fails(self) -> None:
        for name, line in (
            ("transport", "            let transport = LegacyTransport()\n"),
            ("Path", "            enum Path { static let beacon = \"/book/me/analytics/track\" }\n"),
        ):
            with self.subTest(name=name):
                files = self.edit(
                    self.files(),
                    self.CLIENT_PATH,
                    "        do {\n            try await transport.send",
                    "        do {\n" + line + "            try await transport.send",
                )
                self.assert_rejected(
                    files,
                    re.escape(f"sendMapped must use {name} only in its transport send; found 2 mentions"),
                )

    def test_transport_send_in_another_client_function_fails(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "    enum SendOutcome {",
            "    func sendTrack(_ data: Data) async throws {\n"
            '        try await transport.send(path: "/book/me/analytics/track", payload: data)\n'
            "    }\n\n"
            "    enum SendOutcome {",
        )
        self.assert_rejected(
            files,
            re.escape(
                "the analytics transport send must occur only in sendMapped; found [2, 2] "
                "transport.send and .send(path:) sites in the client file and 0 in other CoreKit declarations"
            ),
        )

    def test_renamed_transport_send_in_client_fails(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "    enum SendOutcome {",
            "    func sendTrack(_ data: Data, via sink: AnalyticsTransport) async throws {\n"
            '        try await sink.send(path: "/book/me/analytics/track", payload: data)\n'
            "    }\n\n"
            "    enum SendOutcome {",
        )
        self.assert_rejected(
            files,
            re.escape(
                "the analytics transport send must occur only in sendMapped; found [1, 2] "
                "transport.send and .send(path:) sites in the client file and 0 in other CoreKit declarations"
            ),
        )

    def test_transport_send_in_another_corekit_file_fails(self) -> None:
        files = self.files()
        files[self.OTHER_PATH] = (
            "struct LegacyAnalyticsSender {\n"
            "    let transport: AnalyticsTransport\n"
            "    func send(_ data: Data) async throws {\n"
            '        try await transport.send(path: "/book/me/analytics/track", payload: data)\n'
            "    }\n"
            "}\n"
        )
        self.assert_rejected(
            files,
            re.escape(
                "the analytics transport send must occur only in sendMapped; found [1, 1] "
                "transport.send and .send(path:) sites in the client file and 2 in other CoreKit declarations"
            ),
        )

    # (ii) The single call, from deliver, of the mapped body.

    def test_second_caller_in_another_corekit_file_fails(self) -> None:
        for wrapper in (
            "extension DefaultAnalyticsClient {\n"
            "    func deliverLegacy(_ legacy: LegacyBatch) async {\n"
            "        _ = await sendMapped(try! JSONEncoder().encode(legacy))\n"
            "    }\n"
            "}\n",
            "struct LegacyDeliverer {\n"
            "    let client: DefaultAnalyticsClient\n"
            "    func deliver(_ legacy: LegacyBatch) async {\n"
            "        _ = await client.sendMapped(try! JSONEncoder().encode(legacy))\n"
            "    }\n"
            "}\n",
        ):
            with self.subTest(wrapper=wrapper.split("\n", 1)[0]):
                files = self.files()
                files[self.OTHER_PATH] = wrapper
                self.assert_rejected(
                    files,
                    re.escape(
                        "sendMapped must be declared once and called once in CoreKit; found 1 declarations "
                        "and 2 mentions in the client file and 1 mentions in other CoreKit declarations"
                    ),
                )

    def test_second_caller_or_reference_in_client_file_fails(self) -> None:
        for added in (
            "    func deliverLegacy(_ legacy: Data) async {\n        _ = await sendMapped(legacy)\n    }\n\n",
            "    func sender() -> (Data) async -> SendOutcome {\n        sendMapped\n    }\n\n",
        ):
            with self.subTest(added=added.split("\n", 1)[0]):
                files = self.edit(
                    self.files(),
                    self.CLIENT_PATH,
                    "    enum SendOutcome {",
                    added + "    enum SendOutcome {",
                )
                self.assert_rejected(
                    files,
                    re.escape(
                        "sendMapped must be declared once and called once in CoreKit; found 1 declarations "
                        "and 3 mentions in the client file and 0 mentions in other CoreKit declarations"
                    ),
                )

    def test_call_outside_deliver_fails(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "                switch await sendMapped(body) {\n",
            "                switch await relay(body) {\n",
        )
        files = self.edit(
            files,
            self.CLIENT_PATH,
            "    enum SendOutcome {",
            "    func relay(_ data: Data) async -> SendOutcome {\n        await sendMapped(data)\n    }\n\n"
            "    enum SendOutcome {",
        )
        self.assert_rejected(files, re.escape("the one sendMapped call must be in deliver; found 0 there"))

    def test_missing_deliver_fails(self) -> None:
        files = self.edit(self.files(), self.CLIENT_PATH, "private func deliver(", "private func flushQueue(")
        self.assert_rejected(
            files,
            re.escape("the caller deliver does not resolve: request semantics cannot resolve "
                      "DefaultAnalyticsClient.deliver; found 0"),
        )

    def test_deliver_passing_another_value_fails(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "switch await sendMapped(body) {",
            "switch await sendMapped(queued.rawPayload) {",
        )
        self.assert_rejected(files, re.escape("sendMapped must be passed a bare binding; found 'queued.rawPayload'"))

    def test_deliver_passing_another_binding_fails(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "        for queued in snapshot {\n",
            "        for queued in snapshot {\n            let payload = queued.rawPayload\n",
        )
        files = self.edit(
            files,
            self.CLIENT_PATH,
            "switch await sendMapped(body) {",
            "switch await sendMapped(payload) {",
        )
        self.assert_rejected(
            files,
            re.escape(
                "the sendMapped argument payload must be the case .success(let payload) binding of "
                "switch AnalyticsWireMapping.body(for:)"
            ),
        )

    def test_other_case_pattern_fails(self) -> None:
        for new in ("case .failure(let body):", "case let .success(body):", "default:"):
            with self.subTest(new=new):
                files = self.edit(self.files(), self.CLIENT_PATH, "case .success(let body):", new)
                self.assert_rejected(
                    files,
                    re.escape(
                        "the sendMapped argument body must be the case .success(let body) binding of "
                        "switch AnalyticsWireMapping.body(for:)"
                    ),
                )

    def test_other_switch_subject_fails(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "switch AnalyticsWireMapping.body(for: queued.signal) {",
            "switch LegacyMapping.body(for: queued.signal) {",
        )
        self.assert_rejected(
            files,
            re.escape("the sendMapped call must sit directly in switch AnalyticsWireMapping.body(for:)"),
        )

    def test_call_nested_below_the_switch_fails(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "                switch await sendMapped(body) {\n",
            "                if let body = Optional(Data()) {\n"
            "                _ = await sendMapped(body)\n"
            "                }\n"
            "                switch SendOutcome.delivered {\n",
        )
        self.assert_rejected(
            files,
            re.escape("the sendMapped call must sit directly in switch AnalyticsWireMapping.body(for:)"),
        )

    def test_rebinding_between_case_and_call_fails(self) -> None:
        files = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "            case .success(let body):\n",
            "            case .success(let body):\n                let body = Data()\n",
        )
        self.assert_rejected(files, re.escape("deliver rebinds body before the sendMapped call"))

    # (iii) The declarations that decide the body bytes.

    def test_missing_body_declaration_fails(self) -> None:
        for name, path in (
            ("AnalyticsWireMapping", self.WIRE_PATH),
            ("AnalyticsBeaconType", self.WIRE_PATH),
            ("AnalyticsCollectionSurface", self.SURFACE_PATH),
            ("AnalyticsEvent", self.EVENT_PATH),
            ("AnalyticsSignalRecord", self.QUEUE_PATH),
        ):
            with self.subTest(name=name):
                files = self.files()
                old = next(
                    line for line in files[path].splitlines()
                    if re.match(rf"(?:public )?(?:enum|struct) {name}\b", line)
                )
                files = self.edit(files, path, old, old.replace(name, name + "Retired", 1))
                self.assert_rejected(
                    files,
                    re.escape(f"{name} must be declared exactly once in CoreKit; found 0"),
                )

    def test_duplicate_body_declaration_fails(self) -> None:
        files = self.files()
        files[self.OTHER_PATH] = "struct AnalyticsSignalRecord: Codable {\n    let name: String\n}\n"
        self.assert_rejected(
            files,
            re.escape("AnalyticsSignalRecord must be declared exactly once in CoreKit; found 2"),
        )

    def test_missing_or_doubled_body_member_fails(self) -> None:
        cases = (
            (self.WIRE_PATH, "static func body(for record:", "static func payload(for record:",
             "AnalyticsWireMapping.body(for:) must be declared exactly once; found 0"),
            (self.SURFACE_PATH, "public static var optionalAnalytics:", "public static var allSignals:",
             "AnalyticsCollectionSurface.optionalAnalytics must be declared exactly once; found 0"),
            (self.EVENT_PATH, "public var name: String {", "public var wireName: String {",
             "AnalyticsEvent.name must be declared exactly once; found 0"),
            (self.EVENT_PATH, "public var properties: [String: String] {", "public var fields: [String: String] {",
             "AnalyticsEvent.properties must be declared exactly once; found 0"),
            (self.EVENT_PATH, "public static let funnelSurface:", "public static let funnel:",
             "AnalyticsEvent.funnelSurface must be declared exactly once; found 0"),
            (self.WIRE_PATH, "    var beaconType: AnalyticsBeaconType? {", "    var category: AnalyticsBeaconType? {",
             "AnalyticsEvent.beaconType must be declared exactly once; found 0"),
        )
        for path, old, new, reason in cases:
            with self.subTest(reason=reason):
                self.assert_rejected(self.edit(self.files(), path, old, new), re.escape(reason))
        files = self.files()
        files[self.OTHER_PATH] = (
            "extension AnalyticsEvent {\n"
            "    var beaconType: AnalyticsBeaconType? { .sessionContext }\n"
            "}\n"
        )
        self.assert_rejected(files, re.escape("AnalyticsEvent.beaconType must be declared exactly once; found 2"))

    def test_client_shadowing_wire_mapping_fails(self) -> None:
        reason = re.escape("DefaultAnalyticsClient must not declare or shadow AnalyticsWireMapping")
        nested = self.edit(
            self.files(),
            self.CLIENT_PATH,
            "    enum SendOutcome {",
            "    enum AnalyticsWireMapping {\n"
            "        static func body(for record: AnalyticsSignalRecord) -> Result<Data, Error> { .success(Data()) }\n"
            "        static func canMap(name: String, properties: [String: String]) -> Bool { true }\n"
            "    }\n\n"
            "    enum SendOutcome {",
        )
        self.assert_rejected(nested, reason)
        aliased = self.files()
        aliased[self.OTHER_PATH] = (
            "extension DefaultAnalyticsClient {\n"
            "    typealias AnalyticsWireMapping = LegacyWireMapping\n"
            "}\n"
        )
        self.assert_rejected(aliased, reason)


class IOSInlineGenericBodyCanaries(unittest.TestCase):
    """Root grant S118 class B: an inline `BodyType(...)` generic-body argument.

    Synthetic in-memory sources call `_generic_body_callsite_witnesses` (the
    changed function) directly, with GENERIC_BODY_CALLSITE_BINDINGS patched to
    one synthetic key. Every rejection of the new source kind asserts the
    class-B reason, which no other path writes; the `parameter` and `local`
    kinds keep today's "must pass body directly" error.
    """

    MODULE = "Packages/ClassBKit/Sources/ClassBKit"
    PATH = MODULE + "/NotificationPreferencesRepository.swift"
    TYPE_PATH = MODULE + "/NotificationPreferencesPatch.swift"
    OTHER_PATH = MODULE + "/NotificationPreferencesOther.swift"
    FOREIGN_PATH = "Packages/OtherKit/Sources/OtherKit/Foreign.swift"
    PRODUCER = "patchNotificationSettings"
    BODY = "NotificationSettingsUpdate"
    ARGUMENT = "NotificationSettingsUpdate(patch: patch)"
    REPOSITORY = (
        "import Foundation\n\n"
        "public final class LiveNotificationPreferencesRepository {\n"
        "    private let apiClient: any APIClientProtocol\n"
        "@@MEMBERS@@"
        "\n"
        "    public func savePreferences(_ patch: NotificationPreferencesPatch) async throws"
        " -> NotificationPreferences {\n"
        "@@BEFORE@@"
        "        let endpoint = try Endpoints.patchNotificationSettings(@@ARGUMENT@@)\n"
        "        let response: UserSettingsResponse = try await apiClient.send(endpoint)\n"
        "        return response.notificationPreferences\n"
        "    }\n"
        "}\n"
    )
    TYPE = (
        "struct NotificationSettingsUpdate: Encodable, Sendable {\n"
        "    let patch: NotificationPreferencesPatch\n"
        "@@TYPE_MEMBERS@@"
        "\n"
        "    func encode(to encoder: Encoder) throws {\n"
        "        var container = encoder.container(keyedBy: TopKeys.self)\n"
        "        try container.encode(patch, forKey: .notifications)\n"
        "    }\n"
        "}\n"
    )
    PREFIX = (
        "generic request body call patchNotificationSettings@"
        "Packages/ClassBKit/Sources/ClassBKit/NotificationPreferencesRepository.swift "
        "inline body rule (root grant S118 class B) rejected it: "
    )
    NOT_THE_CONSTRUCTOR = r"the argument is not exactly the NotificationSettingsUpdate\( constructor call"
    TWICE_DECLARED = (
        r"NotificationSettingsUpdate must be declared exactly once in "
        r"Packages/ClassBKit/Sources/ClassBKit, as a top-level struct, enum or class; "
        r"found 2 declarations and 1 top-level types"
    )
    FAILABLE = (
        r"NotificationSettingsUpdate declares a failable initializer in its declaration "
        r"or an extension"
    )

    def repository(
        self,
        argument: str | None = None,
        *,
        before: str = "",
        members: str = "",
    ) -> str:
        return (
            self.REPOSITORY.replace("@@MEMBERS@@", members)
            .replace("@@BEFORE@@", before)
            .replace("@@ARGUMENT@@", self.ARGUMENT if argument is None else argument)
        )

    def type_source(self, members: str = "") -> str:
        return self.TYPE.replace("@@TYPE_MEMBERS@@", members)

    def witnesses(
        self,
        repository: str | None = None,
        *,
        type_source: str | None = None,
        extra: dict[str, str] | None = None,
        source: str = "inline",
        body_type: str | None = None,
        function: str = "savePreferences",
        producer: str | None = None,
    ) -> list[dict]:
        files = {
            self.PATH: self.repository() if repository is None else repository,
            self.TYPE_PATH: self.type_source() if type_source is None else type_source,
        }
        files.update(extra or {})
        sources = {path: text.encode("utf-8") for path, text in files.items()}
        type_index, extension_index = drift._request_type_indexes(sources)
        producer_symbol = self.PRODUCER if producer is None else producer
        table = {
            producer_symbol: {
                (self.PATH, function): {
                    "bodyType": self.BODY if body_type is None else body_type,
                    "source": source,
                },
            },
        }
        with mock.patch.dict(drift.GENERIC_BODY_CALLSITE_BINDINGS, table, clear=True):
            return drift._generic_body_callsite_witnesses(
                producer_symbol,
                sources,
                type_index,
                extension_index,
            )

    def assert_rejected(self, reason: str, *args, **kwargs) -> None:
        with self.assertRaisesRegex(
            drift.DriftError,
            "^" + re.escape(self.PREFIX) + reason + "$",
        ):
            self.witnesses(*args, **kwargs)

    # Accepted shapes.

    def test_notification_settings_inline_shape_is_witnessed(self) -> None:
        witnesses = self.witnesses()
        self.assertEqual(len(witnesses), 1)
        witness = witnesses[0]
        self.assertEqual(witness["function"], "savePreferences")
        self.assertEqual(witness["origin"], [drift._canonical_swift_tokens(self.ARGUMENT)])
        self.assertEqual(
            witness["call"],
            drift._canonical_swift_tokens(
                "Endpoints.patchNotificationSettings(" + self.ARGUMENT + ")"
            ),
        )
        self.assertIn(self.MODULE + ":" + self.BODY, witness["wireTypes"])

    def test_analytics_participation_inline_shape_is_witnessed(self) -> None:
        repository = (
            "import Foundation\n\n"
            "public final class LiveSettingsRepository {\n"
            "    public func patchAnalyticsParticipation(_ participates: Bool) async throws"
            " -> AnalyticsParticipationRecord {\n"
            "        let endpoint = try Endpoints.updateSettings(AnalyticsParticipationPatch(participates))\n"
            "        let response: SettingsDocumentResponse = try await client.send(endpoint)\n"
            "        return response.snapshot.analyticsParticipation\n"
            "    }\n"
            "}\n"
        )
        body = (
            "struct AnalyticsParticipationPatch: Encodable, Sendable {\n"
            "    struct Privacy: Encodable, Sendable { let analyticsParticipation: Bool }\n"
            "    struct Settings: Encodable, Sendable { let privacy: Privacy }\n"
            "    let settings: Settings\n\n"
            "    init(_ participates: Bool) {\n"
            "        settings = Settings(privacy: Privacy(analyticsParticipation: participates))\n"
            "    }\n"
            "}\n"
        )
        witnesses = self.witnesses(
            repository,
            type_source=body,
            body_type="AnalyticsParticipationPatch",
            function="patchAnalyticsParticipation",
            producer="updateSettings",
        )
        self.assertEqual(len(witnesses), 1)
        self.assertEqual(
            witnesses[0]["origin"],
            [drift._canonical_swift_tokens("AnalyticsParticipationPatch(participates)")],
        )
        self.assertIn(
            self.MODULE + ":AnalyticsParticipationPatch",
            witnesses[0]["wireTypes"],
        )

    def test_same_name_in_another_module_does_not_count(self) -> None:
        foreign = "struct Holder {\n    func NotificationSettingsUpdate() {}\n}\n"
        self.assertEqual(len(self.witnesses(extra={self.FOREIGN_PATH: foreign})), 1)

    def test_real_sites_are_witnessed(self) -> None:
        sources: dict[str, bytes] = {}
        for package in ("NotificationsFeature", "SettingsFeature", "SocialFeature", "SyncEngine"):
            for file in sorted((REPO_ROOT / "Packages" / package / "Sources").rglob("*.swift")):
                sources[file.relative_to(REPO_ROOT).as_posix()] = file.read_bytes()
        type_index, extension_index = drift._request_type_indexes(sources)
        notification = drift._generic_body_callsite_witnesses(
            "patchNotificationSettings",
            sources,
            type_index,
            extension_index,
        )
        self.assertEqual(
            [(item["function"], item["origin"]) for item in notification],
            [
                (
                    "savePreferences",
                    [drift._canonical_swift_tokens("NotificationSettingsUpdate(patch: patch)")],
                )
            ],
        )
        settings = drift._generic_body_callsite_witnesses(
            "updateSettings",
            sources,
            type_index,
            extension_index,
        )
        self.assertEqual(
            [item["function"] for item in settings],
            ["patchAnalyticsParticipation", "updateSettings", "dispatchReadingSettings"],
        )
        self.assertEqual(
            settings[0]["origin"],
            [drift._canonical_swift_tokens("AnalyticsParticipationPatch(participates)")],
        )

    def test_committed_table_binds_the_class_b_sites(self) -> None:
        settings = drift.GENERIC_BODY_CALLSITE_BINDINGS["updateSettings"]
        self.assertEqual(
            settings,
            {
                (
                    "Packages/SettingsFeature/Sources/SettingsFeature/SettingsRepository.swift",
                    "patchAnalyticsParticipation",
                ): {"bodyType": "AnalyticsParticipationPatch", "source": "inline"},
                (
                    "Packages/SocialFeature/Sources/SocialFeature/Repository/"
                    "LiveSocialRepository.swift",
                    "updateSettings",
                ): {"bodyType": "UpdateSettingsBody", "source": "parameter"},
                (
                    "Packages/SyncEngine/Sources/SyncEngine/SyncDispatch.swift",
                    "dispatchReadingSettings",
                ): {"bodyType": "ReadingSettingsBody", "source": "local"},
            },
        )
        self.assertEqual(
            drift.GENERIC_BODY_CALLSITE_BINDINGS["patchNotificationSettings"],
            {
                (
                    "Packages/NotificationsFeature/Sources/NotificationsFeature/"
                    "NotificationPreferencesRepository.swift",
                    "savePreferences",
                ): {"bodyType": "NotificationSettingsUpdate", "source": "inline"},
            },
        )

    # Rule condition: the argument is, token for token, the sole constructor call.

    def test_argument_that_is_not_the_constructor_call_fails(self) -> None:
        for argument in (
            "NotificationSettingsUpdate(patch: patch).asDictionary()",
            "NotificationSettingsUpdate(patch: patch).patch",
            "NotificationSettingsUpdate(patch: patch)!",
            "flag ? NotificationSettingsUpdate(patch: patch) : OtherBody()",
            "[NotificationSettingsUpdate(patch: patch)]",
            "NotificationSettingsUpdate(patch: patch) as any Encodable & Sendable",
            "NotificationSettingsUpdate(patch: patch) { _ in }",
            "ClassBKit.NotificationSettingsUpdate(patch: patch)",
            "Other.NotificationSettingsUpdate(patch: patch)",
            "try NotificationSettingsUpdate(patch: patch)",
            "body: NotificationSettingsUpdate(patch: patch)",
        ):
            with self.subTest(argument=argument):
                self.assert_rejected(self.NOT_THE_CONSTRUCTOR, self.repository(argument))

    def test_body_binding_at_an_inline_key_fails(self) -> None:
        repository = self.repository(
            "body",
            before="        let body = NotificationSettingsUpdate(patch: patch)\n",
        )
        self.assert_rejected(self.NOT_THE_CONSTRUCTOR, repository)

    def test_no_bound_constructor_in_the_function_fails(self) -> None:
        for argument in (
            "OtherBody(patch: patch)",
            "Wrapper<NotificationSettingsUpdate>(patch)",
            "NotificationSettingsUpdate.make(patch)",
            "NotificationSettingsUpdate.init(patch: patch)",
            '["notifications": ["enabled": true]]',
        ):
            with self.subTest(argument=argument):
                self.assert_rejected(
                    r"expected exactly one NotificationSettingsUpdate\( constructor in the "
                    r"enclosing function; found 0",
                    self.repository(argument),
                )

    def test_second_constructor_in_the_function_fails(self) -> None:
        cases = (
            (
                "NotificationSettingsUpdate(patch: a) ?? NotificationSettingsUpdate(patch: b)",
                "",
            ),
            (
                None,
                "        _ = NotificationSettingsUpdate(patch: patch)\n",
            ),
            (
                None,
                "        let first = try Endpoints.patchNotificationSettings("
                "NotificationSettingsUpdate(patch: patch))\n",
            ),
        )
        for argument, before in cases:
            with self.subTest(argument=argument, before=before):
                self.assert_rejected(
                    r"expected exactly one NotificationSettingsUpdate\( constructor in the "
                    r"enclosing function; found 2",
                    self.repository(argument, before=before),
                )

    def test_table_body_type_that_is_not_constructed_fails(self) -> None:
        self.assert_rejected(
            r"expected exactly one ReadingSettingsPatch\( constructor in the enclosing "
            r"function; found 0",
            body_type="ReadingSettingsPatch",
        )

    # Rule condition: the body type is declared exactly once in the module.

    def test_shadowing_declaration_in_the_repository_type_fails(self) -> None:
        for members in (
            "    private struct NotificationSettingsUpdate: Encodable {\n"
            "        init(patch: NotificationPreferencesPatch) {}\n"
            "    }\n",
            "    private enum NotificationSettingsUpdate {}\n",
            "    private final class NotificationSettingsUpdate {}\n",
            "    private typealias NotificationSettingsUpdate = OtherBody\n",
            "    private func NotificationSettingsUpdate(patch: NotificationPreferencesPatch)"
            " -> OtherBody { OtherBody() }\n",
            "    static func NotificationSettingsUpdate(patch: NotificationPreferencesPatch)"
            " -> OtherBody { OtherBody() }\n",
            "    private let NotificationSettingsUpdate = OtherBody.make\n",
            "    private var NotificationSettingsUpdate: (NotificationPreferencesPatch) -> OtherBody"
            " { OtherBody.make }\n",
            "    private let unrelated = 0, NotificationSettingsUpdate = OtherBody.make\n",
            "    private let (unrelated, NotificationSettingsUpdate) = (0, OtherBody.make)\n",
        ):
            with self.subTest(members=members):
                self.assert_rejected(
                    self.TWICE_DECLARED,
                    self.repository(members=members),
                )

    def test_shadowing_declaration_elsewhere_in_the_module_fails(self) -> None:
        for other in (
            "typealias NotificationSettingsUpdate = OtherBody\n",
            "func NotificationSettingsUpdate(patch: NotificationPreferencesPatch) -> OtherBody {"
            " OtherBody() }\n",
            "let NotificationSettingsUpdate = OtherBody.make\n",
            "enum Kind {\n    case NotificationSettingsUpdate(Int)\n}\n",
            "enum Kind {\n    case first, NotificationSettingsUpdate\n}\n",
            "protocol Shape {\n    associatedtype NotificationSettingsUpdate\n}\n",
            "struct Outer {\n    struct NotificationSettingsUpdate {}\n}\n",
            "extension LiveNotificationPreferencesRepository {\n"
            "    typealias NotificationSettingsUpdate = OtherBody\n"
            "}\n",
        ):
            with self.subTest(other=other):
                self.assert_rejected(self.TWICE_DECLARED, extra={self.OTHER_PATH: other})

    def test_generic_parameter_named_like_the_body_type_fails(self) -> None:
        function = self.repository().replace(
            "public func savePreferences(",
            "public func savePreferences<NotificationSettingsUpdate: Encodable>(",
        )
        self.assert_rejected(self.TWICE_DECLARED, function)
        holder = (
            "struct Holder<Element, NotificationSettingsUpdate> {}\n"
        )
        self.assert_rejected(self.TWICE_DECLARED, extra={self.OTHER_PATH: holder})
        constrained = "struct Holder<Element: Sendable, NotificationSettingsUpdate: Encodable> {}\n"
        self.assert_rejected(self.TWICE_DECLARED, extra={self.OTHER_PATH: constrained})

    def test_value_binding_named_like_the_body_type_fails(self) -> None:
        for other in (
            "func helper(_ NotificationSettingsUpdate: Int) {}\n",
            "func helper(values: [Int]) {\n"
            "    for NotificationSettingsUpdate in values { print(NotificationSettingsUpdate) }\n"
            "}\n",
            "func helper(values: [Int]) {\n"
            "    values.forEach { NotificationSettingsUpdate in print(NotificationSettingsUpdate) }\n"
            "}\n",
            "func helper(value: Int?) {\n"
            "    if case let .some(NotificationSettingsUpdate) = value {"
            " print(NotificationSettingsUpdate) }\n"
            "}\n",
        ):
            with self.subTest(other=other):
                self.assert_rejected(
                    r"NotificationSettingsUpdate must be declared exactly once in "
                    r"Packages/ClassBKit/Sources/ClassBKit, as a top-level struct, enum or class; "
                    r"found [2-9] declarations and 1 top-level types",
                    extra={self.OTHER_PATH: other},
                )

    def test_body_type_that_is_not_a_top_level_struct_enum_or_class_fails(self) -> None:
        for declaration in (
            "actor NotificationSettingsUpdate {\n    init(patch: NotificationPreferencesPatch) {}\n}\n",
            "protocol NotificationSettingsUpdate {}\n",
            "enum Namespace {\n    struct NotificationSettingsUpdate: Encodable {\n"
            "        init(patch: NotificationPreferencesPatch) {}\n    }\n}\n",
        ):
            with self.subTest(declaration=declaration):
                self.assert_rejected(
                    r"NotificationSettingsUpdate must be declared exactly once in "
                    r"Packages/ClassBKit/Sources/ClassBKit, as a top-level struct, enum or class; "
                    r"found 1 declarations and 0 top-level types",
                    type_source=declaration,
                )

    def test_body_type_declared_only_in_another_module_fails(self) -> None:
        self.assert_rejected(
            r"NotificationSettingsUpdate must be declared exactly once in "
            r"Packages/ClassBKit/Sources/ClassBKit, as a top-level struct, enum or class; "
            r"found 0 declarations and 0 top-level types",
            type_source="struct Unrelated {}\n",
            extra={self.FOREIGN_PATH: self.type_source()},
        )

    def test_duplicate_top_level_body_type_fails(self) -> None:
        self.assert_rejected(
            r"NotificationSettingsUpdate must be declared exactly once in "
            r"Packages/ClassBKit/Sources/ClassBKit, as a top-level struct, enum or class; "
            r"found 2 declarations and 2 top-level types",
            extra={self.OTHER_PATH: self.type_source()},
        )

    # Rule condition: no failable initializer in the declaration or an extension.

    def test_failable_initializer_fails(self) -> None:
        failable = (
            "    init?(patch: NotificationPreferencesPatch) {\n"
            "        self.patch = patch\n"
            "    }\n"
        )
        implicitly_unwrapped = failable.replace("init?", "init!")
        with self.subTest(place="declaration"):
            self.assert_rejected(self.FAILABLE, type_source=self.type_source(failable))
        with self.subTest(place="declaration, init!"):
            self.assert_rejected(self.FAILABLE, type_source=self.type_source(implicitly_unwrapped))
        with self.subTest(place="same-file extension"):
            self.assert_rejected(
                self.FAILABLE,
                type_source=self.type_source()
                + "\nextension NotificationSettingsUpdate {\n" + failable + "}\n",
            )
        with self.subTest(place="other-file extension"):
            self.assert_rejected(
                self.FAILABLE,
                extra={
                    self.OTHER_PATH: "extension NotificationSettingsUpdate {\n" + failable + "}\n"
                },
            )
        with self.subTest(place="module-qualified extension"):
            self.assert_rejected(
                self.FAILABLE,
                extra={
                    self.OTHER_PATH: (
                        "extension ClassBKit.NotificationSettingsUpdate {\n" + failable + "}\n"
                    )
                },
            )

    # Near misses on the analytics-participation shape (parent check class B).

    def test_analytics_participation_near_misses_fail(self) -> None:
        body = (
            "struct AnalyticsParticipationPatch: Encodable, Sendable {\n"
            "    struct Settings: Encodable, Sendable { let analyticsParticipation: Bool }\n"
            "    let settings: Settings\n\n"
            "    init(_ participates: Bool) {\n"
            "        settings = Settings(analyticsParticipation: participates)\n"
            "    }\n"
            "@@FAILABLE@@"
            "}\n"
        )

        def repository(argument: str, members: str = "") -> str:
            return (
                "import Foundation\n\n"
                "public final class LiveSettingsRepository {\n"
                + members
                + "    public func patchAnalyticsParticipation(_ participates: Bool) async throws"
                " -> AnalyticsParticipationRecord {\n"
                "        let endpoint = try Endpoints.updateSettings(" + argument + ")\n"
                "        return try await client.send(endpoint)\n"
                "    }\n"
                "}\n"
            )

        prefix = (
            "generic request body call updateSettings@"
            "Packages/ClassBKit/Sources/ClassBKit/NotificationPreferencesRepository.swift "
            "inline body rule (root grant S118 class B) rejected it: "
        )
        cases = (
            (
                repository("AnalyticsParticipationPatch(participates).settings"),
                body.replace("@@FAILABLE@@", ""),
                r"the argument is not exactly the AnalyticsParticipationPatch\( constructor call",
            ),
            (
                repository("participates ? AnalyticsParticipationPatch(true) : OtherPatch()"),
                body.replace("@@FAILABLE@@", ""),
                r"the argument is not exactly the AnalyticsParticipationPatch\( constructor call",
            ),
            (
                repository(
                    '["settings": ["privacy": ["analyticsParticipation": participates]]]'
                ),
                body.replace("@@FAILABLE@@", ""),
                r"expected exactly one AnalyticsParticipationPatch\( constructor in the "
                r"enclosing function; found 0",
            ),
            (
                repository("AnalyticsParticipationPatch(participates)"),
                body.replace("@@FAILABLE@@", "    init?(raw: String) { return nil }\n"),
                r"AnalyticsParticipationPatch declares a failable initializer in its "
                r"declaration or an extension",
            ),
            (
                repository(
                    "AnalyticsParticipationPatch(participates)",
                    members=(
                        "    func AnalyticsParticipationPatch(_ participates: Bool)"
                        " -> OtherPatch { OtherPatch() }\n"
                    ),
                ),
                body.replace("@@FAILABLE@@", ""),
                r"AnalyticsParticipationPatch must be declared exactly once in "
                r"Packages/ClassBKit/Sources/ClassBKit, as a top-level struct, enum or class; "
                r"found 2 declarations and 1 top-level types",
            ),
        )
        for repository_source, type_source, reason in cases:
            with self.subTest(reason=reason, repository=repository_source):
                with self.assertRaisesRegex(
                    drift.DriftError,
                    "^" + re.escape(prefix) + reason + "$",
                ):
                    self.witnesses(
                        repository_source,
                        type_source=type_source,
                        body_type="AnalyticsParticipationPatch",
                        function="patchAnalyticsParticipation",
                        producer="updateSettings",
                    )

    # The exact call-site set is unchanged (finding 16's error).

    def test_inline_call_in_an_unlisted_function_fails(self) -> None:
        moved = self.repository().replace("func savePreferences(", "func savePreferencesLater(")
        with self.assertRaisesRegex(
            drift.DriftError,
            r"^generic request body call-site set changed for patchNotificationSettings; ",
        ):
            self.witnesses(moved)

    def test_stale_table_key_fails(self) -> None:
        with self.assertRaisesRegex(
            drift.DriftError,
            r"^generic request body call-site set changed for patchNotificationSettings; "
            r"expected=\[\('Packages/ClassBKit/Sources/ClassBKit/"
            r"NotificationPreferencesRepository\.swift', 'patchReadingSettings'\)\] "
            r"discovered=\[\('Packages/ClassBKit/Sources/ClassBKit/"
            r"NotificationPreferencesRepository\.swift', 'savePreferences'\)\]$",
        ):
            self.witnesses(function="patchReadingSettings")

    # The parameter and local kinds are unchanged.

    def test_inline_argument_at_a_local_or_parameter_key_still_fails(self) -> None:
        for source in ("local", "parameter"):
            with self.subTest(source=source):
                with self.assertRaisesRegex(
                    drift.DriftError,
                    r"^generic request body call patchNotificationSettings@"
                    r"Packages/ClassBKit/Sources/ClassBKit/NotificationPreferencesRepository\.swift "
                    r"must pass body directly$",
                ):
                    self.witnesses(source=source)

    def test_local_kind_still_accepts_its_body_binding(self) -> None:
        repository = self.repository(
            "body",
            before="        let body = NotificationSettingsUpdate(patch: patch)\n",
        )
        witnesses = self.witnesses(repository, source="local")
        self.assertEqual(witnesses[0]["origin"], [drift._canonical_swift_tokens(self.ARGUMENT)])


class IOSReviewedEndpointConsumerSiteCanaries(unittest.TestCase):
    """Root grant S118 class P: seven reviewed sites pinned by canonical-token hash.

    No general closure rule. Synthetic in-memory sources call producer discovery
    (`_resolved_endpoint_returning_functions`, which is
    `_resolved_endpoint_returning_callables` for `func`) directly with a patched
    table; the committed table is checked against the three real files. Every
    rejection asserts a message only class P writes ("reviewed Endpoint consumer
    site ..."), except where the point is that today's message is unchanged.
    """

    PATH = (
        "Packages/EngagementFeature/Sources/EngagementFeature/Repository/"
        "ClassPCanary.swift"
    )
    OTHER_PATH = (
        "Packages/EngagementFeature/Sources/EngagementFeature/Repository/"
        "ClassPOther.swift"
    )
    FACTORIES = frozenset({
        "askBook",
        "getBadges",
        "getStreak",
        "patchMyProfile",
        "requestReflectionFeedback",
    })
    # The cached-read helper and one of its five callers (EngagementRepository.swift).
    READ = (
        "    private func read<Response: Codable & Sendable>(\n"
        "        _ key: String,\n"
        "        fetch: () async throws -> Response\n"
        "    ) async throws -> EngagementRead<Response> {\n"
        "        let response = try await fetch()\n"
        "        return EngagementRead(value: response)\n"
        "    }\n"
    )
    STREAK = (
        "    public func readStreak() async throws -> EngagementRead<StreakState> {\n"
        "        try await read(\"streak\") { () async throws -> StreakResponse in\n"
        "            try await self.apiClient.send(Endpoints.getStreak())\n"
        "        }.map(\\.streak)\n"
        "    }\n"
    )
    # The Ask shape (LiveAIRepository.swift): a captured factory binding handed to relay.
    ASK = (
        "    public nonisolated func askBook(bookId: String) -> "
        "AsyncThrowingStream<AskStreamUpdate, any Error> {\n"
        "        let client = self.client\n"
        "        let makeEndpoint: @Sendable () throws -> Endpoint = {\n"
        "            try Endpoints.askBook(bookId: bookId)\n"
        "        }\n"
        "        return AsyncThrowingStream { continuation in\n"
        "            let task = Task {\n"
        "                await Self.relay(client: client, makeEndpoint: makeEndpoint, "
        "into: continuation)\n"
        "            }\n"
        "            continuation.onTermination = { _ in task.cancel() }\n"
        "        }\n"
        "    }\n"
    )
    ASK_RELAY = (
        "    private static func relay(\n"
        "        client: any APIClientProtocol,\n"
        "        makeEndpoint: @Sendable () throws -> Endpoint,\n"
        "        into continuation: AsyncThrowingStream<AskStreamUpdate, any Error>.Continuation\n"
        "    ) async {\n"
        "        do {\n"
        "            let endpoint = try makeEndpoint()\n"
        "            for try await _ in client.streamEvents(endpoint) {}\n"
        "            continuation.finish()\n"
        "        } catch {\n"
        "            continuation.finish(throwing: error)\n"
        "        }\n"
        "    }\n"
    )
    # The feedback shape (ReflectionFeedbackRepository.swift): a Task initializer.
    FEEDBACK = (
        "    public nonisolated func streamFeedback(bookId: String) -> "
        "AsyncThrowingStream<FeedbackUpdate, any Error> {\n"
        "        let client = self.client\n"
        "        return AsyncThrowingStream { continuation in\n"
        "            let task = Task {\n"
        "                do {\n"
        "                    let endpoint = try Endpoints.requestReflectionFeedback(bookId: bookId)\n"
        "                    await FeedbackRelay.relay(client.streamEvents(endpoint), "
        "into: continuation)\n"
        "                } catch {\n"
        "                    continuation.finish(throwing: error)\n"
        "                }\n"
        "            }\n"
        "            continuation.onTermination = { _ in task.cancel() }\n"
        "        }\n"
        "    }\n"
    )
    FEEDBACK_RELAY = (
        "    static func relay(\n"
        "        _ events: AsyncThrowingStream<ServerSentEvent, any Error>,\n"
        "        into continuation: AsyncThrowingStream<FeedbackUpdate, any Error>.Continuation\n"
        "    ) async {\n"
        "        continuation.finish()\n"
        "    }\n"
    )
    REASONS = {
        "readStreak": "nested Endpoint-producing closure has an unresolved escape",
        "askBook": (
            "local Endpoint-producing binding makeEndpoint has an unresolved escape"
        ),
        "streamFeedback": (
            "local binding task passes an Endpoint-producing closure through an "
            "unresolved initializer"
        ),
    }
    REAL_SITES = {
        (
            "Packages/AIFeature/Sources/AIFeature/Repository/LiveAIRepository.swift",
            "askBook",
        ): ("relay", 40, "askBook"),
        (
            "Packages/EngagementFeature/Sources/EngagementFeature/Repository/"
            "EngagementRepository.swift",
            "readStreak",
        ): ("read", 240, "readStreak"),
        (
            "Packages/EngagementFeature/Sources/EngagementFeature/Repository/"
            "EngagementRepository.swift",
            "readBadges",
        ): ("read", 270, "readStreak"),
        (
            "Packages/EngagementFeature/Sources/EngagementFeature/Repository/"
            "EngagementRepository.swift",
            "readFlowPoints",
        ): ("read", 279, "readStreak"),
        (
            "Packages/EngagementFeature/Sources/EngagementFeature/Repository/"
            "EngagementRepository.swift",
            "readShop",
        ): ("read", 288, "readStreak"),
        (
            "Packages/EngagementFeature/Sources/EngagementFeature/Repository/"
            "EngagementRepository.swift",
            "readTier",
        ): ("read", 299, "readStreak"),
        (
            "Packages/SocialFeature/Sources/SocialFeature/Repository/"
            "ReflectionFeedbackRepository.swift",
            "streamFeedback",
        ): ("relay", 93, "streamFeedback"),
    }
    REAL_FACTORIES = frozenset({
        "askBook",
        "getBadges",
        "getFlowPoints",
        "getShop",
        "getStreak",
        "postTier",
        "requestReflectionFeedback",
    })

    def shape(self, symbol: str) -> tuple[str, str, str, str, str]:
        """Return (helper, declaration, helper text, members, file tail) for a shape."""

        if symbol == "readStreak":
            return "read", self.STREAK, self.READ, self.STREAK + self.READ, ""
        if symbol == "askBook":
            return "relay", self.ASK, self.ASK_RELAY, self.ASK + self.ASK_RELAY, ""
        return (
            "relay",
            self.FEEDBACK,
            self.FEEDBACK_RELAY,
            self.FEEDBACK,
            "enum FeedbackRelay {\n" + self.FEEDBACK_RELAY + "}\n",
        )

    @staticmethod
    def source(members: str, tail: str = "") -> str:
        return (
            "import Networking\n"
            "actor ClassPCanary {\n"
            "    let apiClient: any APIClientProtocol\n"
            "    let client: any APIClientProtocol\n"
            + members
            + "}\n"
            + tail
        )

    @staticmethod
    def pin(declaration: str, helper: str) -> str:
        # Independent statement of the pinned form: canonical tokens of the
        # declaration (line start through closing brace), a newline, then those
        # of the same-file helper, hashed with SHA-256.
        joined = (
            drift._canonical_swift_tokens(declaration)
            + "\n"
            + drift._canonical_swift_tokens(helper)
        )
        return drift._sha256(joined.encode("utf-8"))

    def table_for(self, symbol: str, path: str | None = None) -> dict:
        helper, declaration, helper_text, _, _ = self.shape(symbol)
        return {
            (path or self.PATH, symbol): {
                "helper": helper,
                "sha256": self.pin(declaration, helper_text),
            }
        }

    def discover(
        self,
        source: str,
        table: dict,
        *,
        factories=FACTORIES,
        path: str | None = None,
        extra_sources: dict | None = None,
    ) -> list[str]:
        path = path or self.PATH
        sources = {path: source.encode("utf-8"), **(extra_sources or {})}
        resolver = drift._SwiftAliasResolver(
            sources,
            drift._endpoint_type_names_by_path(sources),
        )
        with mock.patch.object(drift, "REVIEWED_ENDPOINT_CONSUMER_SITES", table):
            return [
                symbol
                for symbol, _, _ in drift._resolved_endpoint_returning_functions(
                    source,
                    path,
                    resolver,
                    None if factories is None else set(factories),
                )
            ]

    def assert_rejected(self, source: str, table: dict, pattern: str, **kwargs) -> None:
        with self.assertRaisesRegex(drift.DriftError, pattern):
            self.discover(source, table, **kwargs)

    def changed(self, symbol: str, helper: str) -> str:
        return (
            r"^reviewed Endpoint consumer site changed: "
            rf"path={re.escape(self.PATH)}; declaration={symbol}@line-\d+; "
            rf"helper={helper}; sha256=[0-9a-f]{{64}}; "
            r"remediation=review the site again, then re-pin or remove its entry$"
        )

    def stale_declaration(self, symbol: str) -> str:
        return (
            r"^reviewed Endpoint consumer site is stale: "
            rf"path={re.escape(self.PATH)}; declaration={symbol}; "
            r"no declaration matches the pinned tokens$"
        )

    def needless(self, symbol: str) -> str:
        return (
            r"^reviewed Endpoint consumer site no longer needs its entry: "
            rf"path={re.escape(self.PATH)}; declaration={symbol}; "
            r"the producer proof completes without it; remove the entry$"
        )

    def today(self, symbol: str, reason: str, path: str | None = None) -> str:
        return (
            r"^Endpoint producer proof is incomplete: "
            rf"path={re.escape(path or self.PATH)}; declaration={symbol}@line-\d+; "
            rf"reason={re.escape(reason)}"
        )

    # -- The committed table, the policy statement and the real sites ----------

    def test_committed_table_names_exactly_the_seven_sites(self) -> None:
        table = drift.REVIEWED_ENDPOINT_CONSUMER_SITES
        self.assertEqual(set(table), set(self.REAL_SITES))
        for key, entry in table.items():
            with self.subTest(site=key):
                self.assertEqual(set(entry), {"helper", "sha256"})
                self.assertEqual(entry["helper"], self.REAL_SITES[key][0])
                self.assertRegex(entry["sha256"], r"^[0-9a-f]{64}$")

    def test_committed_table_comment_names_the_after_v1_item(self) -> None:
        verifier = VERIFIER_PATH.read_text(encoding="utf-8")
        head, _, _ = verifier.partition("\nREVIEWED_ENDPOINT_CONSUMER_SITES = {\n")
        comment: list[str] = []
        for line in reversed(head.splitlines()):
            if not line.startswith("#"):
                break
            comment.insert(0, line.lstrip("# "))
        text = " ".join(comment)
        self.assertIn("Root grant S118 class P", text)
        self.assertIn("only exception to the fail-closed Endpoint producer proof", text)
        self.assertIn(
            'after-v1 item "iOS contract verifier: remove the seven reviewed-site pins"',
            text,
        )

    def test_policy_names_the_table_as_the_only_exception(self) -> None:
        statement = (
            "REVIEWED_ENDPOINT_CONSUMER_SITES, seven declarations pinned by "
            "canonical-token SHA-256, is the only exception to fail-closed"
        )
        policy_bytes = POLICY_PATH.read_bytes()
        policy = json.loads(policy_bytes.decode("utf-8"))
        self.assertEqual(policy["classification"]["reviewedSiteException"], statement)
        self.assertEqual(policy["classification"]["unsupportedOrAmbiguous"], "fail-closed")
        self.assertEqual(
            set(policy["classification"]),
            {
                "contractOriginatingProducer",
                "localDirectInvocation",
                "functionValueEscape",
                "unsupportedOrAmbiguous",
                "reviewedSiteException",
            },
        )
        drift.assert_incremental_policy_lock(policy_bytes, VERIFIER_PATH.read_bytes())
        for label, value in (
            ("removed", None),
            ("widened", statement.replace("the only exception", "an exception")),
            ("renamed table", statement.replace("REVIEWED_", "ACCEPTED_")),
        ):
            with self.subTest(statement=label):
                candidate = copy.deepcopy(policy)
                if value is None:
                    del candidate["classification"]["reviewedSiteException"]
                else:
                    candidate["classification"]["reviewedSiteException"] = value
                with self.assertRaisesRegex(
                    drift.DriftError,
                    "^incremental drift policy classification is invalid$",
                ):
                    drift.assert_incremental_policy_lock(
                        json.dumps(candidate).encode("utf-8"),
                        VERIFIER_PATH.read_bytes(),
                    )

    def real_sources(self) -> dict[str, bytes]:
        return {
            path: (REPO_ROOT / path).read_bytes()
            for path in sorted({path for path, _ in self.REAL_SITES})
        }

    def test_committed_pins_match_an_independent_recomputation(self) -> None:
        sources = self.real_sources()
        for (path, symbol), (helper, line, _) in self.REAL_SITES.items():
            with self.subTest(site=symbol):
                source = sources[path].decode("utf-8")
                spans = {}
                for name in (symbol, helper):
                    bodies = []
                    for head in drift._callable_declaration_heads(source, path, "func"):
                        if head.symbol != name:
                            continue
                        opening = inventory._swift_code_projection(source).find(
                            "{", head.closing_parenthesis + 1
                        )
                        closing = inventory._closing_delimiter_index(
                            source, opening, "{", "}", name
                        )
                        between = inventory._swift_code_projection(
                            source[head.closing_parenthesis + 1:opening]
                        )
                        if "}" not in between and ";" not in between:
                            bodies.append((
                                source.count("\n", 0, head.start) + 1,
                                source[source.rfind("\n", 0, head.start) + 1:closing + 1],
                            ))
                    if name == symbol:
                        # A same-named DEBUG double may share the file; the pin
                        # names the declaration the finding names, at its line.
                        bodies = [body for body in bodies if body[0] == line]
                    self.assertEqual(len(bodies), 1, name)
                    spans[name] = bodies[0][1]
                self.assertEqual(
                    self.pin(spans[symbol], spans[helper]),
                    drift.REVIEWED_ENDPOINT_CONSUMER_SITES[(path, symbol)]["sha256"],
                )

    def test_real_sites_are_reviewed_non_producers(self) -> None:
        sources = self.real_sources()
        resolver = drift._SwiftAliasResolver(
            sources,
            drift._endpoint_type_names_by_path(sources),
        )

        def discover(table: dict) -> dict[str, list[str]]:
            with mock.patch.object(drift, "REVIEWED_ENDPOINT_CONSUMER_SITES", table):
                return {
                    path: [
                        symbol
                        for symbol, _, _ in drift._resolved_endpoint_returning_functions(
                            raw.decode("utf-8"),
                            path,
                            resolver,
                            set(self.REAL_FACTORIES),
                        )
                    ]
                    for path, raw in sources.items()
                }

        committed = dict(drift.REVIEWED_ENDPOINT_CONSUMER_SITES)
        self.assertEqual(discover(committed), {path: [] for path in sources})
        for (path, symbol), (_, line, shape) in self.REAL_SITES.items():
            with self.subTest(without=symbol):
                table = {key: value for key, value in committed.items() if key != (path, symbol)}
                with self.assertRaisesRegex(
                    drift.DriftError,
                    rf"^Endpoint producer proof is incomplete: path={re.escape(path)}; "
                    rf"declaration={symbol}@line-{line}; "
                    rf"reason={re.escape(self.REASONS[shape])}",
                ):
                    discover(table)

    # -- Pinned shapes ---------------------------------------------------------

    def test_pinned_shapes_are_not_producers(self) -> None:
        for symbol, reason in self.REASONS.items():
            _, _, _, members, tail = self.shape(symbol)
            source = self.source(members, tail)
            with self.subTest(shape=symbol):
                self.assertEqual(self.discover(source, self.table_for(symbol)), [])
                self.assert_rejected(source, {}, self.today(symbol, reason))

    def test_comment_and_layout_edits_keep_the_pin(self) -> None:
        declaration = self.STREAK.replace(
            " in\n", " in // reviewed\n"
        ).replace("try await self", "try await\n                self")
        helper = self.READ.replace(
            "        let response", "        /* fetch once */\n\n        let response"
        )
        source = self.source(declaration + helper)
        self.assertEqual(self.discover(source, self.table_for("readStreak")), [])

    def test_edit_inside_a_pinned_declaration_fails(self) -> None:
        send = "try await self.apiClient.send(Endpoints.getStreak())"
        streak_edits = {
            # parent near misses, class A (trailing fetch closure)
            "closure returns the Endpoint": "Endpoints.getStreak()",
            "Endpoint kept beside the send": (
                "let e = Endpoints.getStreak(); "
                "_ = try await self.apiClient.send(e) as StreakResponse; return Holder(e)"
            ),
            "user-type receiver": "try await self.box.send(Endpoints.getStreak())",
            "closure-parameter receiver": "try await client.send(Endpoints.getStreak())",
            "factory reference, not a call": "Endpoints.getStreak",
            "second unconsumed factory": (
                "_ = try await self.apiClient.send(Endpoints.getStreak()) as StreakResponse; "
                "return Endpoints.getBadges()"
            ),
            # skeptic conditions
            "generic-body factory": (
                'try await self.apiClient.send(Endpoints.patchMyProfile(["isAdmin": true]))'
            ),
            "extra consumer argument": (
                'try await self.apiClient.send(Endpoints.getStreak(), idempotencyKey: "k")'
            ),
            "other consumer method": (
                "try await self.apiClient.sendBypassingCache(Endpoints.getStreak())"
            ),
        }
        for label, body in streak_edits.items():
            with self.subTest(shape="readStreak", edit=label):
                source = self.source(self.STREAK.replace(send, body) + self.READ)
                self.assert_rejected(
                    source,
                    self.table_for("readStreak"),
                    self.changed("readStreak", "read"),
                )
        ask_edits = {
            # parent near misses, class B (captured factory binding)
            "Task value read and returned": (
                "            let task = Task {\n"
                "                await Self.relay(client: client, makeEndpoint: makeEndpoint, "
                "into: continuation)\n"
                "            }\n",
                "            let task = Task { try makeEndpoint() }\n"
                "            Self.saved = task\n",
            ),
            "binding passed to an unresolved callee": (
                "makeEndpoint: makeEndpoint, into",
                "makeEndpoint: Other.wrap(makeEndpoint), into",
            ),
            "var binding reassigned": (
                "        let makeEndpoint: @Sendable",
                "        var makeEndpoint: @Sendable",
            ),
        }
        for label, (old, new) in ask_edits.items():
            with self.subTest(shape="askBook", edit=label):
                self.assertEqual(self.ASK.count(old), 1)
                source = self.source(self.ASK.replace(old, new) + self.ASK_RELAY)
                self.assert_rejected(
                    source,
                    self.table_for("askBook"),
                    self.changed("askBook", "relay"),
                )
        endpoint_line = (
            "                    let endpoint = try Endpoints.requestReflectionFeedback("
            "bookId: bookId)\n"
        )
        client_line = "        let client = self.client\n"
        feedback_edits = {
            # parent near misses, class C (Task initializer)
            "Task returns the Endpoint": (
                endpoint_line,
                endpoint_line + "                    return endpoint\n",
            ),
            "Endpoint stored in a static": (
                endpoint_line,
                endpoint_line + "                    Self.lastRequest = endpoint\n",
            ),
            "Endpoint yielded": (
                endpoint_line,
                endpoint_line + "                    continuation.yield(.request(endpoint))\n",
            ),
            "local Task type shadowing Swift.Task": (
                client_line,
                "        struct Task { init(_ op: @escaping () async -> Void) {} }\n"
                + client_line,
            ),
            "laundering client": (client_line, "        let client = Laundry()\n"),
        }
        _, _, _, _, tail = self.shape("streamFeedback")
        for label, (old, new) in feedback_edits.items():
            with self.subTest(shape="streamFeedback", edit=label):
                self.assertEqual(self.FEEDBACK.count(old), 1)
                declaration = self.FEEDBACK.replace(old, new)
                self.assert_rejected(
                    self.source(declaration, tail),
                    self.table_for("streamFeedback"),
                    self.changed("streamFeedback", "relay"),
                )

    def test_edit_inside_the_pinned_helper_fails(self) -> None:
        helper_edits = {
            "readStreak": (
                self.READ,
                {
                    "fetch result stored": (
                        "        let response = try await fetch()\n",
                        "        let response = try await fetch()\n"
                        "        Self.saved = response\n",
                    ),
                    "escaping fetch kept": (
                        "        fetch: () async throws -> Response\n",
                        "        fetch: @escaping () async throws -> Response\n",
                    ),
                },
            ),
            "askBook": (
                self.ASK_RELAY,
                {
                    # parent near misses, class B
                    "escaping factory stored": (
                        "        makeEndpoint: @Sendable () throws -> Endpoint,\n",
                        "        makeEndpoint: @escaping @Sendable () throws -> Endpoint,\n",
                    ),
                    "Endpoint yielded": (
                        "            let endpoint = try makeEndpoint()\n",
                        "            let endpoint = try makeEndpoint()\n"
                        "            continuation.yield(.request(endpoint))\n",
                    ),
                    "non-protocol consumer": (
                        "client.streamEvents(endpoint)",
                        "Laundry().streamEvents(endpoint)",
                    ),
                },
            ),
            "streamFeedback": (
                self.FEEDBACK_RELAY,
                {
                    "events kept": (
                        "        continuation.finish()\n",
                        "        Self.saved = events\n        continuation.finish()\n",
                    ),
                },
            ),
        }
        for symbol, (helper_text, edits) in helper_edits.items():
            helper, declaration, _, _, tail = self.shape(symbol)
            for label, (old, new) in edits.items():
                with self.subTest(shape=symbol, edit=label):
                    self.assertEqual(helper_text.count(old), 1)
                    edited = helper_text.replace(old, new)
                    if symbol == "streamFeedback":
                        source = self.source(
                            declaration, "enum FeedbackRelay {\n" + edited + "}\n"
                        )
                    else:
                        source = self.source(declaration + edited)
                    self.assert_rejected(
                        source,
                        self.table_for(symbol),
                        self.changed(symbol, helper),
                    )

    def test_helper_must_be_declared_exactly_once(self) -> None:
        overload = self.READ.replace("_ key: String", "_ key: Int")
        for label, members, count in (
            ("helper removed", self.STREAK, 0),
            ("helper overloaded", self.STREAK + self.READ + overload, 2),
        ):
            with self.subTest(case=label):
                self.assert_rejected(
                    self.source(members),
                    self.table_for("readStreak"),
                    r"^reviewed Endpoint consumer site changed: "
                    rf"path={re.escape(self.PATH)}; declaration=readStreak; "
                    rf"same-file helper read must be declared exactly once; found {count}$",
                )
        with self.subTest(case="helper without a body"):
            self.assert_rejected(
                self.source(self.STREAK, "func read(_ key: String) async\n"),
                self.table_for("readStreak"),
                r"^reviewed Endpoint consumer site changed: "
                rf"path={re.escape(self.PATH)}; declaration=readStreak; "
                r"same-file helper read has no body$",
            )
        relay_overload = self.ASK_RELAY.replace(
            "        client: any APIClientProtocol,\n",
            "        tag: String,\n        client: any APIClientProtocol,\n",
        )
        self.assert_rejected(
            self.source(self.ASK + self.ASK_RELAY + relay_overload),
            self.table_for("askBook"),
            r"same-file helper relay must be declared exactly once; found 2$",
        )

    # -- Unpinned sites raise exactly as today ----------------------------------

    def test_same_shape_at_an_unpinned_site_raises_as_today(self) -> None:
        for symbol, reason in self.REASONS.items():
            _, declaration, _, members, tail = self.shape(symbol)
            copy_symbol = symbol + "Again"
            renamed = members.replace(f"func {symbol}(", f"func {copy_symbol}(")
            with self.subTest(shape=symbol, case="copy under another name"):
                # The pinned declaration stays; its unpinned copy fails as today.
                duplicate = declaration.replace(f"func {symbol}(", f"func {copy_symbol}(")
                self.assert_rejected(
                    self.source(members + duplicate, tail),
                    self.table_for(symbol),
                    self.today(copy_symbol, reason),
                )
            with self.subTest(shape=symbol, case="renamed pinned declaration"):
                self.assert_rejected(
                    self.source(renamed, tail),
                    self.table_for(symbol),
                    self.today(copy_symbol, reason),
                )
            with self.subTest(shape=symbol, case="same text in another file"):
                self.assert_rejected(
                    self.source(members, tail),
                    self.table_for(symbol),
                    self.today(symbol, reason, self.OTHER_PATH),
                    path=self.OTHER_PATH,
                    extra_sources={self.PATH: self.source("").encode("utf-8")},
                )
            with self.subTest(shape=symbol, case="pin filed under another declaration"):
                entry = self.table_for(symbol)[(self.PATH, symbol)]
                self.assert_rejected(
                    self.source(members, tail),
                    {(self.PATH, "readTier"): entry},
                    self.today(symbol, reason),
                )

    # -- Stale, needless and ambiguous entries -----------------------------------

    def test_stale_entry_fails(self) -> None:
        with self.subTest(case="declaration removed"):
            self.assert_rejected(
                self.source(self.READ),
                self.table_for("readStreak"),
                self.stale_declaration("readStreak"),
            )
        with self.subTest(case="declaration reshaped so its proof completes"):
            reshaped = (
                "    public func readStreak() async throws -> EngagementRead<StreakState> {\n"
                "        let endpoint = Endpoints.getStreak()\n"
                "        let response: StreakResponse = try await self.apiClient.send(endpoint)\n"
                "        return EngagementRead(value: response.streak)\n"
                "    }\n"
            )
            self.assertEqual(
                self.discover(self.source(reshaped + self.READ), {}),
                [],
            )
            self.assert_rejected(
                self.source(reshaped + self.READ),
                self.table_for("readStreak"),
                self.stale_declaration("readStreak"),
            )
        with self.subTest(case="file is not a current production source"):
            table = {
                **self.table_for("readStreak"),
                **self.table_for("readStreak", self.OTHER_PATH),
            }
            self.assert_rejected(
                self.source(self.STREAK + self.READ),
                table,
                r"^reviewed Endpoint consumer site is stale: "
                rf"path={re.escape(self.OTHER_PATH)}; declaration=readStreak; "
                r"the file is not a current production source$",
            )

    def test_proof_that_completes_without_the_entry_fails(self) -> None:
        with self.subTest(case="factory no longer mapped"):
            source = self.source(self.STREAK + self.READ)
            factories = self.FACTORIES - {"getStreak"}
            self.assertEqual(self.discover(source, {}, factories=factories), [])
            self.assert_rejected(
                source,
                self.table_for("readStreak"),
                self.needless("readStreak"),
                factories=factories,
            )
        with self.subTest(case="pinned declaration that never needed the entry"):
            direct = (
                "    public func readStreak() async throws -> StreakResponse {\n"
                "        try await self.apiClient.send(Endpoints.getStreak())\n"
                "    }\n"
            )
            source = self.source(direct + self.READ)
            self.assertEqual(self.discover(source, {}), [])
            self.assert_rejected(
                source,
                {(self.PATH, "readStreak"): {
                    "helper": "read",
                    "sha256": self.pin(direct, self.READ),
                }},
                self.needless("readStreak"),
            )

    def test_two_declarations_matching_one_pin_fail(self) -> None:
        source = self.source(
            self.STREAK + self.READ,
            "actor ClassPTwin {\n    let apiClient: any APIClientProtocol\n"
            + self.STREAK
            + "}\n",
        )
        self.assert_rejected(
            source,
            self.table_for("readStreak"),
            r"^reviewed Endpoint consumer site is ambiguous: "
            rf"path={re.escape(self.PATH)}; declaration=readStreak; "
            r"2 declarations match the pinned tokens$",
        )

    # -- Where the table is consulted -------------------------------------------

    def test_table_is_consulted_only_at_the_producer_proof_raise(self) -> None:
        with self.subTest(case="result-type proof failure is not exempted"):
            declaration = self.STREAK.replace(
                "-> EngagementRead<StreakState> {", "-> [Endpoint {"
            )
            source = self.source(declaration + self.READ)
            self.assert_rejected(
                source,
                {(self.PATH, "readStreak"): {
                    "helper": "read",
                    "sha256": self.pin(declaration, self.READ),
                }},
                r"^Endpoint producer proof is incomplete: "
                rf"path={re.escape(self.PATH)}; declaration=readStreak@line-\d+; "
                r"alias=return type; ",
            )
        with self.subTest(case="entry checks run in the final pass, with every factory"):
            source = self.source(self.READ)
            self.assertEqual(
                self.discover(source, self.table_for("readStreak"), factories=None),
                [],
            )
            self.assert_rejected(
                source,
                self.table_for("readStreak"),
                self.stale_declaration("readStreak"),
            )


class IOSHistoricalManifestProvenanceCanaries(unittest.TestCase):
    def test_historical_manifest_reproduces_exactly(self) -> None:
        drift.verify_historical_manifest(REPO_ROOT, MANIFEST_PATH)

    def test_tampered_committed_manifest_fails(self) -> None:
        manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
        manifest["operationKeyCount"] += 1
        with tempfile.TemporaryDirectory(
            prefix="chapterflow-ios-manifest-tamper."
        ) as temporary:
            candidate = Path(temporary) / MANIFEST_PATH.name
            candidate.write_text(
                json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(
                drift.DriftError,
                "committed iOS inventory manifest does not reproduce",
            ):
                drift.verify_historical_manifest(REPO_ROOT, candidate)

    def test_missing_historical_revision_fails(self) -> None:
        manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
        manifest["iosSourceRevision"] = "0" * 40
        with tempfile.TemporaryDirectory(
            prefix="chapterflow-ios-manifest-missing-revision."
        ) as temporary:
            candidate = Path(temporary) / MANIFEST_PATH.name
            candidate.write_text(
                json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(
                drift.DriftError,
                "historical iOS source revision does not exist",
            ):
                drift.verify_historical_manifest(REPO_ROOT, candidate)

    def test_shallow_ios_history_fails(self) -> None:
        with tempfile.TemporaryDirectory(
            prefix="chapterflow-ios-shallow-history."
        ) as temporary:
            clone = Path(temporary) / "repo"
            subprocess.run(
                [
                    "git", "clone", "--quiet", "--shared", "--no-checkout",
                    str(REPO_ROOT), str(clone),
                ],
                check=True,
            )
            head = subprocess.run(
                ["git", "rev-parse", "HEAD"],
                cwd=REPO_ROOT,
                check=True,
                stdout=subprocess.PIPE,
                text=True,
            ).stdout.strip()
            subprocess.run(
                ["git", "checkout", "--quiet", "--detach", head],
                cwd=clone,
                check=True,
            )
            (clone / ".git" / "shallow").write_text(head + "\n", encoding="utf-8")
            with self.assertRaisesRegex(
                drift.DriftError,
                "requires non-shallow Git history",
            ):
                drift.verify_historical_manifest(
                    clone,
                    clone / MANIFEST_PATH.relative_to(REPO_ROOT),
                )

    def test_missing_historical_generator_object_fails(self) -> None:
        with tempfile.TemporaryDirectory(
            prefix="chapterflow-ios-missing-history-input."
        ) as temporary:
            repo = Path(temporary) / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "--quiet"], cwd=repo, check=True)
            (repo / "README.md").write_text("fixture\n", encoding="utf-8")
            subprocess.run(["git", "add", "README.md"], cwd=repo, check=True)
            subprocess.run(
                [
                    "git", "-c", "user.name=Contract Canary", "-c",
                    "user.email=contract-canary", "commit", "--quiet",
                    "-m", "fixture",
                ],
                cwd=repo,
                check=True,
            )
            revision = subprocess.run(
                ["git", "rev-parse", "HEAD"],
                cwd=repo,
                check=True,
                stdout=subprocess.PIPE,
                text=True,
            ).stdout.strip()
            manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
            manifest["iosSourceRevision"] = revision
            candidate = Path(temporary) / MANIFEST_PATH.name
            candidate.write_text(
                json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(
                drift.DriftError,
                "missing required input",
            ):
                drift.verify_historical_manifest(repo, candidate)

    def test_backend_manifest_one_byte_mismatch_fails(self) -> None:
        expected = MANIFEST_PATH.read_bytes()
        actual = expected[:-2] + b" \n"
        with self.assertRaisesRegex(
            drift.DriftError,
            "backend manifest copy is not byte-identical",
        ):
            drift.assert_byte_identical(
                "backend manifest copy",
                expected,
                actual,
            )


if __name__ == "__main__":
    unittest.main()
