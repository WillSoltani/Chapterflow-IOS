@testable import AuthKit
import CoreKit
import Foundation
import Networking
import os
import Persistence
@testable import SettingsFeature
import Testing
@testable import AppFeature

// W5-SIGNIN-ACCOUNT stage 4: the session ends the server decides.
// - REMOTE-DELETE (CL-026, red-team S): a `403 account_deleted` for the current
//   account ends its session once, records the purge debt before the teardown,
//   never resumes the scope and claims no removal it did not measure.
// - LAUNCH-PURGE (CL-027, red-team T/U) and SPOTLIGHT (CL-161, red-team V): no
//   scope opens for an account a purge is owed for, in either order of the
//   launch race; another account is untouched; a found debt drops Spotlight.
// - DEACTIVATE (CL-028, red-team W): after the deactivate 200 nothing carrying
//   the account's bearer is sent, and the scope never resumes.
//
// The 403 body is quoted from the deployed backend, `~/cf-wt/backend-ref` @
// ef6f6a7ee, `app/app/api/book/_lib/account-guard.ts:119-125`
// (`throw new BookApiError(403, "account_deleted", "This account has been
// deleted and is no longer accessible.")`) in the envelope of
// `lib/api/error-envelope.ts:55-64`. The deactivate 200 is
// `me/account/deactivate/route.ts:24-77` (`{ success: true, redirectTo }`), the
// unregister 200 `me/devices/unregister/route.ts:27` (`{ unregistered: true }`).

private enum DeployedAccountWire {
    static let accountDeleted = Data(#"""
    {"error":{"code":"account_deleted","message":"This account has been deleted and is no longer accessible.","requestId":"req-deleted"}}
    """#.utf8)
    static let deactivated = Data(#"{"success":true,"redirectTo":"/auth/logout"}"#.utf8)
    static let unregistered = Data(#"{"unregistered":true}"#.utf8)
}

// MARK: - Recorders

@MainActor
private final class NoticeRecorder: AccountLifecycleNoticeStoring {
    private(set) var recorded: [AccountLifecycleNotice] = []
    func record(_ notice: AccountLifecycleNotice) { recorded.append(notice) }
    func takePending() -> AccountLifecycleNotice? { recorded.last }
}

@MainActor
private final class CountingDebtStore: AccountPurgeDebtStoring {
    private(set) var recordCount = 0
    private var debt: AccountPurgeDebt?
    func record(_ debt: AccountPurgeDebt) {
        recordCount += 1
        self.debt = debt
    }
    func pending() -> AccountPurgeDebt? { debt }
    func settle() { debt = nil }
}

@MainActor
private final class Counter {
    private(set) var value = 0
    func bump() { value += 1 }
}

@MainActor
private final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// What the scripted transport saw: the path and the bearer of every request.
private final class RequestLog: Sendable {
    private let entries = OSAllocatedUnfairLock(initialState: [(path: String, bearer: String?)]())
    func record(_ request: URLRequest) {
        let entry = (path: request.url?.path ?? "", bearer: ScriptedStackURLProtocol.bearer(of: request))
        entries.withLock { $0.append(entry) }
    }
    var all: [(path: String, bearer: String?)] { entries.withLock { $0 } }
}

// MARK: - Composition

private let accountA = "account-a"

@MainActor
private func makeIdentity(_ subject: String) throws -> SessionIdentity {
    try #require(SessionIdentity(subject: subject, username: "Reader", email: nil, source: .cognitoUserPool))
}

/// One App Group that belongs to this test, so no launch purge here can reach
/// the developer's real group.
@MainActor
private struct HermeticGroup {
    let purge: AppGroupAccountPurge
    let suite: UserDefaults
    let suiteName: String
    let container: URL

    init() throws {
        suiteName = "test.appfeature.accountend.\(UUID().uuidString)"
        suite = try #require(UserDefaults(suiteName: suiteName))
        container = FileManager.default.temporaryDirectory
            .appending(path: "cf-accountend-group-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        purge = AppGroupAccountPurge(
            sharedState: SharedStateWriter(suiteName: suiteName, debounceInterval: 0),
            staging: suite,
            containerRoot: container,
            widgets: NoopWidgetSurfaceRefresh()
        )
    }

    func tearDown() {
        suite.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: container)
    }
}

@MainActor
private func makeAccountEndModel(
    session: SessionManager,
    scopeBuilder: @escaping @MainActor (AccountContext) async throws -> SessionScope,
    owedPurge: any AccountPurgeDebtSettling,
    notices: NoticeRecorder,
    spotlight: Counter
) throws -> AppModel {
    let validated = makeTestValidatedConfig()
    return AppModel(
        config: validated,
        persistence: try makeTestPersistenceResources(),
        authService: AuthService(config: validated.value),
        session: session,
        accountPersistenceLoader: InMemoryAccountPersistenceLoader(
            root: FileManager.default.temporaryDirectory.appending(path: "cf-accountend-\(UUID().uuidString)")
        ),
        scopeBuilder: scopeBuilder,
        sessionFeatureModelsBuilder: makeTestSessionFeatureModels,
        owedPurge: owedPurge,
        captureIdentity: SharedCaptureIdentityStore(suiteName: "cf-capture-identity-\(UUID().uuidString)"),
        lifecycleNotices: notices,
        spotlightRemoval: { spotlight.bump() }
    )
}

/// The production request stack a scope builds (`SessionScope.swift:206-217`):
/// `SessionManager` → `AccountBoundSessionTokenProvider` → `APIClient` →
/// `SessionScopedAPIClient`, bound to `permit`. Only the transport is scripted.
@MainActor
private func makeScopedClient(
    context: AccountContext,
    session: SessionManager,
    permit: SessionWorkPermit,
    urlSession: URLSession,
    host: String
) -> SessionScopedAPIClient {
    let base = APIClient(
        baseURL: URL(string: "https://\(host)")!,
        tokenProvider: AccountBoundSessionTokenProvider(context: context, session: session, permit: permit),
        session: urlSession,
        maxRetries: 0,
        retryBaseDelay: .zero
    )
    return SessionScopedAPIClient(base: base, context: context, session: session, permit: permit)
}

private struct Unregistered: Decodable, Sendable { let unregistered: Bool }

// MARK: - REMOTE-DELETE

@Suite("Account end — remote deletion, launch purge, deactivation")
@MainActor
struct AccountEndTeardownTests {

    @Test("account_deleted ends the session once, records the debt first, never resumes, claims no removal")
    func accountDeletedEndsSessionOnceRecordsDebtAndHonestNotice() async throws {
        let identity = try makeIdentity(accountA)
        let tokens = InMemoryTokenStore(tokens: makeStackTokens(subject: accountA, marker: "a"))
        let signOuts = Counter()
        // The provider's LOCAL sign-out fails: the deleted account must not be
        // handed back.
        let session = SessionManager(
            tokenStore: tokens, hermeticIdentity: identity,
            hermeticSignOut: { signOuts.bump(); return false }
        )
        let host = makeStackHost()
        let log = RequestLog()
        let urlSession = ScriptedStackURLProtocol.session(host: host) { request in
            log.record(request)
            return ScriptedHTTPReply(status: 403, body: DeployedAccountWire.accountDeleted)
        }
        let debts = CountingDebtStore()
        let settlement = LiveAccountPurgeDebtSettlement(debts: debts)
        let notices = NoticeRecorder()
        let resumes = Counter()
        let invalidations = Counter()
        let debtOwedAtInvalidate = Box<Bool?>(nil)
        let permit = SessionWorkPermit()
        let teardownPermit = SessionWorkPermit()
        let context = AccountContext(identity: identity, config: makeTestValidatedConfig())
        let client = makeScopedClient(context: context, session: session, permit: permit, urlSession: urlSession, host: host)
        // The teardown's own request, as `quiesce()` unregisters APNs through a
        // client bound to the teardown permit. The server refuses it too.
        let teardownClient = makeScopedClient(
            context: context, session: session, permit: teardownPermit, urlSession: urlSession, host: host
        )
        let model = try makeAccountEndModel(session: session, scopeBuilder: { context in
            SessionScope(context: context, permit: permit, operations: SessionScopeOperations(
                activate: {},
                quiesce: { _ = try? await teardownClient.sendData(Endpoints.unregisterDevice(apnsToken: "apns-a")) },
                resume: { resumes.bump() },
                invalidate: {
                    invalidations.bump()
                    debtOwedAtInvalidate.value = settlement.owesPurge(forAccountID: accountA)
                }
            ))
        }, owedPurge: settlement, notices: notices, spotlight: Counter())
        await model.reconcileCurrentSession()
        let scope = try #require(model.activeSessionScope)

        // A stale signal for another account changes nothing: the bound
        // provider refuses it, and the session ignores it.
        let otherContext = AccountContext(identity: try makeIdentity("account-b"), config: makeTestValidatedConfig())
        await AccountBoundSessionTokenProvider(context: otherContext, session: session, permit: SessionWorkPermit())
            .accountDeletedByServer()
        session.accountDeletedByServer(forAccountID: "account-b")
        #expect(debts.recordCount == 0)
        #expect(notices.recorded.isEmpty)
        #expect(session.authState == .signedIn(identity))

        // Five of A's requests are refused at once.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    _ = try? await client.sendData(Endpoint(method: .get, path: "/book/me/library", requiresAuth: true))
                }
            }
        }
        // `teardownEnded`: under load this wait once outran five seconds.
        #expect(await teardownEnded {
            session.authState == .signedOut && model.activeSessionScope == nil && model.sessionScopePhase == .none
        })

        #expect(debts.recordCount == 1)
        #expect(debts.pending()?.accountID == accountA)
        #expect(debts.pending()?.storageNamespace == context.storageNamespace)
        #expect(debtOwedAtInvalidate.value == true)
        #expect(invalidations.value == 1)
        #expect(signOuts.value == 1)
        #expect(resumes.value == 0)
        #expect(scope.permit.currentState() == .invalidated)
        #expect(try tokens.load() == nil)
        #expect(!model.showsSignOutFailure)
        // Nothing has measured a removal, and the notice says so.
        #expect(notices.recorded == [.deletedOnServer])
        #expect(!AccountLifecycleNotice.deletedOnServer.message.contains("removed from this device"))
        #expect(log.all.contains { $0.path == "/book/me/devices/unregister" })
        // The deleted account is not reopened by a later reconcile.
        await model.reconcileCurrentSession()
        #expect(model.activeSessionScope == nil)
    }

    @Test("a deletion the Settings flow is completing is left to it")
    func settingsDeletionInProgressOwnsTheEnd() async throws {
        let identity = try makeIdentity(accountA)
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeStackTokens(subject: accountA, marker: "a")),
            hermeticIdentity: identity
        )
        let debts = CountingDebtStore()
        let notices = NoticeRecorder()
        let model = try makeAccountEndModel(session: session, scopeBuilder: { context in
            SessionScope(context: context)
        }, owedPurge: LiveAccountPurgeDebtSettlement(debts: debts), notices: notices, spotlight: Counter())
        await model.reconcileCurrentSession()
        let settings = try #require(model.activeSessionFeatureModels?.settings)

        // The in-session delete records its own debt and the notice its purge
        // measured, then ends the session itself; a racing 403 starts nothing.
        settings.isDangerousOperationInProgress = true
        session.accountDeletedByServer(forAccountID: accountA)
        #expect(debts.recordCount == 0)
        #expect(notices.recorded.isEmpty)
        #expect(model.activeSessionScope != nil)

        settings.isDangerousOperationInProgress = false
        session.accountDeletedByServer(forAccountID: accountA)
        #expect(debts.recordCount == 1)
        #expect(await teardownEnded { session.authState == .signedOut && model.activeSessionScope == nil })
    }

    @Test("the 403s a Settings deletion's own teardown draws record nothing over its measured notice")
    func deletionTeardownsOwnRefusalsRecordNothing() async throws {
        let identity = try makeIdentity(accountA)
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeStackTokens(subject: accountA, marker: "a")),
            hermeticIdentity: identity
        )
        let host = makeStackHost()
        let log = RequestLog()
        let urlSession = ScriptedStackURLProtocol.session(host: host) { request in
            log.record(request)
            return ScriptedHTTPReply(status: 403, body: DeployedAccountWire.accountDeleted)
        }
        let debts = CountingDebtStore()
        let notices = NoticeRecorder()
        let teardownPermit = SessionWorkPermit()
        let context = AccountContext(identity: identity, config: makeTestValidatedConfig())
        let teardownClient = makeScopedClient(
            context: context, session: session, permit: teardownPermit, urlSession: urlSession, host: host
        )
        let model = try makeAccountEndModel(session: session, scopeBuilder: { context in
            SessionScope(context: context, operations: SessionScopeOperations(
                activate: {},
                quiesce: { _ = try? await teardownClient.sendData(Endpoints.unregisterDevice(apnsToken: "apns-a")) },
                resume: {},
                invalidate: {}
            ))
        }, owedPurge: LiveAccountPurgeDebtSettlement(debts: debts), notices: notices, spotlight: Counter())
        await model.reconcileCurrentSession()
        #expect(model.activeSessionScope != nil)

        // What the Settings flow runs once its purge has recorded a measured
        // notice: the deleted-account teardown, whose unregister is refused.
        await model.signOutAfterAccountDeletion()

        #expect(log.all.contains { $0.path == "/book/me/devices/unregister" })
        #expect(debts.recordCount == 0)
        #expect(notices.recorded.isEmpty)
        #expect(session.authState == .signedOut)
    }

    // MARK: - LAUNCH-PURGE + SPOTLIGHT

    /// The owed account's namespace on disk, the settlement over it, and the
    /// scope builds the coordinator attempted.
    @MainActor
    private struct LaunchFixture {
        let identity: SessionIdentity
        let tokens: InMemoryTokenStore
        let session: SessionManager
        let debts: InMemoryPurgeDebtStore
        let settlement: LiveAccountPurgeDebtSettlement
        let accountsRoot: URL
        let group: HermeticGroup

        init(restored: String, owedFor owed: String, owedNamespace: String? = nil) throws {
            identity = try makeIdentity(restored)
            tokens = InMemoryTokenStore(tokens: makeStackTokens(subject: restored, marker: restored))
            session = SessionManager(tokenStore: tokens, hermeticIdentity: identity)
            accountsRoot = FileManager.default.temporaryDirectory
                .appending(path: "cf-launch-purge-\(UUID().uuidString)", directoryHint: .isDirectory)
            group = try HermeticGroup()
            let owedContext = AccountContext(identity: try makeIdentity(owed), config: makeTestValidatedConfig())
            let namespace = owedNamespace ?? owedContext.storageNamespace
            let directory = accountsRoot.appending(path: namespace, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("rows".utf8).write(to: directory.appending(path: "ChapterFlow.private.store"))
            debts = InMemoryPurgeDebtStore()
            debts.record(AccountPurgeDebt(accountID: owed, storageNamespace: namespace))
            settlement = LiveAccountPurgeDebtSettlement(
                debts: debts,
                purge: AccountStoragePurge(accountsRoot: accountsRoot, defaultsSuites: [group.suite], appGroup: group.purge)
            )
        }

        func namespaceExists(of subject: String) throws -> Bool {
            let context = AccountContext(identity: try makeIdentity(subject), config: makeTestValidatedConfig())
            return FileManager.default.fileExists(
                atPath: accountsRoot.appending(path: context.storageNamespace).path(percentEncoded: false)
            )
        }

        func tearDown() {
            try? FileManager.default.removeItem(at: accountsRoot)
            group.tearDown()
        }
    }

    @Test("an owed debt for the restored account never activates its scope, in either order", arguments: [true, false])
    func owedDebtForRestoredAccountNeverActivatesItsScope(settleFirst: Bool) async throws {
        let fixture = try LaunchFixture(restored: accountA, owedFor: accountA)
        defer { fixture.tearDown() }
        let built = Box<[String]>([])
        let notices = NoticeRecorder()
        let spotlight = Counter()
        let model = try makeAccountEndModel(session: fixture.session, scopeBuilder: { context in
            built.value.append(context.accountID)
            return SessionScope(context: context)
        }, owedPurge: fixture.settlement, notices: notices, spotlight: spotlight)

        // `settleFirst`: the launch task's order (`AppModel.swift`, settle then
        // reconcile), where the debt is already settled when A is reconciled.
        // Otherwise the restore lands first and the auth observer reconciles A
        // before the launch task has settled anything.
        if settleFirst { await fixture.settlement.settleOwedPurge() }
        await model.reconcileCurrentSession()
        if !settleFirst {
            await fixture.settlement.settleOwedPurge()
            await model.reconcileCurrentSession()
        }

        #expect(built.value.isEmpty)
        #expect(model.activeSessionScope == nil)
        #expect(model.sessionScopePhase != .active)
        #expect(fixture.session.authState == .signedOut)
        #expect(try fixture.tokens.load() == nil)
        #expect(try !fixture.namespaceExists(of: accountA))
        #expect(fixture.debts.pending() == nil)
        // What the purge measured: every store gone, nothing staged left.
        #expect(notices.recorded == [.deleted])
        #expect(spotlight.value == 1)
    }

    @Test("a purge that could not finish still keeps the deleted account closed, and says so")
    func unfinishedPurgeStillNeverActivatesTheAccount() async throws {
        // A namespace the purge refuses: the debt stays owed.
        let fixture = try LaunchFixture(restored: accountA, owedFor: accountA, owedNamespace: "not a namespace")
        defer { fixture.tearDown() }
        let built = Box<[String]>([])
        let notices = NoticeRecorder()
        let model = try makeAccountEndModel(session: fixture.session, scopeBuilder: { context in
            built.value.append(context.accountID)
            return SessionScope(context: context)
        }, owedPurge: fixture.settlement, notices: notices, spotlight: Counter())

        await fixture.settlement.settleOwedPurge()
        await model.reconcileCurrentSession()

        #expect(built.value.isEmpty)
        #expect(fixture.session.authState == .signedOut)
        #expect(fixture.debts.pending() != nil)
        #expect(notices.recorded == [.deletedWithDataRemaining])
    }

    @Test("a staged capture the purge keeps by policy settles the debt but never earns 'removed'")
    func residueSettlesTheDebtButKeepsTheNoticeHonest() async throws {
        let fixture = try LaunchFixture(restored: accountA, owedFor: accountA)
        defer { fixture.tearDown() }
        ExtensionOutbox(suiteName: fixture.group.suiteName).write(PendingExtensionItem(
            kind: .text, text: "saved while no account was published", attribution: .unattributed(.noPublishedIdentity)
        ))
        let notices = NoticeRecorder()
        let model = try makeAccountEndModel(session: fixture.session, scopeBuilder: { context in
            SessionScope(context: context)
        }, owedPurge: fixture.settlement, notices: notices, spotlight: Counter())

        await fixture.settlement.settleOwedPurge()
        await model.reconcileCurrentSession()

        #expect(fixture.debts.pending() == nil)
        #expect(fixture.settlement.launchOutcome?.unattributedCaptureResidue == 1)
        #expect(notices.recorded == [.deletedWithDataRemaining])
        #expect(fixture.session.authState == .signedOut)
    }

    @Test("an owed debt for another account purges only its namespace and leaves this session alone")
    func owedDebtForAnotherAccountPurgesOnlyItsNamespace() async throws {
        let fixture = try LaunchFixture(restored: accountA, owedFor: "account-b")
        defer { fixture.tearDown() }
        let mine = AccountContext(identity: fixture.identity, config: makeTestValidatedConfig())
        let myDirectory = fixture.accountsRoot.appending(path: mine.storageNamespace, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: myDirectory, withIntermediateDirectories: true)
        let notices = NoticeRecorder()
        let model = try makeAccountEndModel(session: fixture.session, scopeBuilder: { context in
            SessionScope(context: context)
        }, owedPurge: fixture.settlement, notices: notices, spotlight: Counter())

        await fixture.settlement.settleOwedPurge()
        await model.reconcileCurrentSession()

        #expect(model.activeSessionScope?.context.accountID == accountA)
        #expect(model.sessionScopePhase == .active)
        #expect(fixture.session.authState == .signedIn(fixture.identity))
        #expect(try !fixture.namespaceExists(of: "account-b"))
        #expect(try fixture.namespaceExists(of: accountA))
        #expect(notices.recorded.isEmpty)
    }

    @Test("a launch that finds a debt removes the Spotlight index once; a launch with none removes nothing")
    func settledDebtRemovesSpotlightIndex() async throws {
        let fixture = try LaunchFixture(restored: accountA, owedFor: "account-b")
        defer { fixture.tearDown() }
        let spotlight = Counter()
        let model = try makeAccountEndModel(session: fixture.session, scopeBuilder: { context in
            SessionScope(context: context)
        }, owedPurge: fixture.settlement, notices: NoticeRecorder(), spotlight: spotlight)

        await fixture.settlement.settleOwedPurge()
        await model.reconcileCurrentSession()
        await model.reconcileCurrentSession()
        #expect(spotlight.value == 1)

        let quiet = try LaunchFixture(restored: accountA, owedFor: "account-c")
        defer { quiet.tearDown() }
        quiet.debts.settle()
        let quietSpotlight = Counter()
        let quietModel = try makeAccountEndModel(session: quiet.session, scopeBuilder: { context in
            SessionScope(context: context)
        }, owedPurge: quiet.settlement, notices: NoticeRecorder(), spotlight: quietSpotlight)
        await quiet.settlement.settleOwedPurge()
        await quietModel.reconcileCurrentSession()
        #expect(quietSpotlight.value == 0)
    }

    // MARK: - DEACTIVATE

    @Test("after a confirmed deactivation nothing carries the account's bearer and the scope never resumes",
          arguments: [false, true])
    func noAuthenticatedRequestAfterConfirmedDeactivation(localSignOutSucceeds: Bool) async throws {
        let identity = try makeIdentity(accountA)
        let tokens = InMemoryTokenStore(tokens: makeStackTokens(subject: accountA, marker: "a"))
        let session = SessionManager(
            tokenStore: tokens, hermeticIdentity: identity,
            hermeticSignOut: { localSignOutSucceeds }
        )
        let host = makeStackHost()
        let log = RequestLog()
        let urlSession = ScriptedStackURLProtocol.session(host: host) { request in
            log.record(request)
            if request.url?.path == "/book/me/devices/unregister" {
                return ScriptedHTTPReply(status: 200, body: DeployedAccountWire.unregistered)
            }
            return ScriptedHTTPReply(status: 200, body: DeployedAccountWire.deactivated)
        }
        let resumes = Counter()
        let permit = SessionWorkPermit()
        let teardownPermit = SessionWorkPermit()
        let context = AccountContext(identity: identity, config: makeTestValidatedConfig())
        let client = makeScopedClient(context: context, session: session, permit: permit, urlSession: urlSession, host: host)
        // `quiesce()` unregisters the device through the teardown permit, as the
        // production scope does (`SessionScope.swift`, `apnsManager.handleSignOut()`).
        let teardownClient = makeScopedClient(
            context: context, session: session, permit: teardownPermit, urlSession: urlSession, host: host
        )
        let model = try makeAccountEndModel(session: session, scopeBuilder: { context in
            SessionScope(context: context, permit: permit, operations: SessionScopeOperations(
                activate: {},
                quiesce: {
                    let _: Unregistered? = try? await teardownClient.send(Endpoints.unregisterDevice(apnsToken: "apns-a"))
                },
                resume: { resumes.bump() },
                invalidate: {}
            ))
        }, owedPurge: NoopAccountPurgeDebtSettlement(), notices: NoticeRecorder(), spotlight: Counter())
        await model.reconcileCurrentSession()
        let scope = try #require(model.activeSessionScope)
        // A probe in the wiper's seat (no graph here, so none is bound): what
        // the shell showed when the account's wipe ran.
        let wipes = Box<[(accountID: String, handedBack: Bool)]>([])
        session.unsyncedRetentionWiper = { accountID in
            wipes.value.append((accountID, model.sessionScopePhase == .active || model.showsSignOutFailure))
            return nil
        }
        let notices = NoticeRecorder()
        let settings = SettingsModel(
            repository: LiveSettingsRepository(client: client),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.accountend.deactivate.\(UUID().uuidString)")),
            onSignOut: { await model.signOut() },
            accountContext: context,
            workPermit: permit,
            lifecycleNoticeStore: notices,
            onAccountDeactivated: { await model.signOutAfterAccountDeactivation() }
        )

        await settings.confirmDeactivate()

        let requests = log.all
        let confirmed = try #require(requests.firstIndex { $0.path == "/book/me/account/deactivate" })
        let bearerA = try #require(requests[confirmed].bearer)
        let after = requests[(confirmed + 1)...].filter { $0.bearer == bearerA }
        #expect(after.isEmpty, "sent after the deactivate 200: \(after.map(\.path))")
        #expect(!requests.contains { $0.path == "/book/me/devices/unregister" })
        #expect(resumes.value == 0)
        #expect(scope.permit.currentState() == .invalidated)
        #expect(model.activeSessionScope == nil)
        #expect(session.authState == .signedOut)
        #expect(try tokens.load() == nil)
        #expect(!model.showsSignOutFailure)
        #expect(notices.recorded == [.deactivated])
        // Its unsynced writes are kept: the wipe runs once whichever way the
        // local sign-out went, never over a scope handed back as active.
        #expect(wipes.value.map(\.accountID) == [accountA])
        #expect(!wipes.value.contains { $0.handedBack }, "active scope or sign-out failure seen at the wipe")
    }

    /// The production settings model is handed the deactivation teardown, not
    /// the ordinary sign-out (the scope's graph, which the production builder
    /// needs, only exists in a real build).
    @Test("the composition root hands the settings model the deactivation teardown")
    func compositionRootWiresTheDeactivationTeardown() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let appModel = try String(contentsOf: root.appending(path: "Sources/AppFeature/AppModel.swift"), encoding: .utf8)
        let hook = "onAccountDeactivated: { [weak model] in await model?.signOut" + "AfterAccountDeactivation() }"
        #expect(appModel.contains(hook))
        let models = try String(
            contentsOf: root.appending(path: "Sources/AppFeature/SessionFeatureModels.swift"), encoding: .utf8
        )
        #expect(models.contains("onAccountDeactivated: onAccountDeactivated"))
    }
}
