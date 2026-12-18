import AuthKit
import Foundation
import Testing
@testable import AppFeature
@testable import CoreKit

/// WP-WIRE-02 — the live-wiring RED proof for PRIV-02.
///
/// PRIV-02 gave the analytics facade a consent choke point and gave the account
/// a persisted consent decision, but nothing connected them in production:
///
/// - `SessionPrivateGraph` built the durable client with no consent argument, so
///   `makeDurable`'s `.denied` default won even for a reader who had opted in
///   last session (SessionScope.swift:362);
/// - `SettingsModel` fell back to a `PrivacySettingsService` with a no-op
///   `applyConsent`, so toggling consent never reached the facade
///   (SettingsModel.swift:131).
///
/// These tests drive `AccountAnalyticsComposition.make` — the exact seam the
/// production graph now uses — with an in-memory client so the wiring is
/// observable without touching disk. Against the pre-wiring behaviour (initial
/// consent hard-`.denied`, `applyConsent` a no-op) the first and third tests go
/// red; once the seam hydrates from the store and drives `setConsent`, they pass.
@Suite("Account analytics consent wiring")
struct AccountAnalyticsCompositionTests {

    private static func namespace(_ seed: Character) -> String {
        "account-v1-\(String(repeating: seed, count: 64))"
    }

    /// Records every payload the wired client actually delivers.
    private actor RecordingTransport: AnalyticsTransport {
        private(set) var sent: [Data] = []
        func send(path: String, payload: Data) async throws { sent.append(payload) }
        var count: Int { sent.count }
        var isEmpty: Bool { sent.isEmpty }
    }

    private func makeStore() -> UserDefaultsAnalyticsConsentStore {
        UserDefaultsAnalyticsConsentStore(
            defaults: UserDefaults(suiteName: "wire02.consent.\(UUID().uuidString)")!
        )
    }

    private func inMemoryClient(
        _ transport: RecordingTransport
    ) -> (AnalyticsConsent) -> DefaultAnalyticsClient {
        { consent in
            DefaultAnalyticsClient(transport: transport, consent: consent, batchSize: 1)
        }
    }

    @Test("a returning granted account hydrates the facade to collecting")
    func returningGrantedStartsCollecting() async throws {
        let store = makeStore()
        let account = Self.namespace("a")
        // The account opted in during a previous session.
        store.setConsent(.granted, forAccount: account)

        let transport = RecordingTransport()
        let wiring = AccountAnalyticsComposition.make(
            storageNamespace: account,
            store: store,
            makeClient: inMemoryClient(transport)
        )

        await wiring.analytics.record(.appOpen)
        await wiring.analytics.flush()

        // RED at base: with no hydration the client starts .denied and drops this.
        #expect(await transport.count == 1)
    }

    @Test("a fresh account starts denied and A's grant never leaks to B")
    func freshAccountStartsDeniedNoLeak() async throws {
        let store = makeStore()
        // Account A (same durable store) opted in.
        store.setConsent(.granted, forAccount: Self.namespace("a"))

        // Account B has made no decision — B must read its own default.
        let account = Self.namespace("b")
        let transport = RecordingTransport()
        let wiring = AccountAnalyticsComposition.make(
            storageNamespace: account,
            store: store,
            makeClient: inMemoryClient(transport)
        )

        await wiring.analytics.record(.appOpen)
        await wiring.analytics.flush()

        #expect(await transport.isEmpty)
        #expect(await wiring.analytics.bufferedCount == 0) // dropped, never queued
    }

    @Test("toggling consent through the privacy service reaches the live facade")
    func toggleReachesFacade() async throws {
        let store = makeStore()
        let account = Self.namespace("c")
        let transport = RecordingTransport()
        let wiring = AccountAnalyticsComposition.make(
            storageNamespace: account,
            store: store,
            makeClient: inMemoryClient(transport)
        )

        // Starts denied: an optional event is dropped.
        await wiring.analytics.record(.appOpen)
        await wiring.analytics.flush()
        #expect(await transport.isEmpty)

        // The Settings toggle path: persist + apply to the facade.
        await wiring.privacyService.setAnalyticsConsent(.granted)
        #expect(store.consent(forAccount: account) == .granted)

        await wiring.analytics.record(.appOpen)
        await wiring.analytics.flush()

        // RED at base: a no-op applyConsent never reaches setConsent, so the
        // facade stays denied and this event is dropped too.
        #expect(await transport.count == 1)
    }

    @Test("revoking consent through the privacy service silences the facade")
    func revokeReachesFacade() async throws {
        let store = makeStore()
        let account = Self.namespace("d")
        store.setConsent(.granted, forAccount: account)
        let transport = RecordingTransport()
        let wiring = AccountAnalyticsComposition.make(
            storageNamespace: account,
            store: store,
            makeClient: inMemoryClient(transport)
        )

        await wiring.privacyService.setAnalyticsConsent(.denied)

        await wiring.analytics.record(.appOpen)
        await wiring.analytics.flush()

        #expect(await transport.isEmpty)
    }
}
