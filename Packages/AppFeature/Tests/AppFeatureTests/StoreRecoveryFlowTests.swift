import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import AppFeature

// MARK: - Consented store reset on both failure screens (CL-063, red-team L)
//
// A store "that will not open" here is a real on-disk SQLite store holding only
// the outbox table: its entity set matches no version of the frozen plan, so the
// production open refuses it, while every outbox row is still readable.

@Suite("Store recovery flow", .serialized)
@MainActor
struct StoreRecoveryFlowTests {
    private static let rowIds = ["mut-1", "mut-2", "mut-3"]

    /// Writes a store the production plan refuses, holding `ids` as outbox rows.
    private static func writeUnopenableStore(at url: URL, ids: [String], userId: String = "account-a") throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let schema = Schema([PendingMutation.self])
        let container = try ModelStoreOpener.open(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        let context = ModelContext(container)
        for id in ids {
            context.insert(try PendingMutation.make(
                mutationId: id,
                userId: userId,
                kind: .readingSession,
                payload: ReadingSessionPayload(
                    event: "heartbeat", bookId: "book-1", chapterId: "chapter-1", sessionId: id, deltaMs: 60_000
                )
            ))
        }
        try context.save()
    }

    private static func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "cf-recovery-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private static func storeBytes(_ url: URL) -> Data? {
        FileManager.default.contents(atPath: url.path)
    }

    // MARK: Bootstrap (app-level store)

    @Test("a store that will not open offers a reset that shows its count first and then reaches ready")
    func bootstrapStoreFailureOffersResetThatReachesReady() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appending(path: "ChapterFlow.store")
        try Self.writeUnopenableStore(at: storeURL, ids: Self.rowIds)
        let loader = DefaultAppPersistenceLoader.privateStoreForTesting(
            storeURL: storeURL, downloadRoot: root.appending(path: "Downloads")
        )
        let factory = RecordingGraphFactory()
        let coordinator = AppBootstrapCoordinator(
            config: Self.validConfig(),
            buildConfiguration: .debug,
            diagnostics: NoopAppConfigurationDiagnosticsRecorder(),
            persistenceLoader: loader,
            graphFactory: factory,
            protectedDataAvailability: ControlledProtectedDataAvailability(isAvailable: true),
            storeResetter: loader
        )

        coordinator.start()
        await coordinator.waitForCurrentAttempt()
        guard case .storageUnavailable(let failure) = coordinator.state else {
            Issue.record("a store that will not open must reach the storage failure screen: \(coordinator.state)")
            return
        }
        #expect(failure.category == .persistentStoreOpenOrMigration)

        // Try Again alone re-runs the same failing open and changes nothing on disk.
        let before = Self.storeBytes(storeURL)
        for _ in 0..<3 {
            coordinator.retry()
            await coordinator.waitForCurrentAttempt()
        }
        guard case .storageUnavailable = coordinator.state else {
            Issue.record("Try Again alone must never reach ready")
            return
        }
        #expect(Self.storeBytes(storeURL) == before)
        #expect(factory.attemptCount == 0)

        let flow = try #require(coordinator.storeResetFlow, "a store failure must offer the consented reset")
        await flow.begin()
        guard case .confirming(let content) = flow.step else {
            Issue.record("the reset must measure and ask before deleting: \(flow.step)")
            return
        }
        #expect(content.keeps.contains("3 unsent changes"))
        #expect(Self.storeBytes(storeURL) == before, "measuring must not touch the store")

        await flow.confirm()
        #expect(flow.restoredCount == 3)
        await coordinator.waitForCurrentAttempt()
        guard case .ready = coordinator.state else {
            Issue.record("a confirmed reset must reach ready: \(coordinator.state)")
            return
        }
        let container = try #require(factory.receivedContainer as? ModelContainer)
        let rows = try ModelContext(container)
            .fetch(FetchDescriptor<PendingMutation>(sortBy: [SortDescriptor(\.mutationId)]))
        #expect(rows.map(\.mutationId) == Self.rowIds, "the count recovered is the count shown")
        #expect(coordinator.storeResetFlow == nil)
    }

    // MARK: Account store

    @Test("an account store failure offers a reset; after it the session reopens the store and drains what was kept")
    func accountStoreFailureOffersResetThenReactivatesAndDrains() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = root.appending(path: "accounts", directoryHint: .isDirectory)
        try Self.writeUnopenableStore(at: accounts.appending(path: "ns-a/ChapterFlow.private.store"), ids: ["mut-a", "mut-b"])
        let recorder = AccountStoreOpenRecorder()
        let loader = DefaultAccountPersistenceLoader.forTesting(accountsRoot: accounts, recorder: recorder)
        let recovery = AccountStoreRecovery(
            recorder: recorder, loader: loader, protectedData: ControlledProtectedDataAvailability(isAvailable: true)
        )

        // The scope build opens the store first; it fails on the store itself.
        await #expect(throws: AccountPersistenceLoadFailure.persistentStoreOpenOrMigration) {
            try await loader.load(storageNamespace: "ns-a")
        }
        #expect(recovery.resettableNamespace == "ns-a")
        #expect(SessionScopeRecoveryContent.actions(offersReset: true) == ["Try Again", "Reset Library…", "Sign Out"])

        var retries = 0
        let flow = try #require(recovery.makeFlow { retries += 1 })
        await flow.begin()
        guard case .confirming(let content) = flow.step else {
            Issue.record("the account reset must measure and ask first: \(flow.step)")
            return
        }
        #expect(content.keeps.contains("2 unsent changes"))
        await flow.confirm()
        #expect(flow.restoredCount == 2)
        #expect(retries == 1, "after the reset the existing Try Again reconciles and reactivates the scope")

        // What the reactivated scope does: open the store, then drain.
        let resources = try await loader.load(storageNamespace: "ns-a")
        #expect(recorder.latest?.outcome == .opened)
        #expect(recovery.resettableNamespace == nil)
        let client = MockAPIClient()
        await client.setDefault(.success(Data("{}".utf8)))
        let engine = SyncEngine(apiClient: client, container: resources.controller.container)
        await engine.drainAndWait(userId: "account-a")
        let sent = await client.recordedEndpoints.filter { $0.path == "/book/me/reading-sessions" }
        #expect(sent.count == 2)
        #expect(try ModelContext(resources.controller.container).fetchCount(FetchDescriptor<PendingMutation>()) == 0)
    }

    // MARK: Never on a locked device or another failure

    @Test("a locked device, a file-store failure and an account directory failure never offer a reset")
    func protectedDataUnavailableNeverOffersReset() async throws {
        // Bootstrap: the open fails while protected data is unavailable.
        let availability = ControlledProtectedDataAvailability(isAvailable: true)
        let loader = ControlledPersistenceLoader()
        let coordinator = AppBootstrapCoordinator(
            config: Self.validConfig(),
            buildConfiguration: .debug,
            diagnostics: NoopAppConfigurationDiagnosticsRecorder(),
            persistenceLoader: loader,
            graphFactory: RecordingGraphFactory(),
            protectedDataAvailability: availability,
            storeResetter: UnreachableResetter()
        )
        coordinator.start()
        await loader.waitForCallCount(1)
        availability.setAvailable(false)
        await loader.fail(call: 1, with: AppPersistenceLoadFailure.persistentStoreOpenOrMigration)
        await coordinator.waitForCurrentAttempt()
        guard case .waitingForProtectedData = coordinator.state else {
            Issue.record("a locked device is not a damaged store: \(coordinator.state)")
            return
        }
        #expect(coordinator.storeResetFlow == nil)

        // Bootstrap: a file-store failure is not a store failure.
        let fileLoader = ControlledPersistenceLoader()
        let fileCoordinator = AppBootstrapCoordinator(
            config: Self.validConfig(),
            buildConfiguration: .debug,
            diagnostics: NoopAppConfigurationDiagnosticsRecorder(),
            persistenceLoader: fileLoader,
            graphFactory: RecordingGraphFactory(),
            protectedDataAvailability: ControlledProtectedDataAvailability(isAvailable: true),
            storeResetter: UnreachableResetter()
        )
        fileCoordinator.start()
        await fileLoader.waitForCallCount(1)
        await fileLoader.fail(call: 1, with: AppPersistenceLoadFailure.requiredFileStore)
        await fileCoordinator.waitForCurrentAttempt()
        #expect(fileCoordinator.storeResetFlow == nil)

        // Account: a store failure on a locked device, then a directory failure.
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = root.appending(path: "accounts", directoryHint: .isDirectory)
        try Self.writeUnopenableStore(at: accounts.appending(path: "ns-a/ChapterFlow.private.store"), ids: ["mut-a"])
        let recorder = AccountStoreOpenRecorder()
        let accountLoader = DefaultAccountPersistenceLoader.forTesting(accountsRoot: accounts, recorder: recorder)
        _ = try? await accountLoader.load(storageNamespace: "ns-a")
        let locked = AccountStoreRecovery(
            recorder: recorder, loader: accountLoader, protectedData: ControlledProtectedDataAvailability(isAvailable: false)
        )
        #expect(locked.resettableNamespace == nil)
        #expect(locked.makeFlow {} == nil)
        #expect(SessionScopeRecoveryContent.actions(offersReset: false) == ["Try Again", "Sign Out"])

        try FileManager.default.createDirectory(at: accounts.appending(path: "ns-b"), withIntermediateDirectories: true)
        try Data("file".utf8).write(to: accounts.appending(path: "ns-b/Downloads"))
        _ = try? await accountLoader.load(storageNamespace: "ns-b")
        let unlocked = AccountStoreRecovery(
            recorder: recorder, loader: accountLoader, protectedData: ControlledProtectedDataAvailability(isAvailable: true)
        )
        #expect(recorder.latest?.outcome == .otherFailure)
        #expect(unlocked.resettableNamespace == nil, "a file-store failure is not a damaged store")
    }

    @Test("the confirmation says plainly when nothing can be read, and never claims nothing is lost")
    func unreadableSalvageSaysSo() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appending(path: "ChapterFlow.store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not a SQLite database".utf8).write(to: storeURL)
        let loader = DefaultAppPersistenceLoader.privateStoreForTesting(
            storeURL: storeURL, downloadRoot: root.appending(path: "Downloads")
        )
        let content = StoreResetContent(salvage: try await loader.measureStoreSalvage())
        #expect(content.keeps.contains("can't read every unsent change"))
        #expect(!content.message.contains("no unsent changes"))
    }

    private static func validConfig() -> AppConfig {
        AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowTests",
            cognitoClientID: "chapterflowtestsclient12345",
            cognitoDomain: "auth.chapterflow.test"
        )
    }
}

/// A resetter that must never be reached: these paths offer no reset.
private struct UnreachableResetter: AppStoreResetting {
    func measureStoreSalvage() async throws -> StoreSalvage {
        Issue.record("measured a store on a path that offers no reset")
        throw CancellationError()
    }

    func resetStore(keeping salvage: StoreSalvage) async throws -> StoreResetOutcome {
        Issue.record("reset a store on a path that offers no reset")
        throw CancellationError()
    }
}
