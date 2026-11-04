#if canImport(AppKit)
import AppKit
#endif
import CoreKit
import Foundation
import Networking
import Persistence
import SQLite3
import SwiftData
import SwiftUI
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

    /// Writes a store the production plan refuses, holding `ids` as outbox rows
    /// (and `heldIds` as quarantined ones). With `deviceOnly`, it also holds one
    /// Ask thread and one quiz with locally saved answers.
    private static func writeUnopenableStore(
        at url: URL,
        ids: [String],
        heldIds: [String] = [],
        userId: String = "account-a",
        deviceOnly: Bool = false,
        inboxValue: String? = nil
    ) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var models: [any PersistentModel.Type] = deviceOnly
            ? [PendingMutation.self, CachedAskThread.self, CachedQuizState.self] : [PendingMutation.self]
        if inboxValue != nil { models.append(CachedKeyValue.self) }
        let schema = Schema(models)
        let container = try ModelStoreOpener.open(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        let context = ModelContext(container)
        for id in ids + heldIds {
            let row = try PendingMutation.make(
                mutationId: id,
                userId: userId,
                kind: .readingSession,
                payload: ReadingSessionPayload(
                    event: "heartbeat", bookId: "book-1", chapterId: "chapter-1", sessionId: id, deltaMs: 60_000
                )
            )
            if heldIds.contains(id) {
                row.statusRaw = MutationStatus.quarantined.rawValue
                row.lastError = "sync.quarantine.terminal_retry_exhausted"
            }
            context.insert(row)
        }
        if deviceOnly {
            context.insert(CachedAskThread(
                threadId: "\(userId):book-1", userId: userId, bookId: "book-1", messagesJSON: #"[{"text":"why?"}]"#, messageCount: 1
            ))
            context.insert(CachedQuizState(
                rowId: "\(userId):book-1:1", userId: userId, bookId: "book-1", chapterNumber: 1,
                dataJSON: #"{"draft":true}"#, statusRaw: QuizCacheStatus.draftPendingOnline.rawValue
            ))
        }
        if let inboxValue {
            context.insert(CachedKeyValue(
                key: AccountScopedCache.key(userId: userId, name: ImportedCaptureInbox.storeKey), value: inboxValue
            ))
        }
        try context.save()
    }

    /// Runs `sql` on the closed store with SQLite, damaging one table of a store
    /// that stays readable. It must change at least one row.
    private static func damage(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database = handle else {
            throw DamageFailure(sql: sql)
        }
        sqlite3_busy_timeout(database, 30_000)
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, sqlite3_changes(database) > 0 else {
            throw DamageFailure(sql: sql)
        }
    }

    private struct DamageFailure: Error {
        let sql: String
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
        #expect(SessionScopeRecoveryContent.actions(offersReset: true).map(\.title) == ["Try Again", "Reset Library…", "Sign Out"])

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
        #expect(SessionScopeRecoveryContent.actions(offersReset: false).map(\.title) == ["Try Again", "Sign Out"])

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
        #expect(content.deviceOnly == [Self.deviceOnlyMayBeLost])
    }

    private static let deviceOnlyMayBeLost =
        "Some Ask conversations, saved quiz answers or imported captures can't be read and may be lost."

    /// One kind of device-only content a READABLE store cannot hand back.
    enum DeviceOnlyDamage: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case askThreadWithoutMessages, quizDraftWithoutAnswers, inboxRecordNotJSON
        var testDescription: String { rawValue }
    }

    /// Unknown is never "none": a kind the measurement could not read is named as
    /// possibly lost, the kinds it could read are still named as kept, and the
    /// outbox count stays known.
    @Test(
        "the confirmation says device-only content it cannot read may be lost, and still names what it keeps",
        arguments: DeviceOnlyDamage.allCases
    )
    func confirmationSaysUnreadableDeviceOnlyContentMayBeLost(_ damage: DeviceOnlyDamage) async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appending(path: "ChapterFlow.store")
        let at = Date(timeIntervalSinceReferenceDate: 800_000_200)
        let captures = try #require(String(bytes: JSONEncoder().encode([
            ImportedCapture(id: "cap-a", kind: .text, text: "a passage", capturedAt: at, importedAt: at),
        ]), encoding: .utf8))
        try autoreleasepool {
            try Self.writeUnopenableStore(
                at: storeURL, ids: ["mut-1", "mut-2"], deviceOnly: true,
                inboxValue: damage == .inboxRecordNotJSON ? "not the inbox's JSON" : captures
            )
        }
        switch damage {
        case .askThreadWithoutMessages: try Self.damage(storeURL, "UPDATE ZCACHEDASKTHREAD SET ZMESSAGESJSON = NULL")
        case .quizDraftWithoutAnswers: try Self.damage(storeURL, "UPDATE ZCACHEDQUIZSTATE SET ZDATAJSON = NULL")
        case .inboxRecordNotJSON: break
        }
        let loader = DefaultAppPersistenceLoader.privateStoreForTesting(
            storeURL: storeURL, downloadRoot: root.appending(path: "Downloads")
        )

        let content = StoreResetContent(salvage: try await loader.measureStoreSalvage())
        #expect(content.keeps.contains("2 unsent changes will be kept and sent"))
        #expect(content.deviceOnly.last == Self.deviceOnlyMayBeLost)
        #expect(content.message.contains(Self.deviceOnlyMayBeLost))
        #expect(content.deviceOnly.contains { $0.contains("1 Ask conversation will be kept") } == (damage != .askThreadWithoutMessages))
        #expect(content.deviceOnly.contains { $0.contains("1 unsubmitted quiz will be kept") } == (damage != .quizDraftWithoutAnswers))
        #expect(content.deviceOnly.contains { $0.contains("1 imported capture will be kept") } == (damage != .inboxRecordNotJSON))
    }

    /// What the confirmation names: the unsent changes it will send, the held
    /// ones it keeps as they are, and device-only content nothing re-fetches.
    /// It never claims that everything else comes back. After the reset the
    /// device-only rows are in the reopened store.
    @Test("the confirmation names held changes, Ask history and quiz answers it keeps, and never claims the rest is fetched again")
    func confirmationNamesDeviceOnlyContentAndHeldChanges() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appending(path: "ChapterFlow.store")
        try Self.writeUnopenableStore(at: storeURL, ids: ["mut-1", "mut-2"], heldIds: ["mut-held"], deviceOnly: true)
        let loader = DefaultAppPersistenceLoader.privateStoreForTesting(
            storeURL: storeURL, downloadRoot: root.appending(path: "Downloads")
        )
        var reopened = 0
        let flow = try #require(StoreResetFlow.appStore(loader, protectedDataAvailable: true) { reopened += 1 })

        await flow.begin()
        guard case .confirming(let content) = flow.step else {
            Issue.record("the reset must measure and ask first: \(flow.step)")
            return
        }
        #expect(content.keeps.contains("2 unsent changes will be kept and sent"))
        #expect(content.held?.contains("1 held change will be kept") == true, "a held row is never counted as sent")
        #expect(content.deviceOnly.contains { $0.contains("1 Ask conversation will be kept") })
        #expect(content.deviceOnly.contains { $0.contains("1 unsubmitted quiz will be kept") })
        #expect(!content.message.localizedCaseInsensitiveContains("fetched again"))
        #expect(!content.message.contains(Self.deviceOnlyMayBeLost), "everything here was read")
        #expect(content.discards.contains("anything else kept only on this device is lost"))

        await flow.confirm()
        #expect(reopened == 1)
        let context = ModelContext(try await loader.load().controller.container)
        #expect(try context.fetch(FetchDescriptor<CachedAskThread>()).map(\.threadId) == ["account-a:book-1"])
        #expect(try context.fetch(FetchDescriptor<CachedQuizState>()).map(\.statusRaw) == [QuizCacheStatus.draftPendingOnline.rawValue])
        #expect(try context.fetchCount(FetchDescriptor<PendingMutation>()) == 3)
    }

    // MARK: The controls are laid out, not only offered

    #if canImport(AppKit)
    @Test("the account failure screen lays out the reset control for a damaged store, and not otherwise")
    func accountFailureScreenLaysOutTheResetControl() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = root.appending(path: "accounts", directoryHint: .isDirectory)
        try Self.writeUnopenableStore(at: accounts.appending(path: "ns-a/ChapterFlow.private.store"), ids: ["mut-a"])
        let recorder = AccountStoreOpenRecorder()
        let loader = DefaultAccountPersistenceLoader.forTesting(accountsRoot: accounts, recorder: recorder)
        _ = try? await loader.load(storageNamespace: "ns-a")
        let damaged = AccountStoreRecovery(
            recorder: recorder, loader: loader, protectedData: ControlledProtectedDataAvailability(isAvailable: true)
        )
        let locked = AccountStoreRecovery(
            recorder: recorder, loader: loader, protectedData: ControlledProtectedDataAvailability(isAvailable: false)
        )
        let screen = SessionScopeRecoveryView(onRetry: {}, onSignOut: {})

        #expect(try await Self.laysOutReset(screen.environment(\.accountStoreRecovery, damaged)))
        #expect(try await !Self.laysOutReset(screen.environment(\.accountStoreRecovery, locked)), "locked is not corrupt")
        #expect(try await !Self.laysOutReset(screen), "no account seam, no reset")
    }

    @Test("the bootstrap storage screen lays out the reset control the coordinator offers, and not otherwise")
    func bootstrapFailureScreenLaysOutTheResetControl() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appending(path: "ChapterFlow.store")
        try Self.writeUnopenableStore(at: storeURL, ids: Self.rowIds)
        let loader = DefaultAppPersistenceLoader.privateStoreForTesting(
            storeURL: storeURL, downloadRoot: root.appending(path: "Downloads")
        )
        let coordinator = AppBootstrapCoordinator(
            config: Self.validConfig(),
            buildConfiguration: .debug,
            diagnostics: NoopAppConfigurationDiagnosticsRecorder(),
            persistenceLoader: loader,
            graphFactory: RecordingGraphFactory(),
            protectedDataAvailability: ControlledProtectedDataAvailability(isAvailable: true),
            storeResetter: loader
        )
        coordinator.start()
        await coordinator.waitForCurrentAttempt()
        #expect(coordinator.storeResetFlow != nil)

        // The production root view, in its storage-failure branch.
        #expect(try await Self.laysOutReset(ConfiguredAppRootView(bootstrap: coordinator)))
        #expect(try await !Self.laysOutReset(
            BootstrapFailureView(kind: .storage, supportCode: "CF-BOOT-STORAGE-STORE-001", onRetry: {})
        ))
    }

    /// Lays `view` out in a window and reports whether a `StoreResetControls`
    /// was laid out (its ``StoreResetOfferedKey``). `onAppear` runs here, as it
    /// does on a device; an image render would not run it.
    private static func laysOutReset(_ view: some View) async throws -> Bool {
        _ = NSApplication.shared
        let seen = ResetOfferProbe()
        let host = NSHostingView(rootView: view.onPreferenceChange(StoreResetOfferedKey.self) { offered in
            MainActor.assumeIsolated { seen.offered = offered }
        })
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 390, height: 844), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        // Up to 1 s for the control to appear, then a few more passes so a
        // `false` is a settled layout, not one that has not happened yet.
        for _ in 0..<100 where !seen.offered {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        return seen.offered
    }
    #endif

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

/// What the hosted view last reported through ``StoreResetOfferedKey``.
@MainActor
private final class ResetOfferProbe {
    var offered = false
}
