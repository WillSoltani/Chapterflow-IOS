import Foundation
import os
import SQLite3
import SwiftData

// MARK: - What a consented reset can keep

/// What a reset of one damaged store can keep, measured before anything is
/// deleted (CL-063, D2-CORRUPTION-POLICY `READ_ONLY_DEGRADE_CONSENTED_RESET`).
///
/// The measurement reads a throwaway COPY of the store's files with SQLite
/// directly: the original files are never opened, so measuring cannot rewrite
/// them, and a store SwiftData refuses (an unmigratable shape, a missing model
/// version) can still be read table by table.
///
/// Units of unsent user work it carries over:
/// - every outbox row (`PendingMutation`): id, account, kind, payload, created
///   date, attempt count, last error and status, byte for byte;
/// - every deferred capture removal (the `capture.upload.removed.<id>` record
///   `CaptureAccountSync` keeps while a DELETE waits for its create).
/// Carried with them, uncounted: the local copy of each annotation that has not
/// reached the server (its journal row is the unit counted above).
/// Not carried: rows of the legacy pre-journal upload tables
/// (`PendingAnnotationUpload`, `PendingReviewGrade`, `PendingCommitmentUpload`,
/// `PendingScenarioUpload`), which nothing writes any more; they are counted in
/// ``unrecoverableLegacyCount`` so the screen can say they will be lost.
public struct StoreSalvage: Sendable, Equatable {
    struct Mutation: Sendable, Equatable {
        let mutationId: String
        let userId: String
        let kindRaw: String
        let payloadJSON: String
        let createdAt: Date
        let attemptCount: Int
        let lastError: String?
        let statusRaw: String
    }

    struct Annotation: Sendable, Equatable {
        let annotationId: String
        let bookId: String
        let chapterId: String
        let type: String
        let anchorJSON: String?
        let colorRaw: String?
        let content: String?
        let snippet: String?
        let createdAt: Date
        let syncState: String
        let serverEntryId: String?
    }

    struct KeyValue: Sendable, Equatable {
        let key: String
        let value: String
        let updatedAt: Date
    }

    /// The outbox rows read, or `nil` when the outbox table could not be read.
    let mutations: [Mutation]?
    /// The deferred capture removals read, or `nil` when they could not be read.
    let removals: [KeyValue]?
    let annotations: [Annotation]

    /// Legacy queued rows a reset discards, or `nil` when they could not be counted.
    public let unrecoverableLegacyCount: Int?

    /// How many units of unsent work the reset keeps, or `nil` when part of the
    /// store's unsent work could not be read. `nil` is unknown, never "none":
    /// the screen then says that unsent changes may be lost. The reset still
    /// keeps every row it could read (``StoreResetOutcome/restoredCount``).
    public var recoverableCount: Int? {
        guard let mutations, let removals else { return nil }
        return mutations.count + removals.count
    }

    /// The rows a reset writes back: everything that could be read.
    var readableCount: Int { (mutations?.count ?? 0) + (removals?.count ?? 0) }

    /// Nothing could be read (no file, or not a readable SQLite database).
    static let unreadable = StoreSalvage(mutations: nil, removals: nil, annotations: [], unrecoverableLegacyCount: nil)
}

/// The result of a confirmed reset.
public struct StoreResetOutcome: Sendable, Equatable {
    /// Units of unsent work written back into the rebuilt store: the measured
    /// ``StoreSalvage/recoverableCount`` when that was known, and every row that
    /// could be read when it was not.
    public let restoredCount: Int

    public init(restoredCount: Int) {
        self.restoredCount = restoredCount
    }
}

/// Why a confirmed reset did not finish.
public enum StoreResetFailure: Error, Equatable, Sendable {
    /// The store location is not one this API may reset.
    case notResettable
    /// The store's files could not all be removed.
    case removal
    /// The rebuilt store could not be opened, or the salvage not written to it.
    /// The salvage is still held by the caller; resetting again with it is safe.
    case rebuild
}

// MARK: - StoreRecoveryManager

/// The consented, outbox-salvaging store reset. Ships in Release.
///
/// Nothing here runs on its own. An automatic open, a retry or a relaunch never
/// deletes, moves or rewrites a store file (`StoreResetTests` checks the bytes):
/// the bootstrap and account loaders only report a failure, and a reset happens
/// only after the person confirmed it on the screen that showed them
/// ``StoreSalvage`` first.
///
/// Callers never pass a URL: ``DefaultAppPersistenceLoader`` resets only the App
/// Group `ChapterFlow.store` (the guest cache), and ``DefaultAccountPersistenceLoader``
/// only `accounts/<namespace>/ChapterFlow.private.store` under its own root.
/// Neither can reach the other's store or `AppGroupSnapshot.store`.
///
/// Logs carry fixed event names and counts only: no path, account or payload (OD-15).
enum StoreRecoveryManager {
    private static let logger = Logger(subsystem: "com.chapterflow.ios", category: "StoreRecovery")
    static let storeFileSuffixes = ["", "-wal", "-shm"]

    // MARK: Locations

    /// The App Group store, `<App Group>/ChapterFlow.store`: the guest cache the
    /// app-level reset may rebuild. Account stores are never under it.
    static func appGroupStoreURL() throws -> URL {
        guard let directory = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppGroup.identifier) else {
            throw StoreResetFailure.notResettable
        }
        return directory.appending(path: "ChapterFlow.store")
    }

    // MARK: Measure

    /// Reads what a reset of the store at `url` could keep, from a copy.
    static func measureSalvage(storeURL url: URL) -> StoreSalvage {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            logger.info("store.salvage.measured unreadable")
            return .unreadable
        }
        let scratch = fileManager.temporaryDirectory
            .appending(path: "cf-salvage-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: scratch) }
        let copy = scratch.appending(path: url.lastPathComponent)
        do {
            try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
            for suffix in storeFileSuffixes where fileManager.fileExists(atPath: url.path + suffix) {
                try fileManager.copyItem(atPath: url.path + suffix, toPath: copy.path + suffix)
            }
        } catch {
            logger.info("store.salvage.measured unreadable")
            return .unreadable
        }
        let salvage = SalvageReader(url: copy).read()
        logger.info(
            "store.salvage.measured recoverable=\(salvage.recoverableCount ?? -1, privacy: .public) legacy=\(salvage.unrecoverableLegacyCount ?? -1, privacy: .public)"
        )
        return salvage
    }

    // MARK: Reset

    /// Removes the store's three files, opens a fresh store through the
    /// production path, and writes `salvage` back into it.
    static func reset(storeURL url: URL, keeping salvage: StoreSalvage) throws -> StoreResetOutcome {
        let fileManager = FileManager.default
        for suffix in storeFileSuffixes where fileManager.fileExists(atPath: url.path + suffix) {
            do {
                try fileManager.removeItem(atPath: url.path + suffix)
            } catch {
                logger.error("store.reset.failed removal")
                throw StoreResetFailure.removal
            }
        }
        do {
            let controller = try PersistenceController.makeDefault(storage: .privateStore(url))
            let context = ModelContext(controller.container)
            for mutation in salvage.mutations ?? [] {
                context.insert(PendingMutation(
                    mutationId: mutation.mutationId,
                    userId: mutation.userId,
                    kindRaw: mutation.kindRaw,
                    payloadJSON: mutation.payloadJSON,
                    createdAt: mutation.createdAt,
                    attemptCount: mutation.attemptCount,
                    lastError: mutation.lastError,
                    statusRaw: mutation.statusRaw
                ))
            }
            for removal in salvage.removals ?? [] {
                context.insert(CachedKeyValue(key: removal.key, value: removal.value, updatedAt: removal.updatedAt))
            }
            for row in salvage.annotations {
                context.insert(LocalAnnotation(
                    annotationId: row.annotationId,
                    bookId: row.bookId,
                    chapterId: row.chapterId,
                    type: row.type,
                    anchorJSON: row.anchorJSON,
                    colorRaw: row.colorRaw,
                    content: row.content,
                    snippet: row.snippet,
                    createdAt: row.createdAt,
                    syncState: row.syncState,
                    serverEntryId: row.serverEntryId
                ))
            }
            if context.hasChanges { try context.save() }
        } catch {
            logger.error("store.reset.failed rebuild")
            throw StoreResetFailure.rebuild
        }
        let restored = salvage.readableCount
        logger.info("store.reset.completed restored=\(restored, privacy: .public)")
        return StoreResetOutcome(restoredCount: restored)
    }
}

// MARK: - SQLite reader

/// Reads the salvage tables of a Core Data SQLite file. Core Data names an
/// entity's table `Z<ENTITY>` and an attribute's column `Z<ATTRIBUTE>`, upper-
/// cased; dates are seconds since the 2001 reference date. `StoreResetTests`
/// writes real stores through SwiftData and reads them back with this reader, so
/// a naming change in a future SDK fails there rather than in a reset.
private struct SalvageReader {
    let url: URL

    func read() -> StoreSalvage {
        var handle: OpaquePointer?
        // Read-write on the throwaway copy so SQLite may replay its WAL.
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database = handle else {
            sqlite3_close(handle)
            return .unreadable
        }
        defer { sqlite3_close(database) }
        // A readable database without a table holds none of its rows; a
        // database whose schema cannot be read at all is unknown.
        guard let tables = try? rows(in: database, "SELECT name FROM sqlite_master WHERE type = 'table'", { try $0.text(0) })
        else { return .unreadable }
        let present = Set(tables)
        let mutations = !present.contains("ZPENDINGMUTATION") ? [] : try? rows(
            in: database,
            "SELECT ZMUTATIONID, ZUSERID, ZKINDRAW, ZPAYLOADJSON, ZCREATEDAT, ZATTEMPTCOUNT, ZLASTERROR, ZSTATUSRAW FROM ZPENDINGMUTATION"
        ) { row in
            StoreSalvage.Mutation(
                mutationId: try row.text(0), userId: try row.text(1), kindRaw: try row.text(2),
                payloadJSON: try row.text(3), createdAt: try row.date(4), attemptCount: try row.int(5),
                lastError: row.optionalText(6), statusRaw: try row.text(7)
            )
        }
        let removals = !present.contains("ZCACHEDKEYVALUE") ? [] : try? rows(
            in: database,
            "SELECT ZKEY, ZVALUE, ZUPDATEDAT FROM ZCACHEDKEYVALUE WHERE ZKEY LIKE '%.capture.upload.removed.%'"
        ) { row in
            StoreSalvage.KeyValue(key: try row.text(0), value: try row.text(1), updatedAt: try row.date(2))
        }
        let annotations = !present.contains("ZLOCALANNOTATION") ? [] : (try? rows(
            in: database,
            """
            SELECT ZANNOTATIONID, ZBOOKID, ZCHAPTERID, ZTYPE, ZANCHORJSON, ZCOLORRAW, ZCONTENT, ZSNIPPET, \
            ZCREATEDAT, ZSYNCSTATE, ZSERVERENTRYID FROM ZLOCALANNOTATION WHERE ZSYNCSTATE != 'synced'
            """
        ) { row in
            StoreSalvage.Annotation(
                annotationId: try row.text(0), bookId: try row.text(1), chapterId: try row.text(2),
                type: try row.text(3), anchorJSON: row.optionalText(4), colorRaw: row.optionalText(5),
                content: row.optionalText(6), snippet: row.optionalText(7), createdAt: try row.date(8),
                syncState: try row.text(9), serverEntryId: row.optionalText(10)
            )
        }) ?? []
        return StoreSalvage(
            mutations: mutations,
            removals: removals,
            annotations: annotations,
            unrecoverableLegacyCount: legacyCount(in: database, present: present)
        )
    }

    /// Rows of the legacy upload tables. A table that does not exist holds none.
    private func legacyCount(in database: OpaquePointer, present: Set<String>) -> Int? {
        var total = 0
        for table in ["ZPENDINGANNOTATIONUPLOAD", "ZPENDINGREVIEWGRADE", "ZPENDINGCOMMITMENTUPLOAD", "ZPENDINGSCENARIOUPLOAD"]
        where present.contains(table) {
            guard let count = try? rows(in: database, "SELECT COUNT(*) FROM \(table)") { try $0.int(0) }.first else {
                return nil
            }
            total += count
        }
        return total
    }

    private struct UnreadableRow: Error {}

    private struct Row {
        let statement: OpaquePointer

        func text(_ column: Int32) throws -> String {
            guard let value = optionalText(column) else { throw UnreadableRow() }
            return value
        }

        func optionalText(_ column: Int32) -> String? {
            guard sqlite3_column_type(statement, column) != SQLITE_NULL,
                  let bytes = sqlite3_column_text(statement, column) else { return nil }
            return String(cString: bytes)
        }

        func int(_ column: Int32) throws -> Int {
            guard sqlite3_column_type(statement, column) == SQLITE_INTEGER else { throw UnreadableRow() }
            return Int(sqlite3_column_int64(statement, column))
        }

        func date(_ column: Int32) throws -> Date {
            let type = sqlite3_column_type(statement, column)
            guard type == SQLITE_FLOAT || type == SQLITE_INTEGER else { throw UnreadableRow() }
            return Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, column))
        }
    }

    /// Every row of `sql`, or a throw when the statement or any row is unreadable:
    /// a table is read whole or not at all, so a count never covers half a table.
    private func rows<T>(in database: OpaquePointer, _ sql: String, _ map: (Row) throws -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw UnreadableRow()
        }
        defer { sqlite3_finalize(statement) }
        var result: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                result.append(try map(Row(statement: statement)))
            case SQLITE_DONE:
                return result
            default:
                throw UnreadableRow()
            }
        }
    }
}
