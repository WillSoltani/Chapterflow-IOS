import Testing
import Foundation
@testable import CoreKit

/// WP-PRIV-02 — the consent choke point (CF-029), RED proof.
///
/// The analytics facade must not emit any optional event before consent is
/// granted, must default to OFF, and must DROP (never buffer) optional events
/// while consent is withheld. These two tests use only the pre-fix constructor
/// surface, so they compile against the baseline and FAIL there (the facade
/// collected by default); after the consent gate lands they pass.
@Suite("Analytics consent gate — default off")
struct AnalyticsConsentGateTests {
    private let fixedNow: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
    private let accountA = "account-v1-\(String(repeating: "a", count: 64))"

    @Test("a fresh in-memory facade drops optional events with no consent granted")
    func defaultDeniedDropsInMemory() async {
        let spy = SpyTransport()
        // Base constructor with NO consent argument: at the pre-fix baseline this
        // delivered; after the fix the default consent is denied so it drops.
        let client = DefaultAnalyticsClient(transport: spy, batchSize: 1, now: fixedNow)

        await client.record(.appOpen)
        await client.flush()

        #expect(await spy.isEmpty)                 // nothing collected without consent
        #expect(await client.bufferedCount == 0)   // dropped, not queued
    }

    @Test("a fresh durable facade drops optional events with no consent granted")
    func defaultDeniedDropsDurable() async throws {
        let applicationSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConsentGateDurable-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: applicationSupport) }
        let spy = SpyTransport()
        let client = try DefaultAnalyticsClient.makeDurable(
            transport: spy,
            batchSize: 100,
            storageNamespace: accountA,
            applicationSupportDirectory: applicationSupport
        )

        await client.record(.appOpen)
        await client.flush()

        #expect(await client.diskQueueCount() == 0) // never queued to disk
        #expect(await spy.isEmpty)
    }
}
