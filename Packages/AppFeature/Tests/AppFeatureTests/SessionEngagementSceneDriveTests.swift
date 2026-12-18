import AuthKit
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature
@testable import EngagementFeature

/// W0-ENGAGE02 gate, round 1 — the scene-phase drives, end to end.
///
/// RED PROOF (`bb985c5`):
/// - `sceneDrivesReachTheOwner` asserted nothing about the owner, and no test
///   drove `AppModel.publishSnapshotForBackground()` /
///   `refreshEngagementForForeground()` with an active scope: deleting the
///   `.background` call from `AppRootView`, or no-op'ing the `AppModel`
///   forwarding, failed no lane.
/// - Re-adding a snapshot publish to the foreground drive (the 60 s XCUI stall
///   invariant 9 removes) failed only an account-switch test, by accident.
/// - The background publish ran in an unretained task: a scope end neither
///   cancelled its requests nor ended its assertion (AGENTS §9).
@Suite("Session engagement scene drives", .serialized)
@MainActor
struct SessionEngagementSceneDriveTests {

    // MARK: - What the AppModel's drives reach

    @Test("the foreground drive loads the owner's streak and publishes no snapshot")
    func foregroundDriveLoadsTheStreakAndPublishesNothing() async throws {
        let scene = try await SignedInScene.make()

        scene.model.refreshEngagementForForeground()

        await settleOnMain(reason: "the foreground drive to load the streak") {
            if case .loaded = scene.owner.streak.loadState { return true }
            return false
        }
        guard case .loaded(let streak) = scene.owner.streak.loadState else {
            Issue.record("the foreground drive must LOAD the deployed streak, got \(scene.owner.streak.loadState)")
            return
        }
        #expect(streak.currentStreak == 3)

        // Invariant 9: nothing on the foreground path publishes — no dashboard
        // request, no background assertion, no App Group write.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!scene.client.requestedPaths().contains("/book/me/dashboard"))
        #expect(!scene.log.events.contains("begin"))
        if case .loading = scene.owner.dashboard.loadState {} else {
            Issue.record("the foreground drive must not produce the snapshot, got \(scene.owner.dashboard.loadState)")
        }
        #expect(scene.group.object(forKey: SharedStateKeys.streakDays) == nil)
    }

    @Test("the background drive reaches the owner and writes the deployed truth")
    func backgroundDriveReachesTheOwnerAndWritesTheSnapshot() async throws {
        let scene = try await SignedInScene.make()

        scene.model.publishSnapshotForBackground()

        await settleOnMain(reason: "the background drive to write") { scene.tasks.endCount > 0 }
        guard case .loaded(let snapshot) = scene.owner.dashboard.loadState else {
            Issue.record("the background drive must produce the snapshot, got \(scene.owner.dashboard.loadState)")
            return
        }
        #expect(snapshot.streak.currentStreak == 3)
        #expect(snapshot.dueReviewTotal == 5)
        #expect(scene.group.integer(forKey: SharedStateKeys.streakDays) == 3)
        #expect(scene.group.integer(forKey: SharedStateKeys.dueReviewCount) == 5)
        #expect(scene.log.events.filter { $0 == "begin" }.count == 1)
        #expect(scene.tasks.endCount == 1)
    }

    @Test("AppRootView drives the owner on .active and on .background")
    func scenePhaseHandlerCallsBothDrives() throws {
        let root = try appFeatureFile("AppRootView.swift")
        let active = try slice(of: root, from: "case .active:", to: "case .background:")
        #expect(active.contains("model.refreshEngagementForForeground()"))
        #expect(!active.contains("model.publishSnapshotForBackground()"))
        let background = try slice(of: root, from: "case .background:", to: "default:")
        #expect(background.contains("model.publishSnapshotForBackground()"))
    }

    // MARK: - The background publish is retained, replaced and cancelled

    @Test("a scope end cancels the background publish it holds, and ends its assertion")
    func scopeEndCancelsTheHeldBackgroundPublish() async throws {
        let held = try HeldPublish.make()

        held.owner.publishSnapshotForBackground()
        await settleOnMain(reason: "the publish to reach the network") {
            held.client.requestedPaths().contains("/book/me/dashboard")
        }
        held.owner.endScope()

        // Released at the scope end — not whenever the network next answers.
        #expect(held.tasks.endCount == 1)
        await settleOnMain(reason: "the ended scope's request to be cancelled") {
            held.client.cancelledPaths().contains("/book/me/dashboard")
        }
        #expect(held.client.cancelledPaths().contains("/book/me/dashboard"))

        held.client.release()
        try await Task.sleep(for: .milliseconds(300))
        #expect(held.group.object(forKey: SharedStateKeys.streakDays) == nil)
        #expect(held.tasks.endCount == 1)
    }

    @Test("a second background transition replaces the first publish: one assertion at a time")
    func aNewBackgroundTransitionReplacesTheHeldPublish() async throws {
        let held = try HeldPublish.make()

        held.owner.publishSnapshotForBackground()
        await settleOnMain(reason: "the first publish to reach the network") {
            held.client.requestedPaths().contains("/book/me/dashboard")
        }
        held.owner.publishSnapshotForBackground()

        // The first publish's assertion ended when the second began.
        #expect(held.log.events.filter { $0 == "begin" }.count == 2)
        #expect(held.tasks.endCount == 1)
        await settleOnMain(reason: "the first request to be cancelled") {
            held.client.cancelledPaths().contains("/book/me/dashboard")
        }
        #expect(held.client.cancelledPaths().contains("/book/me/dashboard"))

        held.client.release()
        await settleOnMain(reason: "the second publish to write") { held.tasks.endCount == 2 }
        #expect(held.group.integer(forKey: SharedStateKeys.streakDays) == 4)
        #expect(held.tasks.endCount == 2)
    }
}

// MARK: - Fixtures

/// An `AppModel` with one active scope whose owner is answered with the
/// deployed engagement shapes and publishes into its own App Group suite.
@MainActor
private struct SignedInScene {
    let model: AppModel
    let owner: SessionFeatureModels
    let client: EngagementWireClient
    let log: EventLog
    let tasks: FakeBackgroundTasks
    let group: UserDefaults

    static func make() async throws -> SignedInScene {
        let suite = "cf-scene-\(UUID().uuidString)"
        let group = try #require(UserDefaults(suiteName: suite))
        let log = EventLog()
        let tasks = FakeBackgroundTasks(log: log, group: group)
        let client = EngagementWireClient(
            streak: DeployedEngagementWire.streak(current: 3, lastActiveDate: "2026-09-25")
        )
        let model = makeTestAppModel(
            session: try engagementSession(subject: "engage02-scene"),
            scopeBuilder: { SessionScope(context: $0) },
            sessionFeatureModelsBuilder: { scope, model in
                makeEngagementTestSessionFeatureModels(
                    scope: scope,
                    model: model,
                    engagementClient: client,
                    sharedState: SharedStateWriter(suiteName: suite, debounceInterval: 0),
                    backgroundTasks: tasks
                )
            }
        )
        await model.reconcileCurrentSession()
        let owner = try #require(model.activeSessionFeatureModels)
        return SignedInScene(model: model, owner: owner, client: client, log: log, tasks: tasks, group: group)
    }
}

/// A session owner whose background publish waits on the dashboard request
/// until the test releases it.
@MainActor
private struct HeldPublish {
    let owner: SessionFeatureModels
    let client: EngagementWireClient
    let log: EventLog
    let tasks: FakeBackgroundTasks
    let group: UserDefaults

    static func make() throws -> HeldPublish {
        let suite = "cf-held-\(UUID().uuidString)"
        let group = try #require(UserDefaults(suiteName: suite))
        let log = EventLog()
        let tasks = FakeBackgroundTasks(log: log, group: group)
        let client = EngagementWireClient(
            streak: DeployedEngagementWire.streak(current: 4, lastActiveDate: "2026-09-25"),
            holdsDashboard: true
        )
        let context = AccountContext(identity: try engagementIdentity("engage02-held"), config: makeTestValidatedConfig())
        let owner = makeEngagementTestSessionFeatureModels(
            scope: SessionScope(context: context),
            model: nil,
            engagementClient: client,
            sharedState: SharedStateWriter(suiteName: suite, debounceInterval: 0),
            backgroundTasks: tasks
        )
        return HeldPublish(owner: owner, client: client, log: log, tasks: tasks, group: group)
    }
}

// MARK: - Source reads (pattern: AppCompositionSeamTests)

private func appFeatureFile(_ name: String, file: StaticString = #filePath) throws -> String {
    let root = URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent() // AppFeatureTests
        .deletingLastPathComponent() // Tests
    return try String(contentsOf: root.appending(path: "../Sources/AppFeature/\(name)"), encoding: .utf8)
}

private func slice(of source: String, from start: String, to end: String) throws -> String {
    let lower = try #require(source.range(of: start), "missing \(start)")
    let upper = try #require(
        source.range(of: end, range: lower.upperBound..<source.endIndex), "missing \(end) after \(start)"
    )
    return String(source[lower.lowerBound..<upper.lowerBound])
}
