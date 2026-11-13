@testable import AuthKit
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

// W6-ACCOUNT-PRIVACY stage 1.
// - V5-02 (invariant 4): the coordinator closes an account's capture session
//   window only on an authoritative end of its session (sign-out, with or
//   without a session left; deletion; a switch to another account; an
//   authoritative signed-out state); a scope-failure clear under a still-valid
//   session, and re-preparing the same account's scope, keep it open.
// - The `AccountEndTeardownTests` extension below holds that suite's additions
//   (targets F, L, M, N). `AccountEndTeardownTests.swift` is at the 600-line
//   `file_length` ceiling, so they live here, as members of that suite, with
//   their own file-private helpers; the counted Spotlight pins in that file
//   (:410, :490) are unchanged.

// MARK: - Helpers

private struct ScopeBuildRefused: Error {}

@MainActor
private final class WindowNotices: AccountLifecycleNoticeStoring {
    private(set) var recorded: [AccountLifecycleNotice] = []
    func record(_ notice: AccountLifecycleNotice) { recorded.append(notice) }
    func takePending() -> AccountLifecycleNotice? { recorded.last }
}

@MainActor
private final class WindowDebts: AccountPurgeDebtStoring {
    private var debt: AccountPurgeDebt?
    func record(_ debt: AccountPurgeDebt) { self.debt = debt }
    func pending() -> AccountPurgeDebt? { debt }
    func settle() { debt = nil }
}

/// A Spotlight removal seam that is held until released, and counts entries.
@MainActor
private final class HeldSeam {
    private(set) var entered = 0
    private(set) var returned = 0
    private var held: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(held: Bool) { self.held = held }

    func pass() async {
        entered += 1
        if held { await withCheckedContinuation { waiters.append($0) } }
        returned += 1
    }

    func release() {
        held = false
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}

@MainActor
private func windowIdentity(_ subject: String) throws -> SessionIdentity {
    try #require(SessionIdentity(subject: subject, username: "Reader", email: nil, source: .cognitoUserPool))
}

@MainActor
private func windowSession(_ subject: String, signOut: @escaping @MainActor @Sendable () async -> Bool = { true })
    throws -> SessionManager {
    SessionManager(
        tokenStore: InMemoryTokenStore(tokens: makeStackTokens(subject: subject, marker: subject)),
        hermeticIdentity: try windowIdentity(subject),
        hermeticSignOut: signOut
    )
}

@MainActor
private func windowModel(
    session: SessionManager,
    captureSuite: String,
    scopeBuilder: @escaping @MainActor (AccountContext) async throws -> SessionScope = { SessionScope(context: $0) },
    owedPurge: any AccountPurgeDebtSettling = NoopAccountPurgeDebtSettlement(),
    notices: any AccountLifecycleNoticeStoring = WindowNotices(),
    spotlight: @escaping @MainActor () async -> Void = {}
) throws -> AppModel {
    let validated = makeTestValidatedConfig()
    return AppModel(
        config: validated,
        persistence: try makeTestPersistenceResources(),
        authService: AuthService(config: validated.value),
        session: session,
        accountPersistenceLoader: InMemoryAccountPersistenceLoader(
            root: FileManager.default.temporaryDirectory.appending(path: "cf-window-\(UUID().uuidString)")
        ),
        scopeBuilder: scopeBuilder,
        sessionFeatureModelsBuilder: makeTestSessionFeatureModels,
        owedPurge: owedPurge,
        captureIdentity: SharedCaptureIdentityStore(suiteName: captureSuite),
        lifecycleNotices: notices,
        spotlightRemoval: spotlight
    )
}

@MainActor
private func waitFor(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<1_000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private func captureSuiteName() -> String { "cf-window-capture-\(UUID().uuidString)" }

private func fingerprint(_ subject: String) -> String { AccountFingerprint.of(accountSubject: subject) }

// MARK: - V5-02: when the coordinator closes a window

@Suite("Capture session windows — scope failure vs authoritative end (V5-02)", .serialized)
@MainActor
struct CaptureSessionWindowTests {

    @Test("a scope failure under a still-valid session clears the name and keeps the window open")
    func scopeFailureClearKeepsTheWindowOpen() async throws {
        let suite = captureSuiteName()
        let store = SharedCaptureIdentityStore(suiteName: suite)
        // A's session published before this launch (the window is open); this
        // launch's scope build fails.
        #expect(store.publish(accountSubject: "window-a"))
        let model = try windowModel(
            session: try windowSession("window-a"), captureSuite: suite,
            scopeBuilder: { _ in throw ScopeBuildRefused() }
        )

        await model.reconcileCurrentSession()

        #expect(model.sessionScopePhase == .failure)
        #expect(store.publishedFingerprint() == nil, "precondition: the scope failure cleared the name")
        let windows = try #require(store.sessionWindows())
        #expect(windows.map(\.fingerprint) == [fingerprint("window-a")])
        #expect(windows.first?.closedAt == nil, "a scope-failure clear closed A's capture window")
    }

    @Test("a confirmed sign-out closes the window")
    func signOutClosesTheWindow() async throws {
        let suite = captureSuiteName()
        let store = SharedCaptureIdentityStore(suiteName: suite)
        let session = try windowSession("window-a")
        let model = try windowModel(session: session, captureSuite: suite)
        await model.reconcileCurrentSession()
        #expect(store.sessionWindows()?.first?.closedAt == nil, "precondition: the activated scope opened A's window")

        await model.signOut()

        #expect(session.authState == .signedOut)
        let windows = try #require(store.sessionWindows())
        #expect(windows.count == 1)
        #expect(windows.first?.closedAt != nil, "a confirmed sign-out left A's capture window open")
    }

    @Test("a sign-out that fails locally hands the session back with its window open")
    func failedReversibleSignOutKeepsTheWindowOpen() async throws {
        let suite = captureSuiteName()
        let store = SharedCaptureIdentityStore(suiteName: suite)
        let model = try windowModel(session: try windowSession("window-a", signOut: { false }), captureSuite: suite)
        await model.reconcileCurrentSession()

        await model.signOut()

        #expect(model.showsSignOutFailure)
        #expect(store.sessionWindows()?.first?.closedAt == nil)
    }

    @Test("a deleted account's end and an authoritative signed-out state close the window",
          arguments: ["deletedAccount", "authoritativeSignedOut"])
    func authoritativeEndsCloseTheWindow(path: String) async throws {
        let suite = captureSuiteName()
        let store = SharedCaptureIdentityStore(suiteName: suite)
        let session = try windowSession("window-a", signOut: { false })
        let model = try windowModel(session: session, captureSuite: suite)
        await model.reconcileCurrentSession()
        #expect(store.sessionWindows()?.first?.closedAt == nil)

        if path == "deletedAccount" {
            // The provider's local sign-out fails; the deleted account's
            // session is ended anyway (`endClosedAccountSession`).
            await model.signOutAfterAccountDeletion()
        } else {
            session.endSessionForDeletedAccount()
            await model.reconcileCurrentSession()
        }

        #expect(session.authState == .signedOut)
        #expect(store.sessionWindows()?.first?.closedAt != nil, "\(path) left A's capture window open")
    }

    @Test("a switch to another account closes the first account's window")
    func accountSwitchClosesTheWindow() async throws {
        let suite = captureSuiteName()
        let store = SharedCaptureIdentityStore(suiteName: suite)
        let session = try windowSession("window-a")
        // B's scope is never built, so nothing published for B can close A's window.
        let model = try windowModel(session: session, captureSuite: suite, scopeBuilder: { context in
            guard context.accountID == "window-a" else { throw ScopeBuildRefused() }
            return SessionScope(context: context)
        })
        await model.reconcileCurrentSession()
        #expect(store.sessionWindows()?.first?.closedAt == nil, "precondition: A's window is open")

        try session.establishHermeticSession(
            identity: try windowIdentity("window-b"), tokens: makeStackTokens(subject: "window-b", marker: "b")
        )
        await model.reconcileCurrentSession()

        #expect(model.activeSessionScope == nil)
        let windows = try #require(store.sessionWindows())
        #expect(windows.map(\.fingerprint) == [fingerprint("window-a")], "nothing was published for B")
        #expect(windows.first?.closedAt != nil, "the switch to B left A's capture window open")
    }

    @Test("re-preparing the same account's scope keeps its one window open")
    func sameAccountRepreparationKeepsTheWindow() async throws {
        let suite = captureSuiteName()
        let store = SharedCaptureIdentityStore(suiteName: suite)
        let builds = Box(0)
        let model = try windowModel(session: try windowSession("window-a"), captureSuite: suite, scopeBuilder: { context in
            builds.value += 1
            return SessionScope(context: context)
        })
        await model.reconcileCurrentSession()
        let first = try #require(model.activeSessionScope)
        let opened = try #require(store.sessionWindows()?.first)
        #expect(opened.closedAt == nil)

        // The scope stops being active under the same session; the next
        // reconcile re-prepares a scope for the same account.
        await first.quiesce()
        await model.reconcileCurrentSession()

        #expect(builds.value == 2, "precondition: the same account's scope was re-prepared")
        #expect(model.activeSessionScope?.state == .active)
        #expect(store.sessionWindows() == [opened], "re-preparing A's scope split its capture window")
    }

    @Test("a sign-out with no session left closes the window an earlier session left open")
    func signOutWithNoSessionClosesALeftoverWindow() async throws {
        let suite = captureSuiteName()
        let store = SharedCaptureIdentityStore(suiteName: suite)
        // A's session published before this launch, which starts signed out.
        #expect(store.publish(accountSubject: "window-a"))
        let session = try windowSession("window-a")
        session.endSessionForDeletedAccount()
        #expect(session.authState == .signedOut)
        let model = try windowModel(session: session, captureSuite: suite)

        await model.signOut()

        let windows = try #require(store.sessionWindows())
        #expect(windows.map(\.fingerprint) == [fingerprint("window-a")])
        #expect(windows.first?.closedAt != nil, "the no-session sign-out left A's capture window open")
    }
}

// MARK: - AccountEndTeardownTests additions (targets F, L, M, N)

extension AccountEndTeardownTests {

    @Test("the launch purge-debt path purges the captures staged inside the deleted account's window")
    func launchSettlementPurgesInWindowCaptures() async throws {
        let groupName = "test.appfeature.window.launch.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: groupName))
        let container = FileManager.default.temporaryDirectory
            .appending(path: "cf-window-launch-group-\(UUID().uuidString)", directoryHint: .isDirectory)
        let accountsRoot = FileManager.default.temporaryDirectory
            .appending(path: "cf-window-launch-accounts-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer {
            suite.removePersistentDomain(forName: groupName)
            try? FileManager.default.removeItem(at: container)
            try? FileManager.default.removeItem(at: accountsRoot)
        }
        // B's earlier session (closed), then A's, which the process died in:
        // a scope failure had cleared A's name, so a capture was staged
        // unattributed inside A's still-open window.
        let previous = SharedCaptureIdentityStore(suiteName: groupName, now: { Date(timeIntervalSinceNow: -7_200) })
        #expect(previous.publish(accountSubject: "window-b"))
        #expect(previous.closeSessionWindows())
        let identity = SharedCaptureIdentityStore(suiteName: groupName)
        #expect(identity.publish(accountSubject: "window-a"))
        #expect(identity.clear())
        ExtensionOutbox(suiteName: groupName).write(PendingExtensionItem(
            kind: .text, text: "staged inside A's session", attribution: .unattributed(.noPublishedIdentity)
        ))
        let context = AccountContext(identity: try windowIdentity("window-a"), config: makeTestValidatedConfig())
        let debts = WindowDebts()
        debts.record(AccountPurgeDebt(accountID: "window-a", storageNamespace: context.storageNamespace))
        let settlement = LiveAccountPurgeDebtSettlement(
            debts: debts,
            purge: AccountStoragePurge(
                accountsRoot: accountsRoot,
                defaultsSuites: [suite],
                appGroup: AppGroupAccountPurge(
                    sharedState: SharedStateWriter(suiteName: groupName, debounceInterval: 0),
                    staging: suite, containerRoot: container, widgets: NoopWidgetSurfaceRefresh()
                )
            )
        )
        let notices = WindowNotices()
        let session = try windowSession("window-a")
        let model = try windowModel(session: session, captureSuite: groupName, owedPurge: settlement, notices: notices)

        await settlement.settleOwedPurge()
        await model.reconcileCurrentSession()

        #expect(ExtensionOutbox(suiteName: groupName).readAll().isEmpty, "the launch purge kept a capture staged inside A's window")
        #expect(settlement.launchOutcome?.unattributedCaptureResidue == 0)
        #expect(debts.pending() == nil)
        #expect(notices.recorded == [.deleted])
        #expect(session.authState == .signedOut)
        // A's windows went with A; B's survive untouched.
        #expect(identity.sessionWindows()?.map(\.fingerprint) == [fingerprint("window-b")])
    }

    @Test("both production erasures compose the cover-cache eraser")
    func productionErasuresComposeTheCoverCacheEraser() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/AppFeature")
        // Line comments stripped, then every whitespace: the call shape alone.
        func compacted(_ name: String) throws -> String {
            try String(contentsOf: sources.appending(path: name), encoding: .utf8)
                .components(separatedBy: .newlines)
                .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line }
                .joined()
                .components(separatedBy: .whitespaces).joined()
        }
        let eraser = "eraseBookArtworkCache:{awaitBookArtworkCache.eraseAll()}"
        let inSession = "accountErasure:LiveAccountErasure(resources:graph.persistence,"
            + "downloads:graph.downloadManager,appGroup:.production(),\(eraser))"
        #expect(try compacted("SessionFeatureModels.swift").contains(inSession),
                "SessionFeatureModels' LiveAccountErasure does not pass BookArtworkCache.eraseAll()")
        let launch = "owedPurge:anyAccountPurgeDebtSettling=LiveAccountPurgeDebtSettlement("
            + "purge:AccountStoragePurge(\(eraser)))"
        #expect(try compacted("AppModel.swift").contains(launch),
                "AppModel's default launch settlement does not compose BookArtworkCache.eraseAll()")
    }

    @Test("a successful sign-out removes Spotlight through the seam, once")
    func signOutSuccessRemovesSpotlightThroughTheSeam() async throws {
        let removals = HeldSeam(held: false)
        let session = try windowSession("window-a")
        let model = try windowModel(session: session, captureSuite: captureSuiteName(), spotlight: { await removals.pass() })
        await model.reconcileCurrentSession()
        #expect(model.activeSessionScope != nil)

        await model.signOut()

        #expect(session.authState == .signedOut, "precondition: the sign-out succeeded")
        #expect(removals.entered == 1, "the sign-out success path bypassed the removeSpotlightIndex seam")
    }

    /// One case per teardown that removes the index (V5-45): with a Spotlight
    /// seam that has not replied, the scope is already invalidated (on the
    /// macOS host `cancelAccountBackgroundWork` is compiled out, `#if os(iOS)`,
    /// so invalidation is the observable half), the removal ran once, and the
    /// teardown itself has not finished: nothing of the removal outlives it.
    @Test("each teardown cancels and invalidates before Spotlight replies, and removes it once",
          arguments: ["closedAccountEnd", "accountSwitch", "authoritativeSignedOut"])
    func teardownCancelsAndInvalidatesBeforeSpotlightReplies(teardown: String) async throws {
        let seam = HeldSeam(held: true)
        let quiesce = HeldSeam(held: teardown == "closedAccountEnd")
        let invalidations = Box(0)
        let builds = Box(0)
        let session = try windowSession("window-a", signOut: { teardown != "closedAccountEnd" })
        let model = try windowModel(session: session, captureSuite: captureSuiteName(), scopeBuilder: { context in
            builds.value += 1
            return SessionScope(context: context, operations: SessionScopeOperations(
                activate: {}, quiesce: { await quiesce.pass() }, resume: {}, invalidate: { invalidations.value += 1 }
            ))
        }, spotlight: { await seam.pass() })
        await model.reconcileCurrentSession()
        let scope = try #require(model.activeSessionScope)

        var running: [Task<Void, Never>] = []
        switch teardown {
        case "closedAccountEnd":
            // An ordinary sign-out is in flight (held in quiesce) when the
            // deletion joins it; the local sign-out fails, the ordinary path
            // resumes the scope, and `endClosedAccountSession` ends it.
            running.append(Task { await model.signOut() })
            #expect(await waitFor { quiesce.entered >= 1 })
            running.append(Task { await model.signOutAfterAccountDeletion() })
            for _ in 0..<50 { await Task.yield() }
            quiesce.release()
        case "accountSwitch":
            try session.establishHermeticSession(
                identity: try windowIdentity("window-b"), tokens: makeStackTokens(subject: "window-b", marker: "b")
            )
            running.append(Task { await model.reconcileCurrentSession() })
        default:
            session.endSessionForDeletedAccount()
            running.append(Task { await model.reconcileCurrentSession() })
        }

        #expect(await waitFor { seam.entered >= 1 }, "precondition: \(teardown) reached the Spotlight seam")
        #expect(scope.state == .invalidated, "\(teardown): scope still \(scope.state) while Spotlight has not replied")
        #expect(invalidations.value == 1)
        for _ in 0..<50 { await Task.yield() }
        #expect(seam.returned == 0)
        if teardown == "accountSwitch" {
            #expect(model.sessionScopePhase == .quiescing, "the switch finished before the removal replied")
        }
        if teardown == "closedAccountEnd" {
            // The scope is closed and the session not yet ended: a reconcile
            // in this wait must not reopen the deleted account.
            await model.reconcileCurrentSession()
            #expect(builds.value == 1, "a reconcile during the closed-account end built a scope for the deleted account")
            #expect(model.activeSessionScope == nil)
        }

        seam.release()
        for task in running { await task.value }

        #expect(seam.entered == 1, "\(teardown) removed the Spotlight index \(seam.entered) times")
        #expect(seam.returned == 1)
        #expect(invalidations.value == 1)
        #expect(scope.state == .invalidated)
    }

    @Test("every session's teardown removes the Spotlight index, the second one included")
    func aSecondSessionsTeardownRemovesSpotlightAgain() async throws {
        let removals = HeldSeam(held: false)
        let session = try windowSession("window-a")
        let model = try windowModel(session: session, captureSuite: captureSuiteName(), spotlight: { await removals.pass() })
        await model.reconcileCurrentSession()
        await model.signOut()
        #expect(removals.entered == 1)

        try session.establishHermeticSession(
            identity: try windowIdentity("window-a"), tokens: makeStackTokens(subject: "window-a", marker: "a2")
        )
        await model.reconcileCurrentSession()
        #expect(model.activeSessionScope != nil, "precondition: a second scope is active")
        await model.signOut()

        #expect(session.authState == .signedOut)
        #expect(removals.entered == 2, "the second session's sign-out skipped its Spotlight removal")
    }

    @Test("a launch purge's removal under an active scope leaves that scope's own removal")
    func launchRemovalUnderAnActiveScopeIsNotItsTeardown() async throws {
        let groupName = "test.appfeature.window.launchactive.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: groupName))
        let container = FileManager.default.temporaryDirectory
            .appending(path: "cf-window-launchactive-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer {
            suite.removePersistentDomain(forName: groupName)
            try? FileManager.default.removeItem(at: container)
        }
        // The launch owes a purge for another account, X.
        let debts = WindowDebts()
        let other = AccountContext(identity: try windowIdentity("window-x"), config: makeTestValidatedConfig())
        debts.record(AccountPurgeDebt(accountID: "window-x", storageNamespace: other.storageNamespace))
        let settlement = LiveAccountPurgeDebtSettlement(debts: debts, purge: AccountStoragePurge(
            accountsRoot: container.appending(path: "accounts"), defaultsSuites: [suite],
            appGroup: AppGroupAccountPurge(
                sharedState: SharedStateWriter(suiteName: groupName, debounceInterval: 0),
                staging: suite, containerRoot: container, widgets: NoopWidgetSurfaceRefresh()
            )
        ))
        let removals = HeldSeam(held: false)
        let session = try windowSession("window-a")
        let model = try windowModel(
            session: session, captureSuite: captureSuiteName(), owedPurge: settlement, spotlight: { await removals.pass() }
        )
        await model.reconcileCurrentSession()
        #expect(model.activeSessionScope != nil)

        // X's settlement finishes while A's scope is active; the next reconcile
        // removes the index for it, and A's indexing goes on.
        await settlement.settleOwedPurge()
        await model.reconcileCurrentSession()
        #expect(removals.entered == 1, "precondition: the launch purge removed the index")
        #expect(model.activeSessionScope != nil)

        await model.signOut()
        #expect(session.authState == .signedOut)
        #expect(removals.entered == 2, "A's sign-out took the launch purge's removal for its own")
    }

    /// V5-45 moved the scope's invalidation ahead of the Spotlight wait, while
    /// the session is still signed in. Nothing may reopen the deleted account
    /// in that wait: a reconcile that started just before it builds no scope
    /// that activates, and a reconcile during it settles no launch purge.
    @Test("a closed-account end reopens nothing for the deleted account while it waits on Spotlight")
    func closedAccountEndReopensNothingWhileItWaits() async throws {
        let groupName = "test.appfeature.window.closedend.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: groupName))
        let container = FileManager.default.temporaryDirectory
            .appending(path: "cf-window-closedend-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer {
            suite.removePersistentDomain(forName: groupName)
            try? FileManager.default.removeItem(at: container)
        }
        let debts = WindowDebts()
        let settlement = LiveAccountPurgeDebtSettlement(debts: debts, purge: AccountStoragePurge(
            accountsRoot: container.appending(path: "accounts"), defaultsSuites: [suite],
            appGroup: AppGroupAccountPurge(
                sharedState: SharedStateWriter(suiteName: groupName, debounceInterval: 0),
                staging: suite, containerRoot: container, widgets: NoopWidgetSurfaceRefresh()
            )
        ))
        let notices = WindowNotices()
        let seam = HeldSeam(held: true)
        let laterBuild = HeldSeam(held: true)
        let builds = Box(0)
        let activations = Box(0)
        let reconciles = Box<[Task<Void, Never>]>([])
        let session = try windowSession("window-a", signOut: { false })
        let modelBox = Box<AppModel?>(nil)
        let model = try windowModel(session: session, captureSuite: captureSuiteName(), scopeBuilder: { context in
            builds.value += 1
            if builds.value > 1 { await laterBuild.pass() }
            return SessionScope(context: context, operations: SessionScopeOperations(
                activate: { activations.value += 1 },
                quiesce: {}, resume: {},
                invalidate: {
                    // The failed local sign-out closes A's scope; a reconcile
                    // queued now runs as soon as that transaction ends.
                    guard reconciles.value.isEmpty, let model = modelBox.value else { return }
                    reconciles.value.append(Task { @MainActor in
                        while model.isCoordinatingSignOut { await Task.yield() }
                        await model.reconcileCurrentSession()
                    })
                }
            ))
        }, owedPurge: settlement, notices: notices, spotlight: { await seam.pass() })
        modelBox.value = model
        await model.reconcileCurrentSession()
        #expect(activations.value == 1)

        let deletion = Task { await model.signOutAfterAccountDeletion() }
        #expect(await waitFor { seam.entered >= 1 }, "precondition: the closed-account end reached the Spotlight seam")
        // A build held in the builder (only if one started) is let through
        // while the end still waits on Spotlight.
        laterBuild.release()
        // The purge debt for A is owed from here: a reconcile in the wait must
        // not settle it (that is the Settings deletion's to settle).
        let context = AccountContext(identity: try windowIdentity("window-a"), config: makeTestValidatedConfig())
        settlement.recordDebt(AccountPurgeDebt(accountID: "window-a", storageNamespace: context.storageNamespace))
        reconciles.value.append(Task { await model.reconcileCurrentSession() })
        for _ in 0..<50 { try? await Task.sleep(for: .milliseconds(10)) }

        #expect(activations.value == 1, "a scope was activated for the deleted account during the Spotlight wait")
        #expect(model.activeSessionScope == nil)
        #expect(debts.pending() != nil, "a reconcile during the closed-account end settled a launch purge")
        #expect(notices.recorded.isEmpty)

        seam.release()
        await deletion.value
        for task in reconciles.value { await task.value }
        #expect(seam.entered == 1)
        #expect(activations.value == 1)
        #expect(session.authState == .signedOut)
    }

    @Test("a reconcile between a closed account's failed sign-out (the session handed back) and its end starts nothing", arguments: [true, false])
    func reconcileBetweenSignOutAndEndStartsNothing(deleted: Bool) async throws {
        let name = "test.appfeature.window.gap.\(UUID().uuidString)", root = FileManager.default.temporaryDirectory.appending(path: name), suite = try #require(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        let debts = WindowDebts(), notices = WindowNotices(), builds = Box(0), gap = Box<Task<Void, Never>?>(nil)
        let settlement = LiveAccountPurgeDebtSettlement(debts: debts, purge: AccountStoragePurge(accountsRoot: root, defaultsSuites: [suite],
            appGroup: AppGroupAccountPurge(sharedState: SharedStateWriter(suiteName: name, debounceInterval: 0), staging: suite, containerRoot: root, widgets: NoopWidgetSurfaceRefresh())))
        let modelBox = Box<AppModel?>(nil), session = try windowSession("window-a") { // the local sign-out fails
            gap.value = gap.value ?? Task { @MainActor in await modelBox.value?.reconcileCurrentSession() }
            return false
        }
        let model = try windowModel(session: session, captureSuite: captureSuiteName(), scopeBuilder: { context in
            builds.value += 1
            return SessionScope(context: context)
        }, owedPurge: settlement, notices: notices)
        modelBox.value = model
        await model.reconcileCurrentSession()
        // A deletion whose own purge did not measure everything keeps its debt: settling it is the deletion's.
        if deleted { settlement.recordDebt(AccountPurgeDebt(accountID: "window-a", storageNamespace: try #require(model.activeSessionScope).context.storageNamespace)) }
        if deleted { await model.signOutAfterAccountDeletion() } else { await model.signOutAfterAccountDeactivation() }
        await gap.value?.value
        #expect(builds.value == 1, "a scope was prepared for the closed account between its sign-out and its end")
        #expect((debts.pending() != nil) == deleted && notices.recorded.isEmpty, "the reconcile settled the deletion's debt")
        #expect(model.activeSessionScope == nil && session.authState == .signedOut)
    }
}

@MainActor
private final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}
