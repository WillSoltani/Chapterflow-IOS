import Foundation
import SwiftData
import Testing
@testable import Persistence

// MARK: - Consented store reset (CL-063, red-team L)

/// A store a future build wrote: `PendingMutation` gained a column, so its
/// entity hash matches no version in this build's plan and SwiftData refuses to
/// open it, while every table is still readable with SQLite. This is the
/// realistic "will not open" case; a file that is not SQLite at all is the other.
private enum FutureShapeSchema {
    static var models: [any PersistentModel.Type] { [PendingMutation.self, CachedKeyValue.self, LocalAnnotation.self] }

    @Model
    final class PendingMutation {
        @Attribute(.unique) var mutationId: String
        var userId: String
        var kindRaw: String
        var payloadJSON: String
        var createdAt: Date
        var attemptCount: Int
        var lastError: String?
        var statusRaw: String
        var futureColumn: String?

        init(_ row: StoreResetTests.Row) {
            mutationId = row.mutationId
            userId = row.userId
            kindRaw = row.kindRaw
            payloadJSON = row.payloadJSON
            createdAt = row.createdAt
            attemptCount = row.attemptCount
            lastError = row.lastError
            statusRaw = row.statusRaw
            futureColumn = "from a later build"
        }
    }

    @Model
    final class CachedKeyValue {
        @Attribute(.unique) var key: String
        var value: String
        var updatedAt: Date

        init(key: String, value: String) {
            self.key = key
            self.value = value
            self.updatedAt = Date(timeIntervalSinceReferenceDate: 800_000_000)
        }
    }

    @Model
    final class LocalAnnotation {
        @Attribute(.unique) var annotationId: String
        var bookId: String
        var chapterId: String
        var type: String
        var anchorJSON: String?
        var colorRaw: String?
        var content: String?
        var snippet: String?
        var createdAt: Date
        var syncState: String
        var serverEntryId: String?

        init(id: String, syncState: String) {
            annotationId = id
            bookId = "book-1"
            chapterId = "chapter-1"
            type = "note"
            anchorJSON = nil
            colorRaw = nil
            content = "a note for \(id)"
            snippet = nil
            createdAt = Date(timeIntervalSinceReferenceDate: 800_000_100)
            self.syncState = syncState
            serverEntryId = nil
        }
    }
}

@Suite("Consented store reset", .serialized)
struct StoreResetTests {
    struct Row: Equatable {
        let mutationId: String
        let userId: String
        let kindRaw: String
        let payloadJSON: String
        let createdAt: Date
        let attemptCount: Int
        let lastError: String?
        let statusRaw: String

        init(_ id: String, attempts: Int = 0, lastError: String? = nil, status: MutationStatus = .pending) {
            mutationId = id
            userId = "user-1"
            kindRaw = MutationKind.readingSession.rawValue
            payloadJSON = #"{"bookId":"book-1","deltaMs":120000,"sessionId":"\#(id)"}"#
            createdAt = Date(timeIntervalSinceReferenceDate: 810_000_000.5 + Double(attempts))
            attemptCount = attempts
            self.lastError = lastError
            statusRaw = status.rawValue
        }

        init(_ live: PendingMutation) {
            mutationId = live.mutationId
            userId = live.userId
            kindRaw = live.kindRaw
            payloadJSON = live.payloadJSON
            createdAt = live.createdAt
            attemptCount = live.attemptCount
            lastError = live.lastError
            statusRaw = live.statusRaw
        }
    }

    static let threeRows = [
        Row("mut-1"),
        Row("mut-2", attempts: 3, lastError: "sync.failure.server", status: .failed),
        Row("mut-3", attempts: 8, lastError: "sync.quarantine.terminal_retry_exhausted", status: .quarantined),
    ]

    /// Writes a future-shape store holding `rows` (plus optional removal markers
    /// and annotations) and closes it.
    static func writeFutureStore(
        at url: URL,
        rows: [Row],
        removals: [String] = [],
        annotations: [(String, String)] = []
    ) throws {
        let schema = Schema(FutureShapeSchema.models)
        let container = try ModelStoreOpener.open(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        let context = ModelContext(container)
        for row in rows { context.insert(FutureShapeSchema.PendingMutation(row)) }
        for id in removals {
            context.insert(FutureShapeSchema.CachedKeyValue(key: "account.user-1.capture.upload.removed.\(id)", value: id))
        }
        context.insert(FutureShapeSchema.CachedKeyValue(key: "account.user-1.some.cache", value: "not user work"))
        for (id, state) in annotations { context.insert(FutureShapeSchema.LocalAnnotation(id: id, syncState: state)) }
        try context.save()
    }

    // MARK: Invariant 23

    @Test("an automatic open, a retry and a measurement never touch the store's files")
    func automaticOpenAndRetryNeverTouchTheFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let appStore = root.appending(path: "ChapterFlow.store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.writeFutureStore(at: appStore, rows: Self.threeRows)
        let accountStore = root.appending(path: "accounts/ns-a/ChapterFlow.private.store")
        try FileManager.default.createDirectory(at: accountStore.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.writeFutureStore(at: accountStore, rows: Self.threeRows)
        let appBefore = StoreFileTestSupport.bytes(of: appStore)
        let accountBefore = StoreFileTestSupport.bytes(of: accountStore)
        #expect(appBefore[""]??.isEmpty == false)

        let appLoader = DefaultAppPersistenceLoader(storage: .privateStore(appStore), downloadRoot: root.appending(path: "Downloads"))
        let accountLoader = DefaultAccountPersistenceLoader(accountsRoot: root.appending(path: "accounts"))
        for _ in 0..<3 {
            await #expect(throws: AppPersistenceLoadFailure.persistentStoreOpenOrMigration) { try await appLoader.load() }
            await #expect(throws: AccountPersistenceLoadFailure.persistentStoreOpenOrMigration) {
                try await accountLoader.load(storageNamespace: "ns-a")
            }
        }
        _ = try await appLoader.measureStoreSalvage()
        _ = try await accountLoader.measureStoreSalvage(storageNamespace: "ns-a")

        // The database and its write-ahead log are byte-identical. The `-shm`
        // file is SQLite's shared-memory WAL index: every connection, including
        // a refused open, rewrites its header, and SQLite documents that it holds
        // no persistent content. It must still exist (nothing deleted it).
        for (store, before) in [(appStore, appBefore), (accountStore, accountBefore)] {
            let after = StoreFileTestSupport.bytes(of: store)
            #expect(after[""] == before[""], "the database file changed")
            #expect(after["-wal"] == before["-wal"], "the write-ahead log changed")
            #expect((after["-shm"] ?? nil) != nil, "the -shm file was removed")
        }
    }

    // MARK: Invariants 25-26

    @Test("the reset keeps exactly the unsent rows it counted before deleting, field for field")
    func consentedResetSalvagesTheCountItShowedBeforeDeleting() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "ChapterFlow.store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.writeFutureStore(at: store, rows: Self.threeRows)
        let loader = DefaultAppPersistenceLoader(storage: .privateStore(store), downloadRoot: root.appending(path: "Downloads"))

        let salvage = try await loader.measureStoreSalvage()
        #expect(salvage.recoverableCount == 3)
        #expect(salvage.unrecoverableLegacyCount == 0)

        let outcome = try await loader.resetStore(keeping: salvage)
        #expect(outcome.restoredCount == 3)

        let resources = try await loader.load()
        let restored = try ModelContext(resources.controller.container)
            .fetch(FetchDescriptor<PendingMutation>(sortBy: [SortDescriptor(\.mutationId)]))
        #expect(restored.map(Row.init) == Self.threeRows)
        #expect(try ModelContext(resources.controller.container).fetchCount(FetchDescriptor<CachedKeyValue>()) == 0)
    }

    @Test("deferred capture removals are counted and kept; unsent annotations travel with them; synced ones do not")
    func removalsAndUnsentAnnotationsAreKept() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "ChapterFlow.store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.writeFutureStore(
            at: store,
            rows: [Row("mut-1")],
            removals: ["cap-1", "cap-2"],
            annotations: [("ann-pending", "pending"), ("ann-delete", "pendingDelete"), ("ann-synced", "synced")]
        )
        let loader = DefaultAppPersistenceLoader(storage: .privateStore(store), downloadRoot: root.appending(path: "Downloads"))

        let salvage = try await loader.measureStoreSalvage()
        #expect(salvage.recoverableCount == 3)
        #expect(try await loader.resetStore(keeping: salvage).restoredCount == 3)

        let context = ModelContext(try await loader.load().controller.container)
        #expect(try context.fetch(FetchDescriptor<CachedKeyValue>(sortBy: [SortDescriptor(\.key)])).map(\.value) == ["cap-1", "cap-2"])
        let annotations = try context.fetch(FetchDescriptor<LocalAnnotation>(sortBy: [SortDescriptor(\.annotationId)]))
        #expect(annotations.map(\.annotationId) == ["ann-delete", "ann-pending"])
        #expect(annotations.first?.content == "a note for ann-delete")
    }

    @Test("a file that is not a database measures as unknown, and the reset still reaches a working store")
    func unreadableStoreMeasuresUnknown() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "ChapterFlow.store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not a SQLite database".utf8).write(to: store)
        let loader = DefaultAppPersistenceLoader(storage: .privateStore(store), downloadRoot: root.appending(path: "Downloads"))

        let salvage = try await loader.measureStoreSalvage()
        #expect(salvage.recoverableCount == nil, "unknown, never zero")
        #expect(salvage.unrecoverableLegacyCount == nil)
        #expect(try await loader.resetStore(keeping: salvage).restoredCount == 0)
        let context = ModelContext(try await loader.load().controller.container)
        context.insert(CachedKeyValue(key: "after", value: "reset"))
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<PendingMutation>()) == 0)
    }

    // MARK: Invariant 27

    @Test("an account reset touches only that namespace's store: not its Downloads, another account or the app store")
    func accountResetIsScopedToItsNamespace() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = root.appending(path: "accounts")
        let storeA = accounts.appending(path: "ns-a/ChapterFlow.private.store")
        let storeB = accounts.appending(path: "ns-b/ChapterFlow.private.store")
        let appStore = root.appending(path: "ChapterFlow.store")
        let downloadA = accounts.appending(path: "ns-a/Downloads/audio_seg-1")
        for url in [storeA, storeB, downloadA] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Self.writeFutureStore(at: storeA, rows: [Row("mut-a")])
        try Self.writeFutureStore(at: storeB, rows: [Row("mut-b")])
        try Self.writeFutureStore(at: appStore, rows: [Row("mut-app")])
        try Data("audio".utf8).write(to: downloadA)
        let otherBytes = [StoreFileTestSupport.bytes(of: storeB), StoreFileTestSupport.bytes(of: appStore)]

        let loader = DefaultAccountPersistenceLoader(accountsRoot: accounts)
        let salvage = try await loader.measureStoreSalvage(storageNamespace: "ns-a")
        #expect(try await loader.resetStore(storageNamespace: "ns-a", keeping: salvage).restoredCount == 1)

        #expect([StoreFileTestSupport.bytes(of: storeB), StoreFileTestSupport.bytes(of: appStore)] == otherBytes)
        #expect(FileManager.default.contents(atPath: downloadA.path) == Data("audio".utf8))
        let reopened = try await loader.load(storageNamespace: "ns-a")
        #expect(try ModelContext(reopened.controller.container).fetch(FetchDescriptor<PendingMutation>()).map(\.mutationId) == ["mut-a"])
        await #expect(throws: StoreResetFailure.notResettable) {
            try await loader.resetStore(storageNamespace: "../ns-b", keeping: salvage)
        }
    }

    @Test("the account loader records a store failure apart from every other failure")
    func recorderSeparatesStoreFailures() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = root.appending(path: "accounts")
        let recorder = AccountStoreOpenRecorder()
        let loader = DefaultAccountPersistenceLoader(accountsRoot: accounts, recorder: recorder)

        _ = try await loader.load(storageNamespace: "ns-ok")
        #expect(recorder.latest == AccountStoreOpenRecorder.Latest(storageNamespace: "ns-ok", outcome: .opened))

        let damaged = accounts.appending(path: "ns-bad/ChapterFlow.private.store")
        try FileManager.default.createDirectory(at: damaged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a SQLite database".utf8).write(to: damaged)
        _ = try? await loader.load(storageNamespace: "ns-bad")
        #expect(recorder.latest == AccountStoreOpenRecorder.Latest(storageNamespace: "ns-bad", outcome: .storeOpenOrMigrationFailed))

        // A Downloads path that is a file: the file store fails, the store does not.
        let blocked = accounts.appending(path: "ns-files/Downloads")
        try FileManager.default.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("file".utf8).write(to: blocked)
        _ = try? await loader.load(storageNamespace: "ns-files")
        #expect(recorder.latest == AccountStoreOpenRecorder.Latest(storageNamespace: "ns-files", outcome: .otherFailure))
    }
}
