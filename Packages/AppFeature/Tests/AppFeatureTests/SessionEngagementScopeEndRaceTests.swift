import AuthKit
import CoreKit
import Foundation
import Networking
import os
import Persistence
import Testing
@testable import AppFeature
@testable import EngagementFeature

/// W0-ENGAGE02 round 3 — a streak answer still in flight when a scope ends
/// (invariant 10, CR1-ungated-branch-review-02).
///
/// The authoritative signed-out teardown and the account-replacement path both
/// end the session's feature models — withdrawing the countdown with
/// `.scopeEnded` — several awaits BEFORE the scope's permit is invalidated. In
/// that gap the permit is still valid, so a `/book/me/streak` answer that lands
/// there used to commit and put account A's countdown back on the lock screen
/// (and fire A's milestone into a presenter nobody draws, spending A's
/// once-a-day celebration). Ending the scope now fences the streak model
/// itself, whatever the permit says.
///
/// The same gap held for a goal change: its App Group write is queued on the
/// writer and commits under a seal checked at flush time, so a write still
/// queued at the owner's end landed in the gap too (same-class audit).
///
/// RED PROOF (`54e36a0`): every test below failed — `present:12` after
/// `end:scopeEnded`, a milestone queued after `dismissAll()`, and a queued
/// goal write committed after the owner ended.
@Suite("Session engagement scope-end race", .serialized)
@MainActor
struct SessionEngagementScopeEndRaceTests {

    // MARK: - The gap itself, deterministically

    /// What the held pull-to-refresh answers with. A failure matters as much
    /// as a streak: a failed refresh over a loaded streak keeps the loaded one
    /// and still reconciles the lock screen, which is a re-present too.
    enum GapAnswer: String, CaseIterable, Sendable {
        case streak, failure
    }

    @Test("an answer landing after the owner ends, while the permit is still valid, states nothing", arguments: GapAnswer.allCases)
    func anAnswerInTheTeardownGapStatesNothing(answer: GapAnswer) async throws {
        let lockScreen = GapLockScreen()
        let loaded = DeployedEngagementWire.streak(current: 12, lastActiveDate: EveningClock.yesterday)
        let client = ScriptedStreakClient(streaks: [loaded, answer == .streak ? loaded : Data("not a streak".utf8)])
        let scope = SessionScope(context: try raceContext("engage02-gap"))
        let owner = raceOwner(scope: scope, client: client, lockScreen: lockScreen)
        owner.refreshEngagementForForeground()
        await settleOnMain(reason: "A's countdown") { lockScreen.liveClaim != nil }
        #expect(lockScreen.events == ["present:12"])

        // A pull-to-refresh on the Streak screen, held at the network.
        client.hold("/book/me/streak")
        let pull = Task { await owner.streak.refresh() }
        await settleOnMain(reason: "the refresh to reach the network") { client.requests(to: "/book/me/streak") == 2 }

        owner.endScope()
        // Exactly the teardown's gap: the owner has ended, the permit has not.
        #expect((try? scope.permit.begin()) != nil)
        client.release()
        await pull.value

        #expect(lockScreen.events == ["present:12", "end:scopeEnded"])
        #expect(lockScreen.liveClaim == nil)
    }

    @Test("ending the owner cancels a streak load still in flight")
    func endingTheOwnerCancelsTheLoadInFlight() async throws {
        let client = ScriptedStreakClient(streaks: [DeployedEngagementWire.streak(current: 12, lastActiveDate: EveningClock.yesterday)])
        client.hold("/book/me/streak")
        let owner = raceOwner(scope: SessionScope(context: try raceContext("engage02-slot")), client: client, lockScreen: GapLockScreen())
        owner.refreshEngagementForForeground()
        await settleOnMain(reason: "the load to reach the network") { client.requests(to: "/book/me/streak") == 1 }

        owner.endScope()

        // Delivered synchronously by the cancel: nothing is left asking the
        // network on behalf of an account whose scope is over.
        #expect(client.cancelledPaths() == ["/book/me/streak"])
        client.release()

        // And an ended model starts nothing new — not even a pull-to-refresh.
        await owner.streak.refresh()
        #expect(client.requests(to: "/book/me/streak") == 1)
    }

    @Test("a milestone answer landing after the owner ends is neither drawn nor spent")
    func aMilestoneInTheTeardownGapIsNotSpent() async throws {
        let today = StreakModel.iso8601String(from: EveningClock.evening)
        let client = ScriptedStreakClient(streaks: [
            DeployedEngagementWire.streak(current: 6, lastActiveDate: EveningClock.yesterday),
            DeployedEngagementWire.streak(current: 7, lastActiveDate: today),
        ])
        let owner = raceOwner(scope: SessionScope(context: try raceContext("engage02-milestone")), client: client, lockScreen: GapLockScreen())
        owner.refreshEngagementForForeground()
        await settleOnMain(reason: "A's streak") { owner.streak.streakActivityTruth != nil }

        client.hold("/book/me/streak")
        let pull = Task { await owner.streak.refresh() }
        await settleOnMain(reason: "the refresh to reach the network") { client.requests(to: "/book/me/streak") == 2 }
        owner.endScope()
        client.release()
        await pull.value

        // Not queued into a presenter nobody draws — which would also have
        // recorded the day and swallowed A's real celebration on return.
        #expect(owner.celebrations.currentEvent == nil)
        #expect(owner.streak.streakActivityTruth?.streakDays == 6)
    }

    @Test("a goal write still queued when the owner ends commits nothing, and a later goal change changes nothing")
    func aQueuedGoalWriteInTheTeardownGapCommitsNothing() async throws {
        let scope = SessionScope(context: try raceContext("engage02-goal"))
        let appGroup = DeferredGoalWriter()
        let owner = makeEngagementTestSessionFeatureModels(
            scope: scope,
            model: nil,
            engagementClient: ScriptedStreakClient(streaks: [DeployedEngagementWire.streak(current: 12, lastActiveDate: EveningClock.yesterday)]),
            sharedState: appGroup
        )
        let (changed, later) = try goalChanges(from: owner.dailyGoal.goalMinutes)
        owner.dailyGoal.setGoal(changed)
        await settleOnMain(reason: "the goal write to queue") { appGroup.queuedGoalWrites == 1 }
        #expect(appGroup.queuedGoalWrites == 1)

        owner.endScope()
        // Exactly the teardown's gap: the owner has ended, the permit has not.
        #expect((try? scope.permit.begin()) != nil)
        appGroup.flushQueuedGoalWrites()
        #expect(appGroup.committedGoals.isEmpty)

        // A goal change after the end — the screen can still be up in the gap —
        // changes neither this account's goal nor the App Group.
        owner.dailyGoal.setGoal(later)
        #expect(owner.dailyGoal.goalMinutes == changed)
    }

    // MARK: - Through the two coordinator paths

    @Test("the authoritative signed-out teardown leaves no countdown and no snapshot of A behind")
    func authoritativeSignedOutTeardownFencesTheStreak() async throws {
        let session = try engagementSession(subject: "engage02-a")
        let race = try await armedRace(session: session)

        #expect(await session.signOut())
        await race.model.reconcileCurrentSession()
        await race.pull.value
        await race.publishResolved()

        #expect(race.lockScreen.events == ["present:12", "end:scopeEnded"])
        #expect(race.lockScreen.liveClaim == nil)
        #expect(race.group.object(forKey: SharedStateKeys.streakDays) == nil)
        #expect(race.appGroup.flushedGoalWrites == 1)
        #expect(race.appGroup.committedGoals.isEmpty)
    }

    @Test("replacing the account leaves no countdown and no snapshot of A behind")
    func accountReplacementFencesTheStreak() async throws {
        let session = try engagementSession(subject: "engage02-a")
        let race = try await armedRace(session: session)

        try session.establishHermeticSession(identity: try engagementIdentity("engage02-b"), tokens: raceTokens("engage02-b"))
        await race.model.reconcileCurrentSession()
        await race.pull.value
        await race.publishResolved()

        #expect(race.lockScreen.events == ["present:12", "end:scopeEnded"])
        #expect(race.lockScreen.liveClaim == nil)
        #expect(race.group.object(forKey: SharedStateKeys.streakDays) == nil)
        #expect(race.appGroup.flushedGoalWrites == 1)
        #expect(race.appGroup.committedGoals.isEmpty)
    }
}

// MARK: - The armed race

/// Account A signed in, its countdown up, a pull-to-refresh held at
/// `/book/me/streak`, a background publish held at `/book/me/dashboard` and a
/// goal write queued on the App Group writer. The lock screen releases all
/// three the moment the teardown withdraws A's countdown — so they land in the
/// gap between that withdrawal and the permit's invalidation, which is where
/// the defect lived.
@MainActor
private struct ArmedRace {
    let model: AppModel
    let owner: SessionFeatureModels
    let lockScreen: GapLockScreen
    let group: UserDefaults
    let appGroup: DeferredGoalWriter
    let pull: Task<Void, Never>

    func publishResolved() async {
        await settleOnMain(reason: "A's publish to resolve") {
            if case .loading = owner.dashboard.loadState { return false }
            return true
        }
        if case .loading = owner.dashboard.loadState { Issue.record("A's background publish never resolved") }
    }
}

@MainActor
private func armedRace(session: SessionManager) async throws -> ArmedRace {
    let lockScreen = GapLockScreen()
    let suite = "cf-race-\(UUID().uuidString)"
    let group = try #require(UserDefaults(suiteName: suite))
    // Snapshots go to a real writer on a private suite; goal writes queue.
    let appGroup = DeferredGoalWriter(forwardingSnapshotsTo: SharedStateWriter(suiteName: suite, debounceInterval: 0))
    let clientA = ScriptedStreakClient(streaks: [DeployedEngagementWire.streak(current: 12, lastActiveDate: EveningClock.yesterday)])
    let clientB = ScriptedStreakClient(streaks: [DeployedEngagementWire.streak(current: 5, lastActiveDate: EveningClock.yesterday)])
    let model = makeTestAppModel(
        session: session,
        scopeBuilder: { SessionScope(context: $0) },
        sessionFeatureModelsBuilder: { scope, model in
            let owner = makeEngagementTestSessionFeatureModels(
                scope: scope,
                model: model,
                engagementClient: scope.context.accountID == "engage02-a" ? clientA : clientB,
                sharedState: appGroup,
                backgroundTasks: FakeBackgroundTasks(log: EventLog(), group: group)
            )
            owner.streak.now = { EveningClock.evening }
            owner.streak.activityHook = StreakActivityHook(surface: StreakActivitySurface(presenter: lockScreen))
            return owner
        }
    )
    await model.reconcileCurrentSession()
    let owner = try #require(model.activeSessionFeatureModels)
    owner.refreshEngagementForForeground()
    await settleOnMain(reason: "A's countdown") { lockScreen.liveClaim != nil }
    #expect(lockScreen.events == ["present:12"])

    clientA.hold("/book/me/streak", "/book/me/dashboard")
    let pull = Task { await owner.streak.refresh() }
    owner.publishSnapshotForBackground()
    await settleOnMain(reason: "A's refresh and publish to reach the network") {
        clientA.requests(to: "/book/me/streak") == 2 && clientA.requests(to: "/book/me/dashboard") == 1
    }
    #expect(clientA.requests(to: "/book/me/streak") == 2)
    owner.dailyGoal.setGoal(try goalChanges(from: owner.dailyGoal.goalMinutes).changed)
    await settleOnMain(reason: "A's goal write to queue") { appGroup.queuedGoalWrites == 1 }
    #expect(appGroup.queuedGoalWrites == 1)
    lockScreen.onScopeEnded = {
        clientA.release()
        appGroup.flushQueuedGoalWrites()
    }
    return ArmedRace(model: model, owner: owner, lockScreen: lockScreen, group: group, appGroup: appGroup, pull: pull)
}

/// Two goals, each different from the one before it.
private func goalChanges(from current: Int) throws -> (changed: Int, later: Int) {
    let changed = try #require(DailyGoalStore.tiers.first { $0 != current })
    let later = try #require(DailyGoalStore.tiers.first { $0 != changed })
    return (changed, later)
}

@MainActor
private func raceOwner(scope: SessionScope, client: ScriptedStreakClient, lockScreen: GapLockScreen) -> SessionFeatureModels {
    let owner = makeEngagementTestSessionFeatureModels(
        scope: scope,
        model: nil,
        engagementClient: client,
        sharedState: SharedStateWriter(suiteName: "cf-race-\(UUID().uuidString)", debounceInterval: 0)
    )
    owner.streak.now = { EveningClock.evening }
    owner.streak.activityHook = StreakActivityHook(surface: StreakActivitySurface(presenter: lockScreen))
    return owner
}

private func raceContext(_ subject: String) throws -> AccountContext {
    AccountContext(identity: try engagementIdentity(subject), config: makeTestValidatedConfig())
}

private func raceTokens(_ subject: String) -> StoredTokens {
    StoredTokens(
        idToken: "id-\(subject)",
        accessToken: "access-\(subject)",
        refreshToken: "refresh-\(subject)",
        expiresAt: Date().addingTimeInterval(3_600)
    )
}

// MARK: - Doubles

/// One lock screen; can run a hook the moment a scope's countdown is withdrawn.
@MainActor
private final class GapLockScreen: StreakActivityPresenting {
    var areActivitiesPermitted = true
    var onScopeEnded: (() -> Void)?
    private(set) var liveClaim: StreakActivityClaim?
    private(set) var events: [String] = []

    func present(_ claim: StreakActivityClaim) {
        events.append("present:\(claim.streakDays)")
        liveClaim = claim
    }

    func end(reason: StreakActivityEndReason) {
        events.append("end:\(reason.rawValue)")
        liveClaim = nil
        if reason == .scopeEnded { onScopeEnded?() }
    }
}

/// The App Group writer with its goal queue made visible.
///
/// The real writer accepts a goal write, queues it behind whatever it is
/// flushing, and checks the write's seal only when the write runs. This keeps
/// the queue until ``flushQueuedGoalWrites()`` runs it — through the SAME
/// seal the model handed over — so a test can run it at an exact moment.
/// Snapshots, if a writer is given, go straight to it.
private final class DeferredGoalWriter: SharedAppStatePublishing {
    private struct State {
        var queued: [(goal: Int, seal: (any SharedStateWriteSeal)?)] = []
        var queuedCount = 0
        var flushedCount = 0
        var committed: [Int] = []
    }

    private let snapshots: (any SharedAppStatePublishing)?
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(forwardingSnapshotsTo snapshots: (any SharedAppStatePublishing)? = nil) {
        self.snapshots = snapshots
    }

    var queuedGoalWrites: Int { state.withLockUnchecked { $0.queuedCount } }
    var flushedGoalWrites: Int { state.withLockUnchecked { $0.flushedCount } }
    var committedGoals: [Int] { state.withLockUnchecked { $0.committed } }

    /// Runs every queued goal write now, each under its own seal.
    func flushQueuedGoalWrites() {
        let queued = state.withLockUnchecked { state in
            defer { state.queued = [] }
            return state.queued
        }
        for write in queued {
            let wrote = write.seal?.commitWrite {} ?? true
            state.withLockUnchecked { state in
                state.flushedCount += 1
                if wrote { state.committed.append(write.goal) }
            }
        }
    }

    func publish(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {
        await snapshots?.publish(snapshot, seal: seal)
    }

    func publishNow(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {
        await snapshots?.publishNow(snapshot, seal: seal)
    }

    func updateGoalState(goalMinutes: Int, progressMinutes: Int?, seal: (any SharedStateWriteSeal)?) async {
        state.withLockUnchecked { state in
            state.queued.append((goalMinutes, seal))
            state.queuedCount += 1
        }
    }
}

/// Serves ``DeployedEngagementWire`` bodies with a scripted sequence of streak
/// answers (the last repeats), and holds any path it is told to until released.
private final class ScriptedStreakClient: APIClientProtocol, Sendable {
    private struct State {
        var streaks: [Data]
        var held: Set<String> = []
        var waiting: [CheckedContinuation<Void, Never>] = []
        var paths: [String] = []
        var cancelled: [String] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(streaks: [Data]) {
        precondition(!streaks.isEmpty)
        state = OSAllocatedUnfairLock(uncheckedState: State(streaks: streaks))
    }

    func hold(_ paths: String...) { state.withLockUnchecked { $0.held.formUnion(paths) } }
    func requests(to path: String) -> Int { state.withLockUnchecked { $0.paths.filter { $0 == path }.count } }
    func cancelledPaths() -> [String] { state.withLockUnchecked { $0.cancelled } }

    func release() {
        let waiting = state.withLockUnchecked { state -> [CheckedContinuation<Void, Never>] in
            state.held = []
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let path = endpoint.path
        let streak = state.withLockUnchecked { state -> Data in
            guard path == "/book/me/streak" else { return state.streaks[0] }
            return state.streaks.count > 1 ? state.streaks.removeFirst() : state.streaks[0]
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let held = state.withLockUnchecked { state -> Bool in
                    state.paths.append(path)
                    guard state.held.contains(path) else { return false }
                    state.waiting.append(continuation)
                    return true
                }
                if !held { continuation.resume() }
            }
        } onCancel: {
            state.withLockUnchecked { $0.cancelled.append(path) }
        }
        guard let body = DeployedEngagementWire.body(forPath: path, streak: streak) else {
            throw AppError.notFound
        }
        return try JSONCoding.decoder.decode(T.self, from: body)
    }
}
