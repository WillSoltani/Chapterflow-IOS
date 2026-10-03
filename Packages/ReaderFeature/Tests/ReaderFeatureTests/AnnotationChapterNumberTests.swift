import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import ReaderFeature

/// W3-NOTEBOOK red-team A (CL-001, Invariants 1-2): every highlight, note and
/// bookmark the reader makes journals, in the SAME save as its `LocalAnnotation`,
/// the integer chapter number of the chapter it was made in.
///
/// The number comes from this account's own cache: the `CachedChapter` row that
/// `LiveReaderRepository` writes when a chapter is read (its `number` column, for
/// the row whose `dataJSON` names the `chapterId`), else the `CachedManifest`
/// chapter list the download path writes. It is never parsed from the opaque
/// `chapterId` string. An uncached chapter journals no number: the create is held
/// before transport, counted as unsaved, and never sent as a book-level note.
@Suite("Annotation chapter number", .serialized)
@MainActor
struct AnnotationChapterNumberTests {

    private static let account = "account-a"
    private static let bookId = "atomic-habits"
    /// Deliberately not "ch-3": a number parsed from the id would be wrong.
    private static let chapterId = "habit-loop"

    // swiftlint:disable:next line_length
    @Test("a highlight, a note and a bookmark made in a chapter whose number 3 is known only from its CachedChapter row, and again only from CachedManifest, journal payloads with chapterNumber 3; an uncached chapter journals none and the row is counted as held")
    func producerJournalsTheCachedChapterNumber() async throws {
        // 1. Known only from the CachedChapter row (and another account's row
        //    for the same chapter id, with another number, is not read).
        let fromChapter = try makeContainer()
        fromChapter.mainContext.insert(cachedChapter(userId: Self.account, number: 3))
        fromChapter.mainContext.insert(cachedChapter(userId: "account-b", number: 9))
        try fromChapter.mainContext.save()
        let chapterRows = try await makeAllThree(in: fromChapter)
        #expect(chapterRows.highlight?.chapterNumber == 3)
        #expect(chapterRows.note?.chapterNumber == 3)
        #expect(chapterRows.bookmark?.chapterNumber == 3)

        // 2. Known only from the CachedManifest.
        let fromManifest = try makeContainer()
        fromManifest.mainContext.insert(cachedManifest(userId: Self.account, number: 3))
        try fromManifest.mainContext.save()
        let manifestRows = try await makeAllThree(in: fromManifest)
        #expect(manifestRows.highlight?.chapterNumber == 3)
        #expect(manifestRows.note?.chapterNumber == 3)
        #expect(manifestRows.bookmark?.chapterNumber == 3)

        // 3. Uncached (only another account knows it): no number journaled, the
        //    rows are held before transport and counted, and the note is NOT sent
        //    as a book-level note.
        let uncached = try makeContainer()
        uncached.mainContext.insert(cachedChapter(userId: "account-b", number: 9))
        try uncached.mainContext.save()
        let heldRows = try await makeAllThree(in: uncached)
        #expect(heldRows.highlight != nil && heldRows.highlight?.chapterNumber == nil)
        #expect(heldRows.note != nil && heldRows.note?.chapterNumber == nil)
        #expect(heldRows.note?.isBookLevel != true)
        #expect(heldRows.bookmark != nil && heldRows.bookmark?.chapterNumber == nil)

        let client = TransportRecorder()
        let engine = SyncEngine(apiClient: client, container: uncached)
        await engine.drainAndWait(userId: Self.account)
        #expect(await client.requestCount == 0)
        #expect(try await engine.notebookUnsavedWriteCount(userId: Self.account) == 3)
        // Held, not dropped: the local rows and their journal entries remain.
        #expect(try ModelContext(uncached).fetchCount(FetchDescriptor<LocalAnnotation>()) == 3)
        #expect(try ModelContext(uncached).fetchCount(FetchDescriptor<PendingMutation>()) == 3)
    }

    @Test("the number rides the create row journaled with the annotation, keyed by its local id")
    func numberAndAnnotationShareOneSave() async throws {
        let container = try makeContainer()
        container.mainContext.insert(cachedChapter(userId: Self.account, number: 3))
        try container.mainContext.save()
        let repository = makeRepository(container)
        _ = try await repository.addHighlight(
            bookId: Self.bookId, chapterId: Self.chapterId, anchor: anchor, color: .yellow
        )
        let context = ModelContext(container)
        let annotation = try #require(try context.fetch(FetchDescriptor<LocalAnnotation>()).first)
        let mutation = try #require(try context.fetch(FetchDescriptor<PendingMutation>()).first)
        #expect(mutation.mutationId == AnnotationMutationID.create(localAnnotationId: annotation.annotationId))
        #expect(try mutation.decodePayload(as: HighlightWritePayload.self).chapterNumber == 3)
    }

    // MARK: - Harness

    private struct JournaledCreates {
        var highlight: HighlightWritePayload?
        var note: NotebookWritePayload?
        var bookmark: NotebookWritePayload?
    }

    private var anchor: AnnotationAnchor {
        AnnotationAnchor(
            variantKey: "medium", toneKey: "direct", blockIndex: 2, blockType: "paragraph",
            startChar: 0, endChar: 24, snippet: "The cue triggers the brain"
        )
    }

    private func makeAllThree(in container: ModelContainer) async throws -> JournaledCreates {
        let repository = makeRepository(container)
        _ = try await repository.addHighlight(
            bookId: Self.bookId, chapterId: Self.chapterId, anchor: anchor, color: .yellow
        )
        _ = try await repository.addNote(
            bookId: Self.bookId, chapterId: Self.chapterId, anchor: anchor, content: "Make the cue obvious."
        )
        _ = try await repository.toggleBookmark(bookId: Self.bookId, chapterId: Self.chapterId)

        var creates = JournaledCreates()
        for row in try ModelContext(container).fetch(FetchDescriptor<PendingMutation>()) {
            #expect(row.userId == Self.account)
            switch row.kind {
            case .highlightWrite:
                creates.highlight = try row.decodePayload(as: HighlightWritePayload.self)
            case .notebookWrite:
                let payload = try row.decodePayload(as: NotebookWritePayload.self)
                if payload.type == "note" { creates.note = payload } else { creates.bookmark = payload }
            default:
                Issue.record("unexpected journal kind \(row.kindRaw)")
            }
        }
        return creates
    }

    private func makeRepository(_ container: ModelContainer) -> LiveAnnotationRepository {
        LiveAnnotationRepository(container: container, accountID: Self.account, triggerSync: {})
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV8.models)
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelStoreOpener.open(for: schema, configurations: configuration)
    }

    private func cachedChapter(userId: String, number: Int) -> CachedChapter {
        CachedChapter(
            rowId: CachedChapter.makeRowId(userId: userId, bookId: Self.bookId, number: number),
            userId: userId,
            bookId: Self.bookId,
            number: number,
            dataJSON: #"{"chapterId":"\#(Self.chapterId)","number":\#(number),"title":"The Habit Loop","readingTimeMinutes":6}"#
        )
    }

    private func cachedManifest(userId: String, number: Int) -> CachedManifest {
        CachedManifest(
            rowId: CachedManifest.makeRowId(userId: userId, bookId: Self.bookId),
            userId: userId,
            bookId: Self.bookId,
            dataJSON: #"{"bookId":"\#(Self.bookId)","title":"Atomic Habits","chapters":[{"chapterId":"intro","number":1},{"chapterId":"\#(Self.chapterId)","number":\#(number)}]}"#
        )
    }
}

/// Counts every request a drain puts on the transport; answers none of them.
private actor TransportRecorder: APIClientProtocol {
    private(set) var requestCount = 0

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        requestCount += 1
        throw URLError(.notConnectedToInternet)
    }
}
