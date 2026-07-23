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

    // MARK: - Minimum-diagnostics privacy schema (AGENTS §12)

    @Test("api health diagnostics allow only method, safe path, status, timing, requestId")
    func apiHealthDiagnosticFieldsAreSafe() throws {
        try withKnownIssueIfNoRepo {
            let inventory = try loadInventory()
            let entry = try #require(
                inventory.signals.first { $0.name == "api_observation_health" }
            )
            #expect(entry.consentClass == .requiredDiagnostic)
            #expect(Set(entry.fields) == ["method", "route", "status", "timing", "requestId"])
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
