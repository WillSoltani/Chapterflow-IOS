import Foundation
import SQLite3
import SwiftData
import Testing
@testable import Persistence

// MARK: - Consented store reset (CL-063, red-team L)

/// A store a future build wrote: `PendingMutation` gained a column, so the
/// model hashes in its metadata match no version in this build's plan and
/// SwiftData refuses to open it, while every table is still readable with
/// SQLite. This is the realistic "will not open" case; a file that is not SQLite
/// at all is the other.
///
/// It is written through the LIVE models and then reshaped with SQLite: the
/// column is added and the entity's hash in `Z_METADATA` is replaced. A
/// test-only `@Model` reusing the live entity name with a different shape would
/// share SwiftData's per-name registration with every suite running in this
/// process, and once crashed an unrelated suite with `NSUnknownKeyException`
/// ("not key value coding-compliant for the key futureColumn").
private enum FutureShapeStore {
    static func reshape(_ url: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database = handle else {
            sqlite3_close(handle)
            throw ReshapeFailure(step: "open")
        }
        defer { sqlite3_close(database) }
        // The writing container's connection can still be closing (it holds the
        // WAL lock for a moment after the last reference goes): wait for it
        // rather than fail on SQLITE_BUSY.
        sqlite3_busy_timeout(database, 30_000)
        try execute(database, "ALTER TABLE ZPENDINGMUTATION ADD COLUMN ZFUTURECOLUMN VARCHAR")
        try execute(database, "UPDATE ZPENDINGMUTATION SET ZFUTURECOLUMN = 'from a later build'")

        var metadata = try readMetadata(database)
        guard var hashes = metadata["NSStoreModelVersionHashes"] as? [String: Any], hashes["PendingMutation"] != nil else {
            throw ReshapeFailure(step: "metadata has no PendingMutation hash")
        }
        hashes["PendingMutation"] = Data(repeating: 0xA5, count: 32)
        metadata["NSStoreModelVersionHashes"] = hashes
        try writeMetadata(database, metadata)
    }

    /// Runs `sql` on the closed store with SQLite: how a test damages one table
    /// of a store that stays readable. It must change at least one row.
    static func damage(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database = handle else {
            sqlite3_close(handle)
            throw ReshapeFailure(step: "open")
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 30_000)
        try execute(database, sql)
        guard sqlite3_changes(database) > 0 else { throw ReshapeFailure(step: "\(sql) changed no row") }
    }

    struct ReshapeFailure: Error {
        let step: String
    }

    private static func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw ReshapeFailure(step: "\(sql): \(String(cString: sqlite3_errmsg(database)))")
        }
    }

    private static func readMetadata(_ database: OpaquePointer) throws -> [String: Any] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT Z_PLIST FROM Z_METADATA", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw ReshapeFailure(step: "read Z_METADATA") }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else {
            throw ReshapeFailure(step: "no Z_METADATA row")
        }
        let blob = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        guard let plist = try PropertyListSerialization.propertyList(from: blob, format: nil) as? [String: Any] else {
            throw ReshapeFailure(step: "Z_PLIST is not a dictionary")
        }
        return plist
    }

    private static func writeMetadata(_ database: OpaquePointer, _ metadata: [String: Any]) throws {
        let blob = try PropertyListSerialization.data(fromPropertyList: metadata, format: .binary, options: 0)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "UPDATE Z_METADATA SET Z_PLIST = ?", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw ReshapeFailure(step: "prepare Z_METADATA update") }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let bound = blob.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), transient) }
        guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else {
            throw ReshapeFailure(step: "write Z_METADATA: \(String(cString: sqlite3_errmsg(database)))")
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
        annotations: [(String, String)] = [],
        deviceOnly: (ModelContext) throws -> Void = { _ in }
    ) throws {
        // The pool drains the container's autoreleased Core Data objects here, so
        // its connection closes before SQLite reshapes the file.
        try autoreleasepool {
            let controller = try PersistenceController.makeDefault(storage: .privateStore(url))
            let context = ModelContext(controller.container)
            for row in rows {
                context.insert(PendingMutation(
                    mutationId: row.mutationId, userId: row.userId, kindRaw: row.kindRaw, payloadJSON: row.payloadJSON,
                    createdAt: row.createdAt, attemptCount: row.attemptCount, lastError: row.lastError,
                    statusRaw: row.statusRaw
                ))
            }
            let markedAt = Date(timeIntervalSinceReferenceDate: 800_000_000)
            for id in removals {
                context.insert(CachedKeyValue(key: "account.user-1.capture.upload.removed.\(id)", value: id, updatedAt: markedAt))
            }
            context.insert(CachedKeyValue(key: "account.user-1.some.cache", value: "not user work", updatedAt: markedAt))
            for (id, state) in annotations {
                context.insert(LocalAnnotation(
                    annotationId: id, bookId: "book-1", chapterId: "chapter-1", type: "note", anchorJSON: nil,
                    colorRaw: nil, content: "a note for \(id)", snippet: nil,
                    createdAt: Date(timeIntervalSinceReferenceDate: 800_000_100), syncState: state, serverEntryId: nil
                ))
            }
            try deviceOnly(context)
            try context.save()
        }
        try FutureShapeStore.reshape(url)
    }

    /// The reshaped store really is refused by this build, and really holds the
    /// rows: the premise every test below builds on.
    @Test("a future-shape store is refused by this build's plan yet readable table by table")
    func futureShapeStoreIsRefusedButReadable() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = root.appending(path: "ChapterFlow.store")
        try Self.writeFutureStore(at: store, rows: Self.threeRows)

        #expect(throws: (any Error).self) { try PersistenceController.makeDefault(storage: .privateStore(store)) }
        #expect(StoreFileTestSupport.sqlite(store, "SELECT ZFUTURECOLUMN FROM ZPENDINGMUTATION") == Array(
            repeating: "from a later build", count: 3
        ))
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

    /// Content nothing re-fetches (Ask history, a quiz's locally saved answers,
    /// the imported-capture inbox) is counted per kind and comes back field for
    /// field; a fetched quiz cache does not. Held (quarantined) outbox rows are
    /// counted apart from the ones the reopened library sends.
    @Test("device-only content is counted and kept; held rows are counted apart from the ones that will be sent")
    func deviceOnlyContentAndHeldRowsAreCountedAndKept() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "ChapterFlow.store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let at = Date(timeIntervalSinceReferenceDate: 800_000_200)
        let captures = try #require(String(bytes: JSONEncoder().encode([
            ImportedCapture(id: "cap-a", kind: .text, text: "a passage", capturedAt: at, importedAt: at),
            ImportedCapture(id: "cap-b", kind: .link, text: "https://example.com", capturedAt: at, importedAt: at),
        ]), encoding: .utf8))
        let inboxKey = AccountScopedCache.key(userId: "user-1", name: ImportedCaptureInbox.storeKey)
        try Self.writeFutureStore(at: store, rows: Self.threeRows) { context in
            context.insert(CachedAskThread(
                threadId: "user-1:book-1", userId: "user-1", bookId: "book-1", bookTitle: "A Book",
                messagesJSON: #"[{"role":"user","text":"why?"}]"#, messageCount: 1, lastUpdatedAt: at
            ))
            context.insert(CachedQuizState(
                rowId: "user-1:book-1:1", userId: "user-1", bookId: "book-1", chapterNumber: 1,
                dataJSON: #"{"draft":true}"#, statusRaw: QuizCacheStatus.draftPendingOnline.rawValue, cachedAt: at
            ))
            context.insert(CachedQuizState(
                rowId: "user-1:book-1:2", userId: "user-1", bookId: "book-1", chapterNumber: 2,
                dataJSON: #"{"draft":false}"#, statusRaw: QuizCacheStatus.ready.rawValue, cachedAt: at
            ))
            context.insert(CachedKeyValue(key: inboxKey, value: captures, updatedAt: at))
        }
        let loader = DefaultAppPersistenceLoader(storage: .privateStore(store), downloadRoot: root.appending(path: "Downloads"))

        let salvage = try await loader.measureStoreSalvage()
        #expect(salvage.recoverableCount == 3)
        #expect(salvage.heldCount == 1, "mut-3 is quarantined: kept, never sent on its own")
        #expect(salvage.sendableCount == 2)
        #expect(salvage.askThreadCount == 1)
        #expect(salvage.quizDraftCount == 1, "a ready quiz is a fetched cache, not saved answers")
        #expect(salvage.importedCaptureCount == 2)
        _ = try await loader.resetStore(keeping: salvage)

        let context = ModelContext(try await loader.load().controller.container)
        let thread = try #require(try context.fetch(FetchDescriptor<CachedAskThread>()).first)
        #expect(thread.threadId == "user-1:book-1")
        #expect(thread.messagesJSON == #"[{"role":"user","text":"why?"}]"#)
        #expect(thread.bookTitle == "A Book")
        #expect(thread.lastUpdatedAt == at)
        let quizzes = try context.fetch(FetchDescriptor<CachedQuizState>())
        #expect(quizzes.map(\.rowId) == ["user-1:book-1:1"])
        #expect(quizzes.first?.dataJSON == #"{"draft":true}"#)
        #expect(quizzes.first?.statusRaw == QuizCacheStatus.draftPendingOnline.rawValue)
        let inbox = try context.fetch(FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == inboxKey }))
        #expect(inbox.map(\.value) == [captures])
        #expect(try context.fetch(FetchDescriptor<PendingMutation>()).map(\.statusRaw).sorted()
            == Self.threeRows.map(\.statusRaw).sorted())
    }

    /// One kind of device-only content a READABLE store cannot hand back: a row
    /// with no value in a column its model requires, an inbox record with no
    /// value, or an inbox record that reads but is not the inbox's JSON.
    enum DeviceOnlyDamage: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case askThreadWithoutMessages, quizDraftWithoutAnswers, inboxRecordWithoutValue, inboxRecordNotJSON
        var testDescription: String { rawValue }
    }

    /// `nil` is unknown, never "none" (`StoreSalvage`): the damaged kind alone is
    /// unknown, every other kind is still counted and kept, and an inbox record
    /// that reads but does not decode is still kept whole.
    @Test(
        "device-only content a readable store cannot hand back measures as unknown, and the rest is counted and kept",
        arguments: DeviceOnlyDamage.allCases
    )
    func unreadableDeviceOnlyContentMeasuresUnknown(_ damage: DeviceOnlyDamage) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "ChapterFlow.store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let at = Date(timeIntervalSinceReferenceDate: 800_000_200)
        let captures = try #require(String(bytes: JSONEncoder().encode([
            ImportedCapture(id: "cap-a", kind: .text, text: "a passage", capturedAt: at, importedAt: at),
        ]), encoding: .utf8))
        let inboxKey = AccountScopedCache.key(userId: "user-1", name: ImportedCaptureInbox.storeKey)
        let inboxValue = damage == .inboxRecordNotJSON ? "not the inbox's JSON" : captures
        try Self.writeFutureStore(at: store, rows: Self.threeRows) { context in
            context.insert(CachedAskThread(
                threadId: "user-1:book-1", userId: "user-1", bookId: "book-1", bookTitle: "A Book",
                messagesJSON: #"[{"role":"user","text":"why?"}]"#, messageCount: 1, lastUpdatedAt: at
            ))
            context.insert(CachedQuizState(
                rowId: "user-1:book-1:1", userId: "user-1", bookId: "book-1", chapterNumber: 1,
                dataJSON: #"{"draft":true}"#, statusRaw: QuizCacheStatus.draftPendingOnline.rawValue, cachedAt: at
            ))
            context.insert(CachedKeyValue(key: inboxKey, value: inboxValue, updatedAt: at))
        }
        switch damage {
        case .askThreadWithoutMessages:
            try FutureShapeStore.damage(store, "UPDATE ZCACHEDASKTHREAD SET ZMESSAGESJSON = NULL")
        case .quizDraftWithoutAnswers:
            try FutureShapeStore.damage(store, "UPDATE ZCACHEDQUIZSTATE SET ZDATAJSON = NULL")
        case .inboxRecordWithoutValue:
            try FutureShapeStore.damage(store, "UPDATE ZCACHEDKEYVALUE SET ZVALUE = NULL WHERE ZKEY = '\(inboxKey)'")
        case .inboxRecordNotJSON:
            break
        }
        let loader = DefaultAppPersistenceLoader(storage: .privateStore(store), downloadRoot: root.appending(path: "Downloads"))

        let salvage = try await loader.measureStoreSalvage()
        let inboxUnknown = damage == .inboxRecordWithoutValue || damage == .inboxRecordNotJSON
        #expect(salvage.askThreadCount == (damage == .askThreadWithoutMessages ? nil : 1))
        #expect(salvage.quizDraftCount == (damage == .quizDraftWithoutAnswers ? nil : 1))
        #expect(salvage.importedCaptureCount == (inboxUnknown ? nil : 1))
        #expect(salvage.recoverableCount == 3, "unreadable device-only content never makes the outbox unknown")

        _ = try await loader.resetStore(keeping: salvage)
        let context = ModelContext(try await loader.load().controller.container)
        #expect(try context.fetchCount(FetchDescriptor<CachedAskThread>()) == (damage == .askThreadWithoutMessages ? 0 : 1))
        #expect(try context.fetchCount(FetchDescriptor<CachedQuizState>()) == (damage == .quizDraftWithoutAnswers ? 0 : 1))
        let inbox = try context.fetch(FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == inboxKey }))
        #expect(inbox.map(\.value) == (damage == .inboxRecordWithoutValue ? [] : [inboxValue]))
        #expect(try context.fetchCount(FetchDescriptor<PendingMutation>()) == 3)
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
        #expect(salvage.askThreadCount == nil && salvage.quizDraftCount == nil && salvage.importedCaptureCount == nil)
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
