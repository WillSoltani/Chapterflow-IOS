import AuthKit
import CoreKit
import Foundation
import Networking
import os
import Persistence
import Testing
@testable import AppFeature
@testable import EngagementFeature

/// W0-ENGAGE02 — what one session scope leaves behind when it ends, and the
/// background publish that produces the widgets' snapshot.
///
/// RED PROOF (branch `8ca6109` + base `ea093c9`):
/// - E: signing out left account A's streak countdown on the lock screen —
///   nothing on the teardown path withdrew it (`grep -rn 'withdraw'
///   Packages/AppFeature/Sources` answered nothing).
/// - H: the background publish ran its requests and a debounced write with no
///   background-task assertion (`grep beginBackgroundTask` answered nothing).
/// - J: no test switched accounts and looked at what survived.
/// - M: nothing drew a `CelebrationPresenter`.
@Suite("Session engagement lifecycle", .serialized)
@MainActor
struct SessionEngagementLifecycleTests {

    // MARK: - E: scope end withdraws the countdown (invariant 10)

    @Test("sign-out withdraws the streak countdown before the next scope can present")
    func signOutWithdrawsTheStreakCountdownBeforeTheNextScope() async throws {
        let lockScreen = LockScreenPresenter()
        let surface = StreakActivitySurface(presenter: lockScreen)
        let session = try engagementSession(subject: "engage02-a")
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { SessionScope(context: $0) },
            sessionFeatureModelsBuilder: { scope, model in
                let owner = makeEngagementTestSessionFeatureModels(
                    scope: scope,
                    model: model,
                    engagementClient: EngagementWireClient(streak: DeployedEngagementWire.streak(
                        current: scope.context.accountID == "engage02-a" ? 12 : 5,
                        lastActiveDate: EveningClock.yesterday
                    )),
                    sharedState: SharedStateWriter(suiteName: "cf-e-\(UUID().uuidString)", debounceInterval: 0)
                )
                owner.streak.now = { EveningClock.evening }
                owner.streak.activityHook = StreakActivityHook(surface: surface)
                return owner
            }
        )

        await model.reconcileCurrentSession()
        try #require(model.activeSessionFeatureModels).refreshEngagementForForeground()
        await settleOnMain(reason: "A's countdown") { lockScreen.liveClaim != nil }
        #expect(lockScreen.events == ["present:12"])

        await model.signOut()

        // Withdrawn by the teardown itself — not left for B's hook to notice.
        #expect(lockScreen.events == ["present:12", "end:scopeEnded"])
        #expect(lockScreen.liveClaim == nil)

        try session.establishHermeticSession(
            identity: try engagementIdentity("engage02-b"),
            tokens: engagementTokens("engage02-b")
        )
        await model.reconcileCurrentSession()
        try #require(model.activeSessionFeatureModels).refreshEngagementForForeground()
        await settleOnMain(reason: "B's countdown") { lockScreen.liveClaim?.streakDays == 5 }

        #expect(lockScreen.events == ["present:12", "end:scopeEnded", "present:5"])
    }

    // MARK: - J: an account switch carries nothing of account A (invariant 18)

    @Test("an account switch carries no streak, snapshot write, live claim or celebration of account A")
    func accountSwitchCarriesNothingOfAccountA() async throws {
        let lockScreen = LockScreenPresenter()
        let surface = StreakActivitySurface(presenter: lockScreen)
        let suite = "cf-j-\(UUID().uuidString)"
        let group = try #require(UserDefaults(suiteName: suite))
        // One App Group writer per process, as in production.
        let writer = SharedStateWriter(suiteName: suite, debounceInterval: 0)
        let clientA = EngagementWireClient(
            streak: DeployedEngagementWire.streak(current: 12, lastActiveDate: EveningClock.yesterday),
            holdsDashboard: true
        )
        let clientB = EngagementWireClient(
            streak: DeployedEngagementWire.streak(current: 5, lastActiveDate: EveningClock.yesterday)
        )
        let session = try engagementSession(subject: "engage02-a")
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { SessionScope(context: $0) },
            sessionFeatureModelsBuilder: { scope, model in
                let owner = makeEngagementTestSessionFeatureModels(
                    scope: scope,
                    model: model,
                    engagementClient: scope.context.accountID == "engage02-a" ? clientA : clientB,
                    sharedState: writer,
                    backgroundTasks: FakeBackgroundTasks(log: EventLog(), group: group)
                )
                owner.streak.now = { EveningClock.evening }
                owner.streak.activityHook = StreakActivityHook(surface: surface)
                return owner
            }
        )

        // Account A: a loaded streak, its countdown, a milestone on screen and
        // a background publish still waiting on the network.
        await model.reconcileCurrentSession()
        let ownerA = try #require(model.activeSessionFeatureModels)
        ownerA.refreshEngagementForForeground()
        await settleOnMain(reason: "A's countdown") { lockScreen.liveClaim != nil }
        ownerA.celebrations.enqueue(.streakMilestone(streak: 7))
        ownerA.celebrations.present()
        ownerA.publishSnapshotForBackground()
        await settleOnMain(reason: "A's publish to reach the network") {
            clientA.requestedPaths().contains("/book/me/dashboard")
        }

        // A signs out and B signs in; only then does A's publish get its answer.
        await model.signOut()
        try session.establishHermeticSession(
            identity: try engagementIdentity("engage02-b"),
            tokens: engagementTokens("engage02-b")
        )
        await model.reconcileCurrentSession()
        let ownerB = try #require(model.activeSessionFeatureModels)
        clientA.release()
        await settleOnMain(reason: "A's publish to resolve") {
            if case .loading = ownerA.dashboard.loadState { return false }
            return true
        }

        // Streak state: B's owner is new, and states B's server truth.
        #expect(ownerB !== ownerA)
        #expect(ownerB.streak.streakActivityTruth == nil)
        ownerB.refreshEngagementForForeground()
        await settleOnMain(reason: "B's streak") { ownerB.streak.streakActivityTruth != nil }
        #expect(ownerB.streak.streakActivityTruth?.streakDays == 5)
        // Snapshot write: A's resolved publish wrote nothing into the group.
        #expect(group.object(forKey: SharedStateKeys.streakDays) == nil)
        // Live claim: A's countdown was ended by A's teardown, and B's replaced nothing.
        #expect(lockScreen.events == ["present:12", "end:scopeEnded", "present:5"])
        // Celebration: A's milestone went with A; B's shell has none.
        #expect(ownerA.celebrations.currentEvent == nil)
        #expect(ownerB.celebrations.currentEvent == nil)

        // And the group is writable at all: B's own publish lands, with B's values.
        ownerB.publishSnapshotForBackground()
        await settleOnMain(reason: "B's publish") { group.object(forKey: SharedStateKeys.streakDays) != nil }
        #expect(group.integer(forKey: SharedStateKeys.streakDays) == 5)
    }

    // MARK: - H: the background publish holds one assertion (invariant 9)

    @Test("the background publish holds one assertion from before its first request until it is written")
    func backgroundPublishHoldsOneAssertionUntilWritten() async throws {
        let log = EventLog()
        let suite = "cf-h-\(UUID().uuidString)"
        let group = try #require(UserDefaults(suiteName: suite))
        let tasks = FakeBackgroundTasks(log: log, group: group)
        let client = EngagementWireClient(
            streak: DeployedEngagementWire.streak(current: 4, lastActiveDate: "2026-09-25"),
            log: log
        )
        let owner = try makePublishOwner(client: client, suite: suite, tasks: tasks)

        owner.publishSnapshotForBackground()
        await settleOnMain(reason: "the publish to end its assertion") { tasks.endCount > 0 }

        let events = log.events
        #expect(events.first == "begin")
        #expect(events.filter { $0 == "begin" }.count == 1)
        #expect(events.filter { $0.hasPrefix("request:") }.count == 4)
        // Ended once, and only after the App Group held the snapshot.
        #expect(events.last == "end:written")
        #expect(tasks.endCount == 1)
        #expect(group.integer(forKey: SharedStateKeys.streakDays) == 4)
    }

    @Test("an expired background publish ends its assertion once and writes nothing")
    func expiredBackgroundPublishWritesNothing() async throws {
        let log = EventLog()
        let suite = "cf-h-\(UUID().uuidString)"
        let group = try #require(UserDefaults(suiteName: suite))
        let tasks = FakeBackgroundTasks(log: log, group: group)
        let client = EngagementWireClient(
            streak: DeployedEngagementWire.streak(current: 4, lastActiveDate: "2026-09-25"),
            holdsDashboard: true,
            log: log
        )
        let owner = try makePublishOwner(client: client, suite: suite, tasks: tasks)

        owner.publishSnapshotForBackground()
        await settleOnMain(reason: "the publish to reach the network") {
            client.requestedPaths().contains("/book/me/dashboard")
        }
        tasks.expire()
        #expect(tasks.endCount == 1)

        // iOS took the time back before the answer arrived; the answer then
        // arrives (the process was resumed later) and must write nothing.
        client.release()
        await settleOnMain(reason: "the expired publish to resolve") {
            if case .loading = owner.dashboard.loadState { return false }
            return true
        }
        #expect(tasks.endCount == 1)
        #expect(group.object(forKey: SharedStateKeys.streakDays) == nil)
        #expect(log.events.filter { $0 == "begin" }.count == 1)
    }

    @Test("an expiry while the write waits its turn commits nothing, and ends the assertion once")
    func anExpiryDuringTheWriteCommitsNothing() async throws {
        let log = EventLog()
        let group = try #require(UserDefaults(suiteName: "cf-h-\(UUID().uuidString)"))
        let tasks = FakeBackgroundTasks(log: log, group: group)
        let writer = HeldWriter()
        let context = AccountContext(identity: try engagementIdentity("engage02-h"), config: makeTestValidatedConfig())
        let owner = makeEngagementTestSessionFeatureModels(
            scope: SessionScope(context: context),
            model: nil,
            engagementClient: EngagementWireClient(
                streak: DeployedEngagementWire.streak(current: 4, lastActiveDate: "2026-09-25")
            ),
            sharedState: writer,
            backgroundTasks: tasks
        )

        // The answers are in and the snapshot is with the writer, which has
        // not committed yet (a flush ahead of it, a cover being staged).
        owner.publishSnapshotForBackground()
        await settleOnMain(reason: "the snapshot to reach the writer") { writer.isHolding }
        tasks.expire()
        writer.release()
        await settleOnMain(reason: "the publish to resolve") {
            if case .loading = owner.dashboard.loadState { return false }
            return true
        }

        #expect(writer.committed == 0)
        #expect(tasks.endCount == 1)
    }

    // MARK: - M and F: the shell and the app-target presenter, by source

    @Test("the authenticated shell draws the session's celebrations once; the guest shell draws none")
    func authenticatedShellMountsTheSessionCelebrationOverlay() throws {
        let root = try appFeatureSource("AppRootView.swift")
        let shell = try section(of: root, from: "private var mainTabView: some View {", to: "// MARK: - Tab content")
        #expect(shell.contains(".celebrationOverlay(model.requiredSessionFeatureModels.celebrations)"))

        let tabContent = try appFeatureSource("AppRootView+TabContent.swift")
        let guest = try section(of: tabContent, from: "var guestTabView: some View {", to: "// MARK: - Guest tab content")
        #expect(!guest.contains("celebrationOverlay") && !guest.contains("CelebrationView"))

        // Mounted once in the whole shell: a second overlay is a second presenter's worth of confetti.
        let mounts = try appFeatureSources().reduce(0) { total, source in
            total + source.components(separatedBy: "celebrationOverlay(").count - 1
                + source.components(separatedBy: "CelebrationView(").count - 1
        }
        #expect(mounts == 1)
    }

    @Test("the ActivityKit presenter replaces a live countdown; it never swallows a new claim")
    func streakCountdownPresenterReplacesRatherThanSwallows() throws {
        let manager = try repositorySource("ChapterFlow/LiveActivities/ReadingSessionActivityManager.swift")
        let type = try section(of: manager, from: "final class StreakAtRiskActivityManager", to: "// MARK: - Reconciliation")
        let present = try section(of: type, from: "func present(_ claim: StreakActivityClaim)", to: "func end(reason:")

        #expect(!present.contains("guard currentActivity == nil"))
        // End the live one, THEN request — and only a granted request is live.
        let ending = try #require(present.range(of: ".end(nil, dismissalPolicy: .immediate)"))
        let request = try #require(present.range(of: "Activity<StreakAtRiskAttributes>.request("))
        let granted = try #require(present.range(of: "liveClaim = claim"))
        #expect(ending.lowerBound < request.lowerBound)
        #expect(request.lowerBound < granted.lowerBound)
    }
}

// MARK: - Fixtures

/// 8:30 pm on a fixed day, read in the SAME calendar `StreakModel` reads, so
/// "at risk" and the day keys agree whatever zone the host runs in.
enum EveningClock {
    private static let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_790_000_000))
    static let evening = day.addingTimeInterval((20 * 60 + 30) * 60)
    static let yesterday = StreakModel.iso8601String(from: day.addingTimeInterval(-12 * 60 * 60))
}

/// One lock screen, recording what it was asked to state.
@MainActor
final class LockScreenPresenter: StreakActivityPresenting {
    var areActivitiesPermitted = true
    private(set) var liveClaim: StreakActivityClaim?
    private(set) var events: [String] = []

    func present(_ claim: StreakActivityClaim) {
        events.append("present:\(claim.streakDays)")
        liveClaim = claim
    }

    func end(reason: StreakActivityEndReason) {
        events.append("end:\(reason.rawValue)")
        liveClaim = nil
    }
}

/// An ordered record shared by the network stub and the assertion fake.
final class EventLog: Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: [String]())
    var events: [String] { storage.withLock { $0 } }
    func record(_ event: String) { storage.withLock { $0.append(event) } }
}

/// Serves ``DeployedEngagementWire`` bodies; can hold the dashboard request
/// until released, to put a scope end or an expiry between request and answer.
final class EngagementWireClient: APIClientProtocol, Sendable {
    private struct State {
        var holdsDashboard: Bool
        var waiting: [CheckedContinuation<Void, Never>] = []
        var paths: [String] = []
        var cancelled: [String] = []
    }

    private let streak: Data
    private let log: EventLog?
    private let state: OSAllocatedUnfairLock<State>

    init(streak: Data, holdsDashboard: Bool = false, log: EventLog? = nil) {
        self.streak = streak
        self.log = log
        state = OSAllocatedUnfairLock(uncheckedState: State(holdsDashboard: holdsDashboard))
    }

    func requestedPaths() -> [String] { state.withLockUnchecked { $0.paths } }
    /// Requests whose task was cancelled while this client held them.
    func cancelledPaths() -> [String] { state.withLockUnchecked { $0.cancelled } }

    func release() {
        let waiting = state.withLockUnchecked { state -> [CheckedContinuation<Void, Never>] in
            state.holdsDashboard = false
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        log?.record("request:\(endpoint.path)")
        if endpoint.path == "/book/me/dashboard" {
            let path = endpoint.path
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let held = state.withLockUnchecked { state -> Bool in
                        state.paths.append(path)
                        guard state.holdsDashboard else { return false }
                        state.waiting.append(continuation)
                        return true
                    }
                    if !held { continuation.resume() }
                }
            } onCancel: {
                state.withLockUnchecked { $0.cancelled.append(path) }
            }
        } else {
            state.withLockUnchecked { $0.paths.append(endpoint.path) }
        }
        guard let body = DeployedEngagementWire.body(forPath: endpoint.path, streak: streak) else {
            throw AppError.notFound
        }
        return try JSONCoding.decoder.decode(T.self, from: body)
    }
}

/// A writer whose `publishNow` waits until released, then commits under the
/// seal exactly as `SharedStateWriter.performFlush` does.
final class HeldWriter: SharedAppStatePublishing, Sendable {
    private struct State {
        var waiting: CheckedContinuation<Void, Never>?
        var committed = 0
        var released = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    var isHolding: Bool { state.withLockUnchecked { $0.waiting != nil } }
    var committed: Int { state.withLockUnchecked { $0.committed } }

    func release() {
        let waiting = state.withLockUnchecked { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            defer { state.waiting = nil }
            return state.waiting
        }
        waiting?.resume()
    }

    func publishNow(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {
        await withCheckedContinuation { continuation in
            let released = state.withLockUnchecked { state -> Bool in
                if !state.released { state.waiting = continuation }
                return state.released
            }
            if released { continuation.resume() }
        }
        _ = seal?.commitWrite { state.withLockUnchecked { $0.committed += 1 } }
    }

    func publish(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {
        await publishNow(snapshot, seal: seal)
    }

    func updateGoalState(goalMinutes: Int, progressMinutes: Int?, seal: (any SharedStateWriteSeal)?) async {}
}

/// Grants every assertion, records begin/end, and lets a test expire one.
@MainActor
final class FakeBackgroundTasks: BackgroundTaskAsserting {
    private let log: EventLog
    private let group: UserDefaults
    private var expiry: (@MainActor @Sendable () -> Void)?
    private(set) var endCount = 0

    init(log: EventLog, group: UserDefaults) {
        self.log = log
        self.group = group
    }

    func beginAssertion(
        named name: String,
        onExpiry: @escaping @MainActor @Sendable () -> Void
    ) -> BackgroundTaskAssertion? {
        log.record("begin")
        expiry = onExpiry
        return BackgroundTaskAssertion(rawValue: 1)
    }

    func endAssertion(_ assertion: BackgroundTaskAssertion) {
        endCount += 1
        let written = group.object(forKey: SharedStateKeys.streakDays) != nil
        log.record(written ? "end:written" : "end:unwritten")
    }

    func expire() { expiry?() }
}

@MainActor
private func makePublishOwner(
    client: EngagementWireClient,
    suite: String,
    tasks: FakeBackgroundTasks
) throws -> SessionFeatureModels {
    let context = AccountContext(identity: try engagementIdentity("engage02-h"), config: makeTestValidatedConfig())
    return makeEngagementTestSessionFeatureModels(
        scope: SessionScope(context: context),
        model: nil,
        engagementClient: client,
        sharedState: SharedStateWriter(suiteName: suite, debounceInterval: 0),
        backgroundTasks: tasks
    )
}

// MARK: - Sessions

@MainActor
func engagementSession(subject: String) throws -> SessionManager {
    SessionManager(
        tokenStore: InMemoryTokenStore(tokens: engagementTokens(subject)),
        refresher: StubTokenRefresher(),
        hermeticIdentity: try engagementIdentity(subject)
    )
}

func engagementIdentity(_ subject: String) throws -> SessionIdentity {
    try #require(SessionIdentity(subject: subject, username: "Reader", email: nil, source: .cognitoUserPool))
}

private func engagementTokens(_ subject: String) -> StoredTokens {
    StoredTokens(
        idToken: "id-\(subject)",
        accessToken: "access-\(subject)",
        refreshToken: "refresh-\(subject)",
        expiresAt: Date().addingTimeInterval(3_600)
    )
}

// MARK: - Source reads (pattern: AppCompositionSeamTests)

private func repositoryRoot(file: StaticString = #filePath) -> URL {
    URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent() // AppFeatureTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // AppFeature
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent() // repository root
}

private func repositorySource(_ path: String) throws -> String {
    try String(contentsOf: repositoryRoot().appending(path: path), encoding: .utf8)
}

private func appFeatureSource(_ name: String) throws -> String {
    try repositorySource("Packages/AppFeature/Sources/AppFeature/\(name)")
}

private func appFeatureSources() throws -> [String] {
    let directory = repositoryRoot().appending(path: "Packages/AppFeature/Sources/AppFeature")
    let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL }
        .filter { $0.pathExtension == "swift" } ?? []
    #expect(files.count > 20, "no AppFeature sources found to scan")
    return try files.map { try String(contentsOf: $0, encoding: .utf8) }
}

private func section(of source: String, from start: String, to end: String) throws -> String {
    let lower = try #require(source.range(of: start), "missing \(start)")
    let upper = try #require(
        source.range(of: end, range: lower.upperBound..<source.endIndex), "missing \(end) after \(start)"
    )
    return String(source[lower.lowerBound..<upper.lowerBound])
}
