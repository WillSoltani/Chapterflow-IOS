import CoreData
import Foundation
import SQLite3
import SwiftData
import Testing
@testable import Persistence

// MARK: - The frozen schema (CR2-persistence-schema-and-data-actors-01, red-team J)

/// The shipping version's entity hashes, pinned. Core Data computes an entity's
/// version hash from its name and stored attributes (type, optionality); a
/// store opens without migration only when every hash matches a version in the
/// plan. Indexes are not part of the hash, so they are pinned separately.
private enum PinnedV9 {
    static let entityHashes: [String: String] = [
        "CachedAskThread": "AxLdLsYLxA5Ev5k+fmVXDREwDxiFknX8KchNRqi3abU=",
        "CachedBook": "Z5H/OMzcxVNk4mnnXEQSt+MIWGTDjfEMAzVZ4VuPofI=",
        "CachedBookDownload": "YcTqGKJpHlfZQ53JXjv1QiIV0Sh0rky9FpEAEieHl60=",
        "CachedBookState": "xGIWkvOzIFjEbaEklsnUU0ExgbqE11JBlIqFHwp8JM8=",
        "CachedChapter": "irc4B5T1hfB1Oxj9/EmKPxuXc35JvD8lUzSzolGum9g=",
        "CachedDownloadedSegment": "w0fSkRDgx0nCrISBpxqfIZPCuyP4X1mf8LUGytJOolc=",
        "CachedHighlight": "kI9tFMHcKnYb9F1DW0ixWvWxWxCpj62OwNPGipqaWGE=",
        "CachedKeyValue": "grz7DzzwoBbJVRwOW2wofWxbB500PrO2fo3DCfWz9jQ=",
        "CachedManifest": "tvpPc7yi+v/G1GDzaOFPXwk+tDk3mQ9i3jmyy4Hh8mE=",
        "CachedNotebookEntry": "8cxcUjNXs4yovXV1EBGlrKCFRnlPKaFtUi/K3utiQGI=",
        "CachedProgress": "J/XqP8eHSWQf875X0VYLXLrJV3+6fbikfjspxm4y7gc=",
        "CachedQuizState": "DNqxT8fNKJcv0JUD4JmjZjyyvBBozUmetL5//6CDc4Y=",
        "CachedReviewCard": "YnEpj2To+JrpQr+ODX/tC2JHC5ew/tQkwLy1VLYPfq4=",
        "LocalAnnotation": "FaTcClgsUXBCI6CHCO/M62Oj/sMl8MTp/hUibzVLUdQ=",
        "PendingAnnotationUpload": "yKTCCAK4WZsn3xysc7EdDwiwv2Fwmeur1fQmrMCEWSA=",
        "PendingCommitmentUpload": "dQl10XFqwjG0NrDM97nDrLLdGHlMNCD2tJYFH6bZtEw=",
        "PendingMutation": "4hGpalv8QaBYNCgqlU/v62sunqNIpHlF8fL1giW54Bo=",
        "PendingReviewGrade": "20CQs6SyyKQh4bb/JjempsaCSdB4AcUVVutg7K6glvA=",
        "PendingScenarioUpload": "5W9DHnomdsfMrgpafoysZdWWCwwrBvFIP4TkoLgbb7g=",
    ]

    static let indexedColumns: [String: [[String]]] = [
        "LocalAnnotation": [["bookId", "chapterId"]],
    ]

    static let procedure = """
        A live @Model's stored shape no longer matches the shipping frozen version (FrozenSchemaV9). \
        Every store on disk was written in a frozen shape, so this change would fail to open them. \
        Procedure (PersistenceSchemaFrozen.swift): 1. add FrozenSchemaV10 with frozen copies of the changed \
        models and V9's copies of the rest; 2. append it to PersistenceMigrationPlan.schemas, add a \
        stage from V9 and point currentVersion at it; 3. update PinnedV9 (rename it) to the hashes printed here. \
        Never edit a shipped frozen copy.
        """
}

enum StoreFileTestSupport {
    static func tempStoreURL(_ prefix: String = "cf_freeze") -> URL {
        FileManager.default.temporaryDirectory.appending(path: "\(prefix)_\(UUID().uuidString).store")
    }

    static func removeStore(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }

    /// The bytes of a store's three files, by suffix (absent files map to nil).
    static func bytes(of url: URL) -> [String: Data?] {
        Dictionary(uniqueKeysWithValues: ["", "-wal", "-shm"].map { suffix in
            (suffix, FileManager.default.contents(atPath: url.path + suffix))
        })
    }

    /// One text column of every row `sql` returns, read with SQLite directly.
    static func sqlite(_ url: URL, _ sql: String) -> [String] {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database = handle else {
            return ["<open failed>"]
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return ["<prepare failed>"]
        }
        defer { sqlite3_finalize(statement) }
        var out: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            out.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "NULL")
        }
        return out
    }

    static func entityHashes(of models: [any PersistentModel.Type]) -> [String: String] {
        guard let model = NSManagedObjectModel.makeManagedObjectModel(for: models) else { return [:] }
        return model.entityVersionHashesByName.mapValues { $0.base64EncodedString() }
    }

    static func indexedColumns(of models: [any PersistentModel.Type]) -> [String: [[String]]] {
        guard let model = NSManagedObjectModel.makeManagedObjectModel(for: models) else { return [:] }
        var result: [String: [[String]]] = [:]
        for entity in model.entities where !entity.indexes.isEmpty {
            let columns = entity.indexes.map { $0.elements.compactMap { $0.property?.name ?? $0.propertyName } }
            // Unique attributes are uniqueness constraints, not fetch indexes, and
            // never appear here; only declared #Index entries do.
            result[entity.name ?? "?"] = columns.sorted { $0.joined() < $1.joined() }
        }
        return result
    }
}

@Suite("Schema freeze", .serialized)
struct SchemaFreezeTests {

    @Test("the live models match the pinned shipping shape, hash for hash and index for index")
    func liveModelsMatchPinnedEntityHashes() {
        let live = StoreFileTestSupport.entityHashes(of: PersistenceSchema.liveModels)
        let frozen = StoreFileTestSupport.entityHashes(of: FrozenSchemaV9.models)
        let liveIndexes = StoreFileTestSupport.indexedColumns(of: PersistenceSchema.liveModels)
        let frozenIndexes = StoreFileTestSupport.indexedColumns(of: FrozenSchemaV9.models)

        #expect(live.count == 19)
        #expect(live == PinnedV9.entityHashes, "\(PinnedV9.procedure)\nLive hashes now: \(live.sorted { $0.key < $1.key })")
        #expect(frozen == PinnedV9.entityHashes, "FrozenSchemaV9 changed after it shipped. \(PinnedV9.procedure)")
        #expect(liveIndexes == PinnedV9.indexedColumns, "\(PinnedV9.procedure)\nLive indexes now: \(liveIndexes)")
        #expect(frozenIndexes == PinnedV9.indexedColumns, "FrozenSchemaV9's indexes changed after it shipped.")
    }

    @Test("V8 and V9 differ, so the plan holds one version per distinct shape")
    func versionsHaveDistinctShapes() {
        let v8 = StoreFileTestSupport.entityHashes(of: FrozenSchemaV8.models)
        let v9 = StoreFileTestSupport.entityHashes(of: FrozenSchemaV9.models)
        let changed = Set(v8.keys).union(v9.keys).filter { v8[$0] != v9[$0] }
        // fileSize became optional; the LocalAnnotation index does not change a hash.
        #expect(changed == ["CachedDownloadedSegment"])
    }

    @Test("a store the base build wrote opens through the production path with its rows intact")
    func baseBuildStoreOpensUnderCurrentPlan() throws {
        let url = StoreFileTestSupport.tempStoreURL()
        defer { StoreFileTestSupport.removeStore(url) }
        let created = Date(timeIntervalSinceReferenceDate: 812_345_678.25)

        do {
            let schema = Schema(versionedSchema: FrozenSchemaV8.self)
            let container = try ModelStoreOpener.open(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let context = ModelContext(container)
            let kv = FrozenSchemaV8.CachedKeyValue(key: "base-key")
            kv.value = "kept"
            context.insert(kv)
            let row = FrozenSchemaV8.PendingMutation(mutationId: "mut-base")
            row.userId = "user-1"
            row.kindRaw = MutationKind.readingSession.rawValue
            row.payloadJSON = #"{"bookId":"b","deltaMs":60000}"#
            row.createdAt = created
            row.attemptCount = 2
            row.lastError = "sync.failure.offline"
            row.statusRaw = MutationStatus.failed.rawValue
            context.insert(row)
            let note = FrozenSchemaV8.LocalAnnotation(annotationId: "ann-1")
            note.bookId = "book-1"
            note.chapterId = "chapter-1"
            note.type = "highlight"
            note.syncState = "pending"
            context.insert(note)
            let segment = FrozenSchemaV8.CachedDownloadedSegment(segmentId: "seg-1")
            segment.fileSize = 4_096
            context.insert(segment)
            try context.save()
        }
        #expect(StoreFileTestSupport.sqlite(url, "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'ZLOCALANNOTATION' AND sql LIKE '%ZBOOKID%ZCHAPTERID%'").isEmpty)

        let controller = try PersistenceController.makeDefault(storage: .privateStore(url))
        let context = ModelContext(controller.container)

        #expect(try context.fetch(FetchDescriptor<CachedKeyValue>()).map(\.value) == ["kept"])
        let mutation = try #require(try context.fetch(FetchDescriptor<PendingMutation>()).first)
        #expect(mutation.mutationId == "mut-base")
        #expect(mutation.userId == "user-1")
        #expect(mutation.kindRaw == MutationKind.readingSession.rawValue)
        #expect(mutation.payloadJSON == #"{"bookId":"b","deltaMs":60000}"#)
        #expect(mutation.createdAt == created)
        #expect(mutation.attemptCount == 2)
        #expect(mutation.lastError == "sync.failure.offline")
        #expect(mutation.statusRaw == MutationStatus.failed.rawValue)
        #expect(try context.fetch(FetchDescriptor<LocalAnnotation>()).map(\.annotationId) == ["ann-1"])
        #expect(try context.fetch(FetchDescriptor<CachedDownloadedSegment>()).first?.fileSize == 4_096)

        // The index V9 added exists on the MIGRATED store, not only on a fresh one.
        let indexes = StoreFileTestSupport.sqlite(
            url,
            "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'ZLOCALANNOTATION' AND sql LIKE '%ZBOOKID%ZCHAPTERID%'"
        )
        #expect(indexes.count == 1, "the (bookId, chapterId) index is missing after migration: \(indexes)")

        // Written back in the shipping shape: an unknown size is storable now.
        context.insert(CachedDownloadedSegment(segmentId: "seg-2", bookId: "b", chapterNumber: 1, userId: "u", fileSize: nil))
        try context.save()
    }

    @Test("a store at the shipping version migrates through a real stage to a test-only next version")
    func frozenBaselineMigratesToATestOnlyNextVersion() throws {
        let url = StoreFileTestSupport.tempStoreURL()
        defer { StoreFileTestSupport.removeStore(url) }

        do {
            let schema = Schema(versionedSchema: FrozenSchemaV9.self)
            let container = try ModelStoreOpener.open(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let context = ModelContext(container)
            let kv = FrozenSchemaV8.CachedKeyValue(key: "carried")
            kv.value = "across"
            context.insert(kv)
            let upload = FrozenSchemaV8.PendingCommitmentUpload(uploadId: "upload-v9")
            upload.requestJSON = "carried"
            context.insert(upload)
            context.insert(FrozenSchemaV8.PendingMutation(mutationId: "mut-v9"))
            try context.save()
        }

        let schema = Schema(versionedSchema: TestOnlySchemaV10.self)
        let container = try ModelStoreOpener.open(
            for: schema,
            migrationPlan: TestOnlyMigrationPlan.self,
            configurations: ModelConfiguration(schema: schema, url: url)
        )
        let context = ModelContext(container)
        let uploads = try context.fetch(FetchDescriptor<TestOnlySchemaV10.PendingCommitmentUpload>())
        #expect(uploads.map(\.uploadId) == ["upload-v9"])
        // Written by the stage's didMigrate: the stage really ran. An additive
        // change alone would also open by Core Data's inferred lightweight
        // migration (it caches the store's model), so only a transform proves it.
        #expect(uploads.first?.note == "migrated:carried")
        #expect(try context.fetch(FetchDescriptor<FrozenSchemaV8.CachedKeyValue>()).map(\.value) == ["across"])
        #expect(try context.fetch(FetchDescriptor<FrozenSchemaV8.PendingMutation>()).map(\.mutationId) == ["mut-v9"])
    }
}

// MARK: - A test-only next version

/// V10 as a future change would add it: one entity gains an optional attribute
/// that a custom stage back-fills; everything else is V9's frozen copies.
///
/// The changed entity is `PendingCommitmentUpload`, which nothing writes any
/// more (W2-SURFACES), so no other suite in this process ever materialises one.
/// A test-only class registered under a live entity name with a different shape
/// is shared with every suite running concurrently: on an entity they fetch, its
/// extra key once crashed an unrelated suite (`NSUnknownKeyException`).
enum TestOnlySchemaV10: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(10, 0, 0) }

    static var models: [any PersistentModel.Type] {
        FrozenSchemaV9.models.filter { String(describing: $0) != "PendingCommitmentUpload" } + [PendingCommitmentUpload.self]
    }

    @Model
    final class PendingCommitmentUpload {
        @Attribute(.unique) var uploadId: String
        var localCommitmentId: String
        var operation: String
        var serverCommitmentId: String?
        var requestJSON: String
        var retryCount: Int
        var nextRetryAt: Date
        var createdAt: Date
        var note: String?

        init(uploadId: String) {
            self.uploadId = uploadId
            self.localCommitmentId = ""
            self.operation = ""
            self.serverCommitmentId = nil
            self.requestJSON = ""
            self.retryCount = 0
            self.nextRetryAt = .distantPast
            self.createdAt = .distantPast
            self.note = nil
        }
    }
}

enum TestOnlyMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        PersistenceMigrationPlan.schemas + [TestOnlySchemaV10.self]
    }

    static var stages: [MigrationStage] {
        PersistenceMigrationPlan.stages + [
            .custom(
                fromVersion: FrozenSchemaV9.self,
                toVersion: TestOnlySchemaV10.self,
                willMigrate: nil,
                didMigrate: { context in
                    for row in try context.fetch(FetchDescriptor<TestOnlySchemaV10.PendingCommitmentUpload>()) {
                        row.note = "migrated:\(row.requestJSON)"
                    }
                    try context.save()
                }
            ),
        ]
    }
}
