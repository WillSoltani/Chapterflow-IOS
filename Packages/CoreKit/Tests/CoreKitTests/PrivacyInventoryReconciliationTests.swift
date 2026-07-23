import Testing
import Foundation
@testable import CoreKit

/// WP-PRIV-02 — CF-054: the committed privacy inventory is mechanically
/// reconciled with the runtime collection surface, and the always-on minimum
/// diagnostics carry no identifiers or content.
///
/// This is the falsifiable form of the "privacy manifest is reconciled with
/// runtime collection" obligation: if an analytics emitter exists that is not in
/// `docs/privacy-inventory.json` (or vice versa), or a field drifts, the test
/// fails. G-1 is satisfied mechanically, not by prose.
@Suite("Privacy inventory reconciliation")
struct PrivacyInventoryReconciliationTests {

    /// Walks up from this source file to the monorepo root (the directory that
    /// contains `ChapterFlow.xcodeproj`). Returns nil for an isolated checkout.
    static func repoRoot(from filePath: String = #filePath) -> URL? {
        var dir = URL(fileURLWithPath: filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("ChapterFlow.xcodeproj").path
            ) {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    private func loadInventory() throws -> PrivacyInventory {
        let root = try #require(Self.repoRoot(), "repo root not found from #filePath")
        let url = root.appendingPathComponent("docs/privacy-inventory.json")
        let data = try Data(contentsOf: url)
        return try PrivacyInventory.decode(from: data)
    }

    private func withKnownIssueIfNoRepo(_ body: () throws -> Void) throws {
        if Self.repoRoot() == nil {
            withKnownIssue("privacy inventory unavailable outside the monorepo") {
                try body()
            }
        } else {
            try body()
        }
    }

    // MARK: - Emitter ⇄ inventory reconciliation

    @Test("every runtime emitter is in the inventory and vice versa")
    func emitterSurfaceReconciles() throws {
        try withKnownIssueIfNoRepo {
            let inventory = try loadInventory()
            let inventoryNames = Set(inventory.signals.map(\.name))
            let surfaceNames = Set(AnalyticsCollectionSurface.allSignals.map(\.name))

            let missingFromInventory = surfaceNames.subtracting(inventoryNames)
            #expect(missingFromInventory.isEmpty,
                    "emitters missing from docs/privacy-inventory.json: \(missingFromInventory.sorted())")

            let phantomEntries = inventoryNames.subtracting(surfaceNames)
            #expect(phantomEntries.isEmpty,
                    "inventory entries with no runtime emitter: \(phantomEntries.sorted())")
        }
    }

    @Test("each signal's consent class and fields match the runtime surface")
    func consentClassAndFieldsReconcile() throws {
        try withKnownIssueIfNoRepo {
            let inventory = try loadInventory()
            let byName = Dictionary(
                uniqueKeysWithValues: inventory.signals.map { ($0.name, $0) }
            )
            for signal in AnalyticsCollectionSurface.allSignals {
                let entry = try #require(byName[signal.name], "missing inventory entry: \(signal.name)")
                #expect(entry.consentClass == signal.consentClass,
                        "consent class mismatch for \(signal.name)")
                #expect(entry.fields.sorted() == signal.fields,
                        "field mismatch for \(signal.name): inventory \(entry.fields.sorted()) vs runtime \(signal.fields)")
            }
        }
    }

    @Test("optional analytics is the gated class; diagnostics are the only always-on class")
    func consentClassPartition() throws {
        try withKnownIssueIfNoRepo {
            let inventory = try loadInventory()
            let optional = inventory.signals.filter { $0.consentClass == .optionalAnalytics }
            let required = inventory.signals.filter { $0.consentClass == .requiredDiagnostic }

            // Every typed funnel event is optional-analytics (consent-gated).
            let optionalNames = Set(optional.map(\.name))
            for event in AnalyticsEvent.funnelSurface {
                #expect(optionalNames.contains(event.name),
                        "funnel event \(event.name) must be optional-analytics")
            }
            // The always-on minimum is exactly the required diagnostics.
            #expect(Set(required.map(\.name)) == ["api_observation_health", "crash_report"])
        }
    }

    // MARK: - Real call-site scan (CF-054 falsifiability)

    /// Production Swift sources that can emit through the analytics facade:
    /// every `.swift` under a package `Sources/` tree and the app host, excluding
    /// build artifacts, checkouts, and test targets.
    private func productionSwiftSources(root: URL) -> [URL] {
        var files: [URL] = []
        for top in ["Packages", "ChapterFlow"] {
            let base = root.appendingPathComponent(top)
            guard let walker = FileManager.default.enumerator(
                at: base,
                includingPropertiesForKeys: nil
            ) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let path = url.path
                if path.contains("/.build/") || path.contains("/Tests/")
                    || path.contains("/checkouts/") || path.contains("/.git/") {
                    continue
                }
                files.append(url)
            }
        }
        return files
    }

    /// Extracts every free-form emitter name literal actually passed to the
    /// facade — `.custom(name: "…")` and `beacon("…")`/`beacon(name: "…")` — from
    /// real source. This walks the RUNTIME call sites, not a hand-curated list,
    /// so a new emitter added anywhere is discovered mechanically.
    private func emittedCustomAndBeaconNames(in files: [URL]) throws -> Set<String> {
        let patterns = [
            #"\.custom\(name:\s*"([^"]+)""#,
            #"\.beacon\(\s*"([^"]+)""#,
            #"\bbeacon\(name:\s*"([^"]+)""#
        ]
        let regexes = try patterns.map {
            try NSRegularExpression(pattern: $0)
        }
        var names: Set<String> = []
        for url in files {
            guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let range = NSRange(source.startIndex..., in: source)
            for regex in regexes {
                for match in regex.matches(in: source, range: range) {
                    guard let r = Range(match.range(at: 1), in: source) else { continue }
                    names.insert(String(source[r]))
                }
            }
        }
        return names
    }

    @Test("every real .custom/beacon call-site name is a registered, inventoried signal")
    func customAndBeaconCallSitesReconcile() throws {
        try withKnownIssueIfNoRepo {
            let root = try #require(Self.repoRoot())
            let sources = productionSwiftSources(root: root)
            #expect(!sources.isEmpty, "no production Swift sources found to scan")

            let emitted = try emittedCustomAndBeaconNames(in: sources)
            #expect(!emitted.isEmpty, "call-site scan found no .custom/beacon emitters — scan is broken")

            let registered = Set(AnalyticsCollectionSurface.customAndBeaconSignals.map(\.name))

            // Any real emitter not registered in the runtime surface fails here —
            // the exact hole that let a fake emitter slip past before.
            let unregistered = emitted.subtracting(registered)
            #expect(unregistered.isEmpty,
                    "real .custom/beacon emitters missing from AnalyticsCollectionSurface: \(unregistered.sorted())")

            // A registry entry with no live call site is stale and must be pruned.
            let phantom = registered.subtracting(emitted)
            #expect(phantom.isEmpty,
                    "registered custom/beacon signals with no live call site: \(phantom.sorted())")

            // And every discovered emitter must also be in the committed inventory.
            let inventoryNames = Set(try loadInventory().signals.map(\.name))
            let missingFromInventory = emitted.subtracting(inventoryNames)
            #expect(missingFromInventory.isEmpty,
                    "real emitters missing from docs/privacy-inventory.json: \(missingFromInventory.sorted())")
        }
    }

    // MARK: - Typed funnel ⇄ enum-declaration reconciliation (CF-054 falsifiability)

    /// The Swift case identifier for an event value, recovered by reflection: an
    /// enum's `Mirror` child carries the case name as its label, and a no-payload
    /// case (no children) reflects to its bare case name via `description`.
    private func caseLabel(_ event: AnalyticsEvent) -> String {
        let mirror = Mirror(reflecting: event)
        if let label = mirror.children.first?.label { return label }
        return String(describing: event)
    }

    /// Extracts every case identifier DECLARED in the `AnalyticsEvent` enum from
    /// real source. A declaration is `case <identifier>`; an exhaustive-switch arm
    /// is `case .<identifier>` (a dot follows `case`), so requiring the capture to
    /// begin with an identifier character rules switch arms out. This walks the
    /// real enum, not a hand-curated mirror of it.
    private func declaredAnalyticsEventCases(root: URL) throws -> Set<String> {
        let url = root.appendingPathComponent(
            "Packages/CoreKit/Sources/CoreKit/Analytics/AnalyticsEvent.swift"
        )
        let source = try String(contentsOf: url, encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"(?m)^\s*case\s+([a-zA-Z_][a-zA-Z0-9_]*)"#)
        let range = NSRange(source.startIndex..., in: source)
        var names: Set<String> = []
        for match in regex.matches(in: source, range: range) {
            guard let r = Range(match.range(at: 1), in: source) else { continue }
            names.insert(String(source[r]))
        }
        return names
    }

    /// The typed-event twin of `customAndBeaconCallSitesReconcile`.
    ///
    /// `funnelSurface` is a hand-written array literal, and Swift does not force it
    /// to stay complete the way it forces the `name`/`properties` switches to be
    /// exhaustive. So a new typed `AnalyticsEvent` case could be added (with its
    /// compiler-required `name`/`properties` arms) and emitted through the facade,
    /// yet be absent from `funnelSurface` — and therefore from `allSignals` and
    /// every inventory reconciliation. This scans the enum's real declared cases
    /// and fails if any is missing from `funnelSurface`, closing the typed path of
    /// the exact CF-054 hole the `.custom`/`beacon` scan closes for the free-form
    /// path. Once a case is forced into `funnelSurface`, `emitterSurfaceReconciles`
    /// forces it into `docs/privacy-inventory.json` too.
    @Test("every declared AnalyticsEvent case is represented in funnelSurface")
    func typedFunnelCasesReconcile() throws {
        try withKnownIssueIfNoRepo {
            let root = try #require(Self.repoRoot())
            let declared = try declaredAnalyticsEventCases(root: root)
            #expect(!declared.isEmpty,
                    "case-declaration scan found no AnalyticsEvent cases — scan is broken")

            // `.custom` is the caller-named escape hatch, reconciled by the real
            // `.custom`/`beacon` call-site scan rather than by `funnelSurface`.
            let expectedFunnelCases = declared.subtracting(["custom"])
            let representedCases = Set(AnalyticsEvent.funnelSurface.map(caseLabel))

            // A declared typed case absent from funnelSurface is invisible to the
            // inventory — the typed twin of the free-form emitter hole. Fail loudly.
            let missingFromSurface = expectedFunnelCases.subtracting(representedCases)
            #expect(missingFromSurface.isEmpty,
                    "AnalyticsEvent cases missing from funnelSurface (so absent from the privacy inventory): \(missingFromSurface.sorted())")

            // A funnelSurface entry whose case no longer exists is stale drift.
            let phantom = representedCases.subtracting(expectedFunnelCases)
            #expect(phantom.isEmpty,
                    "funnelSurface entries with no matching AnalyticsEvent case: \(phantom.sorted())")
        }
    }

    // MARK: - Minimum-diagnostics privacy schema (AGENTS §12)

    @Test("api health diagnostics allow only method, safe path, status, timing, requestId")
    func apiHealthDiagnosticFieldsAreSafe() throws {
        try withKnownIssueIfNoRepo {
            let inventory = try loadInventory()
            let entry = try #require(
                inventory.signals.first { $0.name == "api_observation_health" }
            )
            #expect(entry.consentClass == .requiredDiagnostic)
            // Reconcile against the recorder's single source of truth, not a
            // literal duplicated here (which would be self-comparison).
            #expect(Set(entry.fields)
                    == Set(APIObservationHealthRecorder.privacySafeDiagnosticFieldKeys))
        }
    }

    // MARK: - Always-on diagnostics grounded in real emitter types (CF-054)

    /// The two always-on required diagnostics are reconciled against the REAL
    /// runtime emitter types, not a hand-authored twin of the inventory. This is
    /// what breaks the earlier circular check (both sides hand-authored) for the
    /// `crash_report`/`api_observation_health` rows:
    ///
    /// - `crash_report`'s fields must equal the reflected ``CrashBreadcrumb``
    ///   payload the always-on ``CrashReporter`` emits. A fabricated field set
    ///   (e.g. the former `["type", "count"]`, which no emitter produces) fails.
    /// - `api_observation_health`'s fields must equal
    ///   ``APIObservationHealthRecorder/privacySafeDiagnosticFieldKeys``, and every
    ///   such key must project onto a real, non-identifying stored property of
    ///   `APIRequestObservation`.
    ///
    /// So a fabricated diagnostic row (a name/field set no emitter type produces)
    /// fails here, and a real emitter type dropped from the inventory fails too.
    @Test("required diagnostics reconcile against the real crash + api-health emitter types")
    func requiredDiagnosticsAreGroundedInRealEmitterTypes() throws {
        // --- crash_report is exactly the real CrashBreadcrumb payload ---
        let breadcrumbFields = Mirror(reflecting: CrashBreadcrumb(category: "", message: ""))
            .children.compactMap(\.label).sorted()
        #expect(!breadcrumbFields.isEmpty,
                "CrashBreadcrumb reflection yielded no fields — grounding is broken")

        let crashSignal = try #require(
            AnalyticsCollectionSurface.requiredDiagnostics.first { $0.name == "crash_report" },
            "crash_report missing from runtime requiredDiagnostics"
        )
        #expect(crashSignal.fields == breadcrumbFields,
                "crash_report fields \(crashSignal.fields) drifted from the real CrashBreadcrumb payload \(breadcrumbFields)")

        // --- api_observation_health is the recorder's privacy-safe projection ---
        let apiSignal = try #require(
            AnalyticsCollectionSurface.requiredDiagnostics.first { $0.name == "api_observation_health" },
            "api_observation_health missing from runtime requiredDiagnostics"
        )
        #expect(apiSignal.fields
                == APIObservationHealthRecorder.privacySafeDiagnosticFieldKeys.sorted())

        let sample = APIRequestObservation(
            method: .get, route: "/book/me", attempt: 1, elapsed: .milliseconds(1),
            outcome: .success, statusCode: 200, requestId: nil, retryDisposition: .final
        )
        let realProperties = Set(Mirror(reflecting: sample).children.compactMap(\.label))
        // Each privacy-safe key is a curated projection of one real, non-identifying
        // stored property; a key with no backing property would be fabricated.
        let projection: [String: String] = [
            "method": "method", "route": "route",
            "status": "statusCode", "timing": "elapsed", "requestId": "requestId"
        ]
        for key in APIObservationHealthRecorder.privacySafeDiagnosticFieldKeys {
            let backing = try #require(projection[key],
                "api-health field \(key) has no backing APIRequestObservation property")
            #expect(realProperties.contains(backing),
                    "api-health field \(key) projects to missing property \(backing)")
        }

        // --- exactly these two always-on rows, no fabricated extras ---
        #expect(Set(AnalyticsCollectionSurface.requiredDiagnostics.map(\.name))
                == ["api_observation_health", "crash_report"])

        // --- and the committed inventory's always-on rows equal the grounded set ---
        try withKnownIssueIfNoRepo {
            let inventory = try loadInventory()
            let inventoryRequired = inventory.signals
                .filter { $0.consentClass == .requiredDiagnostic }
            let inventoryByName = Dictionary(
                uniqueKeysWithValues: inventoryRequired.map { ($0.name, $0) }
            )
            // A fabricated inventory diagnostic (or a dropped real one) fails here.
            #expect(Set(inventoryRequired.map(\.name)) == ["api_observation_health", "crash_report"])

            for signal in AnalyticsCollectionSurface.requiredDiagnostics {
                let entry = try #require(inventoryByName[signal.name],
                    "inventory missing always-on diagnostic \(signal.name)")
                #expect(entry.fields.sorted() == signal.fields,
                        "inventory \(signal.name) fields \(entry.fields.sorted()) drifted from grounded surface \(signal.fields)")
            }
        }
    }

    @Test("APIRequestObservation carries only privacy-safe non-identifying fields")
    func healthRecorderSchemaHasNoIdentifiers() {
        let observation = APIRequestObservation(
            method: .get,
            route: "/book/me",
            attempt: 1,
            elapsed: .milliseconds(12),
            outcome: .success,
            statusCode: 200,
            requestId: nil,
            retryDisposition: .final
        )
        let labels = Set(Mirror(reflecting: observation).children.compactMap(\.label))

        // Exact allow-list: any added field forces a review here and fails.
        #expect(labels == [
            "method", "route", "attempt", "elapsed",
            "outcome", "statusCode", "requestId", "retryDisposition"
        ])

        // No identifier/content-bearing field may ever appear.
        let forbidden: Set<String> = [
            "userId", "accountId", "email", "token", "authorization",
            "body", "payload", "deviceId", "name", "url", "query", "content"
        ]
        #expect(labels.isDisjoint(with: forbidden))
    }
}
