import AuthKit
import Foundation
import Networking
import Persistence
import SocialFeature
import SwiftData
import Testing
@testable import AppFeature
@testable import CoreKit

/// WP-WIRE-02 — production-seam regression guard.
///
/// `AccountAnalyticsCompositionTests` proves the `AccountAnalyticsComposition.make`
/// *helper* is correct, but nothing there asserts that PRODUCTION is wired to it.
/// Two seams actually closed the PRIV-02 finding, and both could silently
/// regress with every helper test still green:
///
///   (a) `SessionPrivateGraph` builds its analytics THROUGH `make(...)`, so the
///       account-scoped `privacyService` drives the *same* live facade
///       (`SessionScope.swift`).
///   (b) `SessionFeatureModels` forwards `graph.privacyService` into
///       `SettingsModel`, so the Settings consent toggle reaches that live
///       facade instead of a no-op default (`SessionFeatureModels.swift`).
///
/// These tests stand up the REAL production graph directly — the real
/// `DefaultSessionScopeFactory` plus the real production `SessionFeatureModels`
/// initializer — and observe the *facade* effect: once consent is granted an
/// optional event is actually collected (it lands in the durable client's disk
/// queue); while denied it is dropped. Reverting either seam — dropping the
/// `privacyService: graph.privacyService` hand-off, or rebuilding analytics via
/// `makeDurable` without the consent wiring — leaves the facade `.denied`, so the
/// collected-count assertion goes red (verified by mutation).
///
/// The graph is built directly (no `AppModel` / coordinator / reconcile) so the
/// assertions are deterministic under the parallel suite. Persistence is
/// in-memory and every run uses a unique account namespace, so the durable
/// analytics disk queue and the `UserDefaults` consent store never contaminate
/// across runs.
@Suite("Account analytics production graph seam")
@MainActor
struct AccountAnalyticsGraphSeamTests {

    /// Seam (a): the graph's own `privacyService` drives the graph's own live
    /// analytics facade. If `SessionScope` stops building analytics through
    /// `AccountAnalyticsComposition.make`, this toggle no longer reaches the
    /// facade and the granted event is never collected.
    @Test("graph privacyService drives the graph's live analytics facade")
    func graphPrivacyServiceDrivesFacade() async throws {
        let graph = try await makeProductionGraph()

        // Deny-by-default: an optional event is dropped, nothing is queued.
        await graph.analytics.record(.appOpen)
        #expect(await graph.analytics.diskQueueCount() == 0)

        // The consent seam: grant through the graph's own privacy service.
        await graph.privacyService.setAnalyticsConsent(.granted)

        // Granted now reaches the live facade, so the event is collected.
        await graph.analytics.record(.appOpen)
        #expect(await graph.analytics.diskQueueCount() == 1)
    }

    /// Seam (b): the production `SessionFeatureModels` initializer forwards
    /// `graph.privacyService` into `SettingsModel`, so the real Settings toggle
    /// reaches the graph's live analytics facade. Dropping that hand-off makes
    /// `SettingsModel` fall back to its no-op default and the granted event is
    /// never collected.
    @Test("the Settings consent toggle reaches the live analytics facade")
    func settingsToggleReachesFacade() async throws {
        let graph = try await makeProductionGraph()
        // The exact production seam: the initializer that must forward
        // `graph.privacyService` into `SettingsModel`.
        let owner = SessionFeatureModels(
            scopeID: graph.context.instanceID,
            graph: graph,
            onSignOut: {},
            onAccountDeleted: {}
        )

        // Deny-by-default: the Settings model reports off; nothing collected.
        #expect(owner.settings.analyticsConsentEnabled == false)
        await graph.analytics.record(.appOpen)
        #expect(await graph.analytics.diskQueueCount() == 0)

        // Drive the real production Settings consent toggle.
        await owner.settings.setAnalyticsConsent(true)

        // The toggle must have reached graph.analytics.setConsent(.granted).
        #expect(owner.settings.analyticsConsentEnabled == true)
        await graph.analytics.record(.appOpen)
        #expect(await graph.analytics.diskQueueCount() == 1)
    }

    // MARK: - Real production graph, built directly

    private func makeProductionGraph() async throws -> SessionPrivateGraph {
        try await makeSeamProductionGraph()
    }
}

// MARK: - WP-SAFE-02 production seam

/// The safety half of the same argument, and a gap an independent-revert
/// red-team found: every durability assertion WP-SAFE-02 makes is made against a
/// `LiveSocialRepository` a test constructed itself, with a container and an
/// account. Production builds that repository in exactly one place, and nothing
/// asserted that the place hands it either one.
///
/// Without them `SafetyJournal.isAvailable` is `false`, so on a real device every
/// block throws `SafetyJournalUnavailable`, nothing is journaled, nothing drains,
/// and the whole package is inert while its own package suite stays green.
///
/// Red proof: dropping `container:` / `accountID:` from the `LiveSocialRepository`
/// construction in `SessionScope.swift` makes both tests here fail.
@Suite("WP-SAFE-02 durable safety production seam")
@MainActor
struct DurableSafetyGraphSeamTests {

    @Test("the production graph's social repository journals a block durably")
    func productionSocialRepositoryJournalsBlocks() async throws {
        let graph = try await makeSeamProductionGraph()

        try await graph.socialRepository.blockUser(userId: "partner-1")

        let context = ModelContext(graph.persistence.controller.container)
        let rows = try context.fetch(FetchDescriptor<PendingMutation>())
            .filter { $0.kindRaw == MutationKind.safetyBlock.rawValue }
        #expect(
            rows.count == 1,
            "the production social repository has nowhere durable to record a block"
        )
        #expect(
            rows.first?.userId == graph.context.accountID,
            "durable safety work was recorded outside the acting account"
        )
        #expect(await graph.socialRepository.isBlocked(userId: "partner-1"))
    }

    @Test("the production graph's social repository journals a report durably")
    func productionSocialRepositoryJournalsReports() async throws {
        let graph = try await makeSeamProductionGraph()

        let key = try await graph.socialRepository.submitReport(
            targetUserId: "partner-1",
            contentId: nil,
            contentType: "public_profile",
            reason: .harassment,
            details: nil
        )
        #expect(!key.isEmpty)

        let context = ModelContext(graph.persistence.controller.container)
        let rows = try context.fetch(FetchDescriptor<PendingMutation>())
            .filter { $0.kindRaw == MutationKind.safetyReport.rawValue }
        #expect(rows.count == 1, "a report filed in production was never written down")
        #expect(rows.first?.userId == graph.context.accountID)
        // Recorded, and honest about it: nothing here has reached a server.
        let state = await graph.socialRepository.reportDeliveryState(reportKey: key)
        #expect(state == .queued)
        #expect(state != .confirmed)
    }
}

// MARK: - Shared production graph

@MainActor
private func makeSeamProductionGraph() async throws -> SessionPrivateGraph {
    let config = makeTestValidatedConfig()
    // Unique subject → unique storageNamespace → fresh durable analytics
    // disk queue and consent store on every run (no cross-run contamination).
    let subject = "wire02-seam-\(UUID().uuidString)"
    let identity = try #require(SessionIdentity(
        subject: subject,
        username: "Reader",
        email: nil,
        source: .cognitoUserPool
    ))
    let session = SessionManager(
        tokenStore: InMemoryTokenStore(tokens: StoredTokens(
            idToken: "id-\(subject)",
            accessToken: "access-\(subject)",
            refreshToken: "refresh-\(subject)",
            expiresAt: Date().addingTimeInterval(3_600)
        )),
        refresher: StubTokenRefresher(),
        hermeticIdentity: identity
    )
    let factory = DefaultSessionScopeFactory(
        config: config,
        apiClientFactory: LiveAPIClientFactory(
            config: config.value,
            session: URLSession(configuration: .ephemeral),
            observer: NoopAPIClientObserver()
        ),
        session: session,
        persistenceLoader: InMemoryAccountPersistenceLoader(
            root: FileManager.default.temporaryDirectory
                .appending(path: "cf-wire02-seam-\(UUID().uuidString)")
        ),
        reachability: ReachabilityService(),
        backgroundBroker: SessionBackgroundWorkBroker()
    )
    let context = AccountContext(identity: identity, config: config)
    let scope = try await factory.make(context: context)
    return try #require(scope.graph)
}
