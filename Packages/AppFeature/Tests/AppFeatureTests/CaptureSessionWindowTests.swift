@testable import AuthKit
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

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

@MainActor
private struct WindowPurgeFixture {
    let suiteName: String
    let container = FileManager.default.temporaryDirectory.appending(path: "cf-window-\(UUID().uuidString)")
    let debts = WindowDebts()
    let settlement: LiveAccountPurgeDebtSettlement

    init(suiteName: String, suite: UserDefaults) throws {
        self.suiteName = suiteName
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        settlement = LiveAccountPurgeDebtSettlement(debts: debts, purge: AccountStoragePurge(
            accountsRoot: container.appending(path: "accounts"), defaultsSuites: [suite],
            appGroup: AppGroupAccountPurge(
                sharedState: SharedStateWriter(suiteName: suiteName, debounceInterval: 0),
                staging: suite, containerRoot: container, widgets: NoopWidgetSurfaceRefresh()
            )
        ))
    }

    func recordDebt(for subject: String) throws {
        let context = AccountContext(identity: try windowIdentity(subject), config: makeTestValidatedConfig())
        settlement.recordDebt(AccountPurgeDebt(accountID: subject, storageNamespace: context.storageNamespace))
    }

    func cleanUp() {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: container)
    }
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
        let groupName = captureSuiteName()
        let suite = try #require(UserDefaults(suiteName: groupName))
        let fixture = try WindowPurgeFixture(suiteName: groupName, suite: suite)
        defer { fixture.cleanUp() }
        // The extension staged an unattributed capture inside A's still-open window.
        let previous = SharedCaptureIdentityStore(suiteName: groupName, now: { Date(timeIntervalSinceNow: -7_200) })
        #expect(previous.publish(accountSubject: "window-b"))
        #expect(previous.closeSessionWindows())
        let identity = SharedCaptureIdentityStore(suiteName: groupName)
        #expect(identity.publish(accountSubject: "window-a"))
        #expect(identity.clear())
        ExtensionOutbox(suiteName: groupName).write(PendingExtensionItem(
            kind: .text, text: "staged inside A's session", attribution: .unattributed(.noPublishedIdentity)
        ))
        try fixture.recordDebt(for: "window-a")
        let debts = fixture.debts
        let settlement = fixture.settlement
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
        #expect(identity.sessionWindows()?.map(\.fingerprint) == [fingerprint("window-b")])
    }

    @Test("both production erasures compose the cover-cache eraser")
    func productionErasuresComposeTheCoverCacheEraser() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/AppFeature")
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

    /// Each teardown invalidates before Spotlight replies and waits for its one removal.
    /// Background-work cancellation runs on iOS only.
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
        let groupName = captureSuiteName()
        let suite = try #require(UserDefaults(suiteName: groupName))
        let fixture = try WindowPurgeFixture(suiteName: groupName, suite: suite)
        defer { fixture.cleanUp() }
        try fixture.recordDebt(for: "window-x")
        let settlement = fixture.settlement
        let removals = HeldSeam(held: false)
        let session = try windowSession("window-a")
        let model = try windowModel(
            session: session, captureSuite: captureSuiteName(), owedPurge: settlement, spotlight: { await removals.pass() }
        )
        await model.reconcileCurrentSession()
        #expect(model.activeSessionScope != nil)

        // X's launch purge removes the index while A's scope stays active.
        await settlement.settleOwedPurge()
        await model.reconcileCurrentSession()
        #expect(removals.entered == 1, "precondition: the launch purge removed the index")
        #expect(model.activeSessionScope != nil)

        await model.signOut()
        #expect(session.authState == .signedOut)
        #expect(removals.entered == 2, "A's sign-out took the launch purge's removal for its own")
    }

    @Test("a closed-account end reopens nothing for the deleted account while it waits on Spotlight")
    func closedAccountEndReopensNothingWhileItWaits() async throws {
        let groupName = captureSuiteName()
        let suite = try #require(UserDefaults(suiteName: groupName))
        let fixture = try WindowPurgeFixture(suiteName: groupName, suite: suite)
        defer { fixture.cleanUp() }
        let debts = fixture.debts
        let settlement = fixture.settlement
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
        // Let any unexpected build return while deletion waits on Spotlight.
        laterBuild.release()
        try fixture.recordDebt(for: "window-a")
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

    @Test("a reconcile held at launch Spotlight cannot publish during a confirmed deletion")
    func closedAccountEndBlocksInFlightReconcile() async throws {
        let groupName = captureSuiteName()
        let suite = try #require(UserDefaults(suiteName: groupName))
        let fixture = try WindowPurgeFixture(suiteName: groupName, suite: suite)
        defer { fixture.cleanUp() }
        try fixture.recordDebt(for: "window-x")
        let launch = HeldSeam(held: true), teardown = HeldSeam(held: true)
        let builds = Box(0), activations = Box(0)
        let session = try windowSession("window-a", signOut: { false })
        let model = try windowModel(session: session, captureSuite: fixture.suiteName, scopeBuilder: { context in
            builds.value += 1
            return SessionScope(context: context, operations: SessionScopeOperations(
                activate: { activations.value += 1 }, quiesce: {}, resume: {}, invalidate: {}
            ))
        }, owedPurge: fixture.settlement, spotlight: {
            if launch.entered == 0 { await launch.pass() } else { await teardown.pass() }
        })
        await model.reconcileCurrentSession()
        #expect(builds.value == 1 && activations.value == 1)
        await fixture.settlement.settleOwedPurge()

        let reconcile = Task { await model.reconcileCurrentSession() }
        #expect(await waitFor { launch.entered == 1 })
        let deletion = Task { await model.signOutAfterAccountDeletion() }
        #expect(await waitFor { teardown.entered == 1 })
        // The launch reconcile has passed its entry guard. The old scope is
        // gone, but the deletion keeps its identity until teardown replies.
        #expect(!model.isCoordinatingSignOut && session.currentIdentity?.subject == "window-a")
        launch.release()
        await reconcile.value
        #expect(builds.value == 1 && activations.value == 1, "the in-flight reconcile reopened the deleted account")
        #expect(model.activeSessionScope == nil)
        teardown.release()
        await deletion.value
        #expect(session.authState == .signedOut && teardown.entered == 1)
    }

    /// Reconciliation stays blocked before local sign-out starts and while deactivation awaits Spotlight.
    @Test("deactivation blocks reconciliation before local sign-out and during Spotlight teardown")
    func reconcileBetweenSignOutAndEndStartsNothing() async throws {
        let groupName = captureSuiteName()
        let suite = try #require(UserDefaults(suiteName: groupName))
        let fixture = try WindowPurgeFixture(suiteName: groupName, suite: suite)
        defer { fixture.cleanUp() }
        try fixture.recordDebt(for: "window-x")
        let builds = Box(0), removals = Box(0), teardown = HeldSeam(held: true)
        let session = try windowSession("window-a", signOut: { false })
        let model = try windowModel(session: session, captureSuite: fixture.suiteName, scopeBuilder: { context in
            builds.value += 1
            return SessionScope(context: context)
        }, owedPurge: fixture.settlement, spotlight: {
            removals.value += 1
            if session.authState == .signedOut, teardown.entered == 0 { await teardown.pass() }
        })
        await model.reconcileCurrentSession()
        await fixture.settlement.settleOwedPurge()
        #expect(fixture.settlement.launchOutcome?.accountID == "window-x")
        let deactivation: Task<Void, Never>
        if #available(macOS 26, iOS 26, *) {
            // Run the end up to its first suspension, before its queued transaction can acquire the main actor.
            deactivation = Task.immediate { @MainActor in await model.signOutAfterAccountDeactivation() }
            #expect(!model.isCoordinatingSignOut && session.currentIdentity?.subject == "window-a")
            await model.reconcileCurrentSession()
            #expect(removals.value == 0, "reconciliation started before deactivation's local sign-out")
        } else {
            deactivation = Task { await model.signOutAfterAccountDeactivation() }
        }
        #expect(await waitFor { teardown.entered == 1 })
        // A second end completes with no scope left. Its return must not release the held deactivation.
        await model.signOutAfterAccountDeletion()
        let removalsBeforeReconcile = removals.value
        await model.reconcileCurrentSession()
        #expect(removals.value == removalsBeforeReconcile, "reconciliation started during deactivation's teardown")
        teardown.release()
        await deactivation.value
        #expect(builds.value == 1 && model.activeSessionScope == nil && session.authState == .signedOut, "a scope was prepared")

        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources/AppFeature/SessionCoordinator.swift"), encoding: .utf8)
        for kind in ["accountDeleted", "accountDeactivated"] {
            let held = "closedAccountEndsInFlight+=1defer{closedAccountEndsInFlight-=1}awaitrunSignOut(.\(kind))"
            #expect(source.filter { !$0.isWhitespace }.contains(held), "the \(kind) end does not take the hold before its sign-out")
        }
    }
}

@MainActor
private final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}
