@testable import AuthKit
import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import AppFeature

/// WIPER (CL-025, D2-UNSYNCED-SIGNOUT = RETAIN_ENCRYPTED_ACCOUNT_BOUND_AND_WARN),
/// invariant 20; red-team Q.
///
/// A sign-out wipes the rebuildable cache of the account that signs out, in
/// THAT account's own store (`SessionPrivateGraph.persistence`,
/// `accounts/<ns>/ChapterFlow.private.store`), keeps its unsynced writes, and
/// warns with the count it kept. `SessionCoordinator` binds that wiper when the
/// scope activates and removes it when the scope ends. The launch composition
/// still assigns a wiper over the shared app store
/// (`LiveAppGraphFactory.makeUnsyncedRetentionWiper`, `ConfiguredAppRootView`);
/// it is never the one that runs. The first two tests pin the factory's own
/// retain-and-warn behaviour; the last two drive a sign-out through the
/// coordinator, seeding the ACCOUNT store, so they fail against the old binding.
@Suite("WIPER — the sign-out wiper is bound to the account's own store", .serialized)
@MainActor
struct UnsyncedRetentionWiperSeamTests {

    @Test("the production composition path assigns a non-nil sign-out cache wiper")
    func productionCompositionAssignsNonNilWiper() throws {
        let persistence = try makeTestPersistenceResources()
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(),
            refresher: StubTokenRefresher()
        )
        #expect(session.unsyncedRetentionWiper == nil)

        session.unsyncedRetentionWiper =
            LiveAppGraphFactory.makeUnsyncedRetentionWiper(persistence: persistence)

        #expect(session.unsyncedRetentionWiper != nil)
    }

    @Test("the wired wiper clears the rebuildable cache but retains unsynced writes and warns")
    func wiredWiperRetainsUnsyncedWritesAndWarns() throws {
        let persistence = try makeTestPersistenceResources()
        let context = persistence.controller.mainContext
        let account = "wiper-account-a"

        context.insert(CachedBook(
            rowId: "\(account):book-a",
            userId: account,
            bookId: "book-a",
            dataJSON: "{}"
        ))
        context.insert(PendingMutation(
            mutationId: "unsynced-a",
            userId: account,
            kindRaw: MutationKind.readingSettings.rawValue,
            payloadJSON: "{\"defaultDepth\":\"hard\"}"
        ))
        try context.save()

        let wiper = LiveAppGraphFactory.makeUnsyncedRetentionWiper(persistence: persistence)
        let warning = try wiper(account)

        // Rebuildable cache cleared for the signed-out account…
        let cachedBooks = try context.fetch(FetchDescriptor<CachedBook>(
            predicate: #Predicate { $0.userId == account }
        ))
        #expect(cachedBooks.isEmpty)
        // …while the unsynced write is RETAINED and a typed warning surfaces.
        let retained = try context.fetch(FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.userId == account }
        ))
        #expect(retained.count == 1)
        #expect(warning == UnsyncedRetentionWarning(accountID: account, retainedWriteCount: 1))
    }

    @Test("a sign-out wipes the account store's cache, keeps its pending write, and Welcome warns once")
    func signOutWipesTheAccountStoreAndRetainsPending() async throws {
        let subject = "wiper-scope-a"
        let shared = try makeTestPersistenceResources()
        let harness = try makeHarness(subject: subject, launchStore: shared)
        await harness.model.reconcileCurrentSession()
        let scope = try #require(harness.model.activeSessionScope)
        let account = try #require(scope.graph?.persistence).controller.mainContext
        #expect(harness.session.unsyncedRetentionWiper != nil, "the activated scope binds its own wiper")

        try seed(account, subject: subject, cached: true, pending: true)
        try seed(account, subject: "wiper-someone-else", cached: true, pending: false)
        try seed(shared.controller.mainContext, subject: subject, cached: true, pending: false)
        #expect(try harness.session.unsyncedRetentionWiper?("wiper-someone-else") == nil,
                "the scope's wiper refuses any account but its own")
        #expect(try cachedCount(account, subject: "wiper-someone-else") == 1)

        await harness.model.signOut()

        #expect(harness.session.authState == .signedOut)
        #expect(try cachedCount(account, subject: subject) == 0, "the account's rebuildable cache is gone")
        #expect(try pendingCount(account, subject: subject) == 1, "its unsynced write is kept")
        #expect(try cachedCount(shared.controller.mainContext, subject: subject) == 1,
                "no store but the signing-out account's own is wiped")
        #expect(harness.session.unsyncedRetentionWiper == nil, "the wiper does not outlive its scope")

        let welcome = makeWelcomeModel(harness.session)
        #expect(welcome.unsyncedRetainedWriteCount == 1, "the count equals the rows kept")
        #expect(makeWelcomeModel(harness.session).unsyncedRetainedWriteCount == nil, "shown once")
    }

    @Test("a confirmed deactivation whose local sign-out fails still wipes only the account's cache and warns once")
    func deactivationWithFailedLocalSignOutWipesTheAccountStore() async throws {
        let subject = "wiper-deactivated-a"
        let shared = try makeTestPersistenceResources()
        let harness = try makeHarness(subject: subject, launchStore: shared, localSignOutFails: true)
        await harness.model.reconcileCurrentSession()
        let scope = try #require(harness.model.activeSessionScope)
        let account = try #require(scope.graph?.persistence).controller.mainContext
        try seed(account, subject: subject, cached: true, pending: true)
        try seed(shared.controller.mainContext, subject: subject, cached: true, pending: false)

        // What the Settings flow runs once the server confirmed deactivation.
        await harness.model.signOutAfterAccountDeactivation()

        #expect(harness.session.authState == .signedOut, "ended whatever the local sign-out returned")
        #expect(harness.model.activeSessionScope == nil)
        #expect(try cachedCount(account, subject: subject) == 0, "the account's rebuildable cache is gone")
        #expect(try pendingCount(account, subject: subject) == 1, "the account comes back, so its write is kept")
        #expect(try cachedCount(shared.controller.mainContext, subject: subject) == 1,
                "no store but the deactivated account's own is wiped")
        let welcome = makeWelcomeModel(harness.session)
        #expect(welcome.unsyncedRetainedWriteCount == 1, "the count equals the rows kept")
        #expect(makeWelcomeModel(harness.session).unsyncedRetainedWriteCount == nil, "shown once")
    }

    @Test("a sign-out with no activated scope runs no wiper and records no warning")
    func signOutWithNoActivatedScopeRunsNoWiper() async throws {
        let subject = "wiper-failure-a"
        let shared = try makeTestPersistenceResources()
        let harness = try makeHarness(subject: subject, launchStore: shared, scopeFails: true)
        await harness.model.reconcileCurrentSession()
        try #require(harness.model.sessionScopePhase == .failure)
        try seed(shared.controller.mainContext, subject: subject, cached: true, pending: true)

        await harness.model.signOut()

        #expect(harness.session.authState == .signedOut)
        #expect(try cachedCount(shared.controller.mainContext, subject: subject) == 1, "the shared store is untouched")
        #expect(harness.session.lastUnsyncedRetentionWarning == nil)
        #expect(makeWelcomeModel(harness.session).unsyncedRetainedWriteCount == nil)
    }

    @Test("a sign-out while the scope is still preparing runs no wiper, not even the launch's")
    func signOutWhilePreparingRunsNoWiper() async throws {
        let subject = "wiper-preparing-a"
        let shared = try makeTestPersistenceResources()
        let harness = try makeHarness(subject: subject, launchStore: shared, scopeSuspends: true)
        let reconcile = Task { await harness.model.reconcileCurrentSession() }
        defer { reconcile.cancel() }
        try #require(await stackEventually { harness.model.sessionScopePhase == .preparing })
        try seed(shared.controller.mainContext, subject: subject, cached: true, pending: true)

        await harness.model.signOut()

        #expect(harness.session.authState == .signedOut)
        #expect(try cachedCount(shared.controller.mainContext, subject: subject) == 1, "the shared store is untouched")
        #expect(harness.session.lastUnsyncedRetentionWarning == nil)
    }

    // MARK: - Harness

    private struct Harness {
        let session: SessionManager
        let model: AppModel
    }

    private struct ScopeBuildFailure: Error {}

    /// A signed-in hermetic session whose launch composition bound the shared
    /// store's wiper, exactly as `LiveAppGraphFactory.makeConfiguredGraph` does,
    /// and whose scopes are built by the production `DefaultSessionScopeFactory`.
    private func makeHarness(
        subject: String,
        launchStore: AppPersistenceResources,
        scopeFails: Bool = false,
        scopeSuspends: Bool = false,
        localSignOutFails: Bool = false
    ) throws -> Harness {
        let identity = try makeStackIdentity(subject)
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeStackTokens(subject: subject, marker: "a")),
            hermeticIdentity: identity
        )
        if localSignOutFails { session.hermeticSignOut = { false } }
        session.unsyncedRetentionWiper = LiveAppGraphFactory.makeUnsyncedRetentionWiper(persistence: launchStore)
        let host = makeStackHost()
        let config = makeStackConfig(host: host)
        let urlSession = ScriptedStackURLProtocol.session(host: host) { _ in
            ScriptedHTTPReply(status: 200, body: Data("{}".utf8))
        }
        let factory = DefaultSessionScopeFactory(
            config: config,
            apiClientFactory: LiveAPIClientComposition(
                config: config.value,
                tokenProvider: session,
                session: urlSession,
                reporter: NoopCrashReporter(),
                initialSessionState: .signedIn
            ).clientFactory,
            session: session,
            persistenceLoader: InMemoryAccountPersistenceLoader(
                root: FileManager.default.temporaryDirectory.appending(path: "cf-wiper-\(UUID().uuidString)")
            ),
            reachability: ReachabilityService(),
            backgroundBroker: SessionBackgroundWorkBroker()
        )
        let model = makeTestAppModel(session: session, scopeBuilder: { context in
            if scopeFails { throw ScopeBuildFailure() }
            // Answers cancellation, so the sign-out's cancel ends it.
            if scopeSuspends { try await Task.sleep(for: .seconds(60)) }
            return try await factory.make(context: context)
        })
        return Harness(session: session, model: model)
    }

    private func makeWelcomeModel(_ session: SessionManager) -> AuthFlowModel {
        AuthFlowModel(
            authService: AuthService(config: makeTestValidatedConfig().value),
            sessionManager: session,
            lifecycleNoticeStore: NoopAccountLifecycleNoticeStore(),
            pendingVerificationStore: UserDefaultsPendingVerificationStore(
                defaults: UserDefaults(suiteName: "cf-wiper-pending-\(UUID().uuidString)") ?? .standard
            )
        )
    }

    private func seed(_ context: ModelContext, subject: String, cached: Bool, pending: Bool) throws {
        if cached {
            context.insert(CachedBook(rowId: "\(subject):book-a", userId: subject, bookId: "book-a", dataJSON: "{}"))
        }
        if pending {
            context.insert(PendingMutation(
                mutationId: "unsynced-\(subject)",
                userId: subject,
                kindRaw: MutationKind.readingSettings.rawValue,
                payloadJSON: "{\"defaultDepth\":\"hard\"}"
            ))
        }
        try context.save()
    }

    private func cachedCount(_ context: ModelContext, subject: String) throws -> Int {
        try context.fetchCount(FetchDescriptor<CachedBook>(predicate: #Predicate { $0.userId == subject }))
    }

    private func pendingCount(_ context: ModelContext, subject: String) throws -> Int {
        try context.fetchCount(FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.userId == subject }))
    }
}
