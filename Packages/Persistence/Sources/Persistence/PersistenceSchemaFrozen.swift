import Foundation
import SwiftData

// MARK: - Frozen schema versions
//
// Every `VersionedSchema` in ``PersistenceMigrationPlan`` lists FROZEN copies
// of the models that version shipped, owned by that version. None of them lists
// a live `@Model` class (CR2-persistence-schema-and-data-actors-01): when the
// versions listed the live classes, every version had the live shape, the
// migration test proved nothing, and the next attribute change would have
// stranded every store on disk.
//
// A frozen copy is the live class's stored shape at that version and nothing
// else: the same class name (SwiftData names the entity after it), the same
// stored properties, types, optionality, unique attributes and indexes. It has
// no behaviour and production never instantiates one. Its initialiser takes
// the unique key and fills placeholders, because only migration tests write
// rows through it.
//
// ## Changing a live model (the procedure `SchemaFreezeTests` names)
//
// 1. Add `FrozenSchemaV<N+1>` here: frozen copies of every model whose stored
//    shape changes, and the previous version's copies for the rest.
// 2. Append it to `PersistenceMigrationPlan.schemas` and add a stage from the
//    previous version (`.lightweight` for additive changes, `.custom` for
//    renames and transforms), and point `currentVersion` at it.
// 3. Make the live change, then update the pinned entity hashes in
//    `SchemaFreezeTests` to the values its failure message prints.
// Never edit a shipped frozen copy: a store written by that build would then
// match no version in the plan and fail to open.
//
// The plan holds one version per distinct shape. SwiftData rejects two versions
// whose entities hash identically ("Duplicate version checksums"), and an
// index alone does not change Core Data's entity version hash, so an index-only
// change cannot be a version of its own: it ships with the next change that
// does alter a hash, as V9 did.

/// V8: the shape every build up to wave 4 wrote (the base build of the
/// W5-SYNC-RESILIENCE freeze). Nineteen entities, no relationships.
///
/// No build has shipped, so no store older than V8 exists to migrate: the app
/// has never been released, OD-02 puts the first push in W8, and the first
/// TestFlight build is W8-TESTFLIGHT's. V1–V7 were therefore removed rather than
/// frozen. Their live-class lists could not have been migrated from anyway.
public enum FrozenSchemaV8: VersionedSchema {
    public static var versionIdentifier: Schema.Version { Schema.Version(8, 0, 0) }

    public static var models: [any PersistentModel.Type] {
        [
            CachedKeyValue.self, LocalAnnotation.self, PendingAnnotationUpload.self,
            PendingReviewGrade.self, PendingCommitmentUpload.self, PendingScenarioUpload.self,
            CachedBook.self, CachedChapter.self, CachedManifest.self,
            CachedProgress.self, CachedBookState.self, CachedQuizState.self,
            CachedNotebookEntry.self, CachedHighlight.self, CachedReviewCard.self,
            PendingMutation.self,
            CachedBookDownload.self, CachedDownloadedSegment.self,
            CachedAskThread.self,
        ]
    }

    @Model
    public final class CachedKeyValue {
        @Attribute(.unique) public var key: String
        public var value: String
        public var updatedAt: Date

        public init(key: String) {
            self.key = key
            self.value = ""
            self.updatedAt = .distantPast
        }
    }

    @Model
    public final class LocalAnnotation {
        @Attribute(.unique) public var annotationId: String
        public var bookId: String
        public var chapterId: String
        public var type: String
        public var anchorJSON: String?
        public var colorRaw: String?
        public var content: String?
        public var snippet: String?
        public var createdAt: Date
        public var syncState: String
        public var serverEntryId: String?

        public init(annotationId: String) {
            self.annotationId = annotationId
            self.bookId = ""
            self.chapterId = ""
            self.type = ""
            self.anchorJSON = nil
            self.colorRaw = nil
            self.content = nil
            self.snippet = nil
            self.createdAt = .distantPast
            self.syncState = ""
            self.serverEntryId = nil
        }
    }

    @Model
    public final class PendingAnnotationUpload {
        @Attribute(.unique) public var uploadId: String
        public var annotationId: String
        public var requestJSON: String
        public var retryCount: Int
        public var nextRetryAt: Date

        public init(uploadId: String) {
            self.uploadId = uploadId
            self.annotationId = ""
            self.requestJSON = ""
            self.retryCount = 0
            self.nextRetryAt = .distantPast
        }
    }

    @Model
    public final class PendingReviewGrade {
        @Attribute(.unique) public var uploadId: String
        public var cardId: String
        public var rating: Int
        public var reviewedAt: String
        public var optimisticStability: Double
        public var optimisticDifficulty: Double
        public var optimisticDueAt: String
        public var retryCount: Int
        public var nextRetryAt: Date

        public init(uploadId: String) {
            self.uploadId = uploadId
            self.cardId = ""
            self.rating = 0
            self.reviewedAt = ""
            self.optimisticStability = 0
            self.optimisticDifficulty = 0
            self.optimisticDueAt = ""
            self.retryCount = 0
            self.nextRetryAt = .distantPast
        }
    }

    @Model
    public final class PendingCommitmentUpload {
        @Attribute(.unique) public var uploadId: String
        public var localCommitmentId: String
        public var operation: String
        public var serverCommitmentId: String?
        public var requestJSON: String
        public var retryCount: Int
        public var nextRetryAt: Date
        public var createdAt: Date

        public init(uploadId: String) {
            self.uploadId = uploadId
            self.localCommitmentId = ""
            self.operation = ""
            self.serverCommitmentId = nil
            self.requestJSON = ""
            self.retryCount = 0
            self.nextRetryAt = .distantPast
            self.createdAt = .distantPast
        }
    }

    @Model
    public final class PendingScenarioUpload {
        @Attribute(.unique) public var uploadId: String
        public var localScenarioId: String
        public var bookId: String
        public var chapterNumber: Int
        public var requestJSON: String
        public var retryCount: Int
        public var nextRetryAt: Date
        public var createdAt: Date

        public init(uploadId: String) {
            self.uploadId = uploadId
            self.localScenarioId = ""
            self.bookId = ""
            self.chapterNumber = 0
            self.requestJSON = ""
            self.retryCount = 0
            self.nextRetryAt = .distantPast
            self.createdAt = .distantPast
        }
    }

    @Model
    public final class CachedBook {
        @Attribute(.unique) public var rowId: String
        public var userId: String
        public var bookId: String
        public var dataJSON: String
        public var cachedAt: Date

        public init(rowId: String) {
            self.rowId = rowId
            self.userId = ""
            self.bookId = ""
            self.dataJSON = ""
            self.cachedAt = .distantPast
        }
    }

    @Model
    public final class CachedChapter {
        @Attribute(.unique) public var rowId: String
        public var userId: String
        public var bookId: String
        public var number: Int
        public var dataJSON: String
        public var cachedAt: Date

        public init(rowId: String) {
            self.rowId = rowId
            self.userId = ""
            self.bookId = ""
            self.number = 0
            self.dataJSON = ""
            self.cachedAt = .distantPast
        }
    }

    @Model
    public final class CachedManifest {
        @Attribute(.unique) public var rowId: String
        public var userId: String
        public var bookId: String
        public var dataJSON: String
        public var cachedAt: Date

        public init(rowId: String) {
            self.rowId = rowId
            self.userId = ""
            self.bookId = ""
            self.dataJSON = ""
            self.cachedAt = .distantPast
        }
    }

    @Model
    public final class CachedProgress {
        @Attribute(.unique) public var rowId: String
        public var userId: String
        public var bookId: String
        public var dataJSON: String
        public var cachedAt: Date

        public init(rowId: String) {
            self.rowId = rowId
            self.userId = ""
            self.bookId = ""
            self.dataJSON = ""
            self.cachedAt = .distantPast
        }
    }

    @Model
    public final class CachedBookState {
        @Attribute(.unique) public var rowId: String
        public var userId: String
        public var bookId: String
        public var dataJSON: String
        public var cachedAt: Date

        public init(rowId: String) {
            self.rowId = rowId
            self.userId = ""
            self.bookId = ""
            self.dataJSON = ""
            self.cachedAt = .distantPast
        }
    }

    @Model
    public final class CachedQuizState {
        @Attribute(.unique) public var rowId: String
        public var userId: String
        public var bookId: String
        public var chapterNumber: Int
        public var sessionId: String?
        public var dataJSON: String
        public var statusRaw: String
        public var cachedAt: Date

        public init(rowId: String) {
            self.rowId = rowId
            self.userId = ""
            self.bookId = ""
            self.chapterNumber = 0
            self.sessionId = nil
            self.dataJSON = ""
            self.statusRaw = ""
            self.cachedAt = .distantPast
        }
    }

    @Model
    public final class CachedNotebookEntry {
        @Attribute(.unique) public var rowId: String
        public var userId: String
        public var bookId: String
        public var entryId: String
        public var typeRaw: String
        public var dataJSON: String
        public var cachedAt: Date

        public init(rowId: String) {
            self.rowId = rowId
            self.userId = ""
            self.bookId = ""
            self.entryId = ""
            self.typeRaw = ""
            self.dataJSON = ""
            self.cachedAt = .distantPast
        }
    }

    @Model
    public final class CachedHighlight {
        @Attribute(.unique) public var rowId: String
        public var userId: String
        public var bookId: String
        public var chapterId: String?
        public var entryId: String
        public var colorRaw: String?
        public var anchorJSON: String?
        public var dataJSON: String
        public var cachedAt: Date

        public init(rowId: String) {
            self.rowId = rowId
            self.userId = ""
            self.bookId = ""
            self.chapterId = nil
            self.entryId = ""
            self.colorRaw = nil
            self.anchorJSON = nil
            self.dataJSON = ""
            self.cachedAt = .distantPast
        }
    }

    @Model
    public final class CachedReviewCard {
        @Attribute(.unique) public var rowId: String
        public var userId: String
        public var cardId: String
        public var bookId: String
        public var dueAt: Date?
        public var stateRaw: String?
        public var dataJSON: String
        public var cachedAt: Date

        public init(rowId: String) {
            self.rowId = rowId
            self.userId = ""
            self.cardId = ""
            self.bookId = ""
            self.dueAt = nil
            self.stateRaw = nil
            self.dataJSON = ""
            self.cachedAt = .distantPast
        }
    }

    @Model
    public final class PendingMutation {
        @Attribute(.unique) public var mutationId: String
        public var userId: String
        public var kindRaw: String
        public var payloadJSON: String
        public var createdAt: Date
        public var attemptCount: Int
        public var lastError: String?
        public var statusRaw: String

        public init(mutationId: String) {
            self.mutationId = mutationId
            self.userId = ""
            self.kindRaw = ""
            self.payloadJSON = ""
            self.createdAt = .distantPast
            self.attemptCount = 0
            self.lastError = nil
            self.statusRaw = ""
        }
    }

    @Model
    public final class CachedBookDownload {
        @Attribute(.unique) public var rowId: String
        public var userId: String
        public var bookId: String
        public var title: String
        public var statusRaw: String
        public var totalBytes: Int64
        public var chapterCount: Int
        public var downloadedChapterCount: Int
        public var audioSegmentCount: Int
        public var downloadedAudioSegmentCount: Int
        public var startedAt: Date
        public var completedAt: Date?
        public var errorMessage: String?

        public init(rowId: String) {
            self.rowId = rowId
            self.userId = ""
            self.bookId = ""
            self.title = ""
            self.statusRaw = ""
            self.totalBytes = 0
            self.chapterCount = 0
            self.downloadedChapterCount = 0
            self.audioSegmentCount = 0
            self.downloadedAudioSegmentCount = 0
            self.startedAt = .distantPast
            self.completedAt = nil
            self.errorMessage = nil
        }
    }

    @Model
    public final class CachedDownloadedSegment {
        @Attribute(.unique) public var segmentId: String
        public var bookId: String
        public var chapterNumber: Int
        public var userId: String
        public var fileSize: Int64
        public var downloadedAt: Date

        public init(segmentId: String) {
            self.segmentId = segmentId
            self.bookId = ""
            self.chapterNumber = 0
            self.userId = ""
            self.fileSize = 0
            self.downloadedAt = .distantPast
        }
    }

    @Model
    public final class CachedAskThread {
        @Attribute(.unique) public var threadId: String
        public var userId: String
        public var bookId: String
        public var bookTitle: String?
        public var messagesJSON: String
        public var messageCount: Int
        public var lastUpdatedAt: Date

        public init(threadId: String) {
            self.threadId = threadId
            self.userId = ""
            self.bookId = ""
            self.bookTitle = nil
            self.messagesJSON = ""
            self.messageCount = 0
            self.lastUpdatedAt = .distantPast
        }
    }
}

/// V9, the shipping version: the first change after the freeze.
///
/// - `CachedDownloadedSegment.fileSize` became optional: a size the file system
///   would not report is unknown, never a measured zero (V1-08).
/// - `LocalAnnotation` gained a `(bookId, chapterId)` index for the chapter-open
///   fetch (V3-08, CL-139 note 8).
///
/// The other seventeen entities did not change, so V9 lists V8's frozen copies
/// for them. Lightweight from V8: one attribute relaxed to optional and one
/// index added (the index is created on a migrated store too; `SchemaFreezeTests`
/// reads it back from SQLite).
public enum FrozenSchemaV9: VersionedSchema {
    public static var versionIdentifier: Schema.Version { Schema.Version(9, 0, 0) }

    public static var models: [any PersistentModel.Type] {
        [
            FrozenSchemaV8.CachedKeyValue.self, LocalAnnotation.self, FrozenSchemaV8.PendingAnnotationUpload.self,
            FrozenSchemaV8.PendingReviewGrade.self, FrozenSchemaV8.PendingCommitmentUpload.self,
            FrozenSchemaV8.PendingScenarioUpload.self,
            FrozenSchemaV8.CachedBook.self, FrozenSchemaV8.CachedChapter.self, FrozenSchemaV8.CachedManifest.self,
            FrozenSchemaV8.CachedProgress.self, FrozenSchemaV8.CachedBookState.self, FrozenSchemaV8.CachedQuizState.self,
            FrozenSchemaV8.CachedNotebookEntry.self, FrozenSchemaV8.CachedHighlight.self,
            FrozenSchemaV8.CachedReviewCard.self,
            FrozenSchemaV8.PendingMutation.self,
            FrozenSchemaV8.CachedBookDownload.self, CachedDownloadedSegment.self,
            FrozenSchemaV8.CachedAskThread.self,
        ]
    }

    @Model
    public final class LocalAnnotation {
        @available(macOS 15, iOS 18, *)
        #Index<LocalAnnotation>([\.bookId, \.chapterId])

        @Attribute(.unique) public var annotationId: String
        public var bookId: String
        public var chapterId: String
        public var type: String
        public var anchorJSON: String?
        public var colorRaw: String?
        public var content: String?
        public var snippet: String?
        public var createdAt: Date
        public var syncState: String
        public var serverEntryId: String?

        public init(annotationId: String) {
            self.annotationId = annotationId
            self.bookId = ""
            self.chapterId = ""
            self.type = ""
            self.anchorJSON = nil
            self.colorRaw = nil
            self.content = nil
            self.snippet = nil
            self.createdAt = .distantPast
            self.syncState = ""
            self.serverEntryId = nil
        }
    }

    @Model
    public final class CachedDownloadedSegment {
        @Attribute(.unique) public var segmentId: String
        public var bookId: String
        public var chapterNumber: Int
        public var userId: String
        public var fileSize: Int64?
        public var downloadedAt: Date

        public init(segmentId: String) {
            self.segmentId = segmentId
            self.bookId = ""
            self.chapterNumber = 0
            self.userId = ""
            self.fileSize = nil
            self.downloadedAt = .distantPast
        }
    }
}
