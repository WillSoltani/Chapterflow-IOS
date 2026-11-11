import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// Test doubles and journal fixtures shared by AnnotationJournalDispatchTests.
// Extracted to keep both files inside the 600-line budget.

actor AnnotationRecordingClient: APIClientProtocol {
    private(set) var callCount = 0
    private(set) var endpoints: [Endpoint] = []
    private let stubbedError: AppError?
    private let deleteError: AppError?
    private let responseJSON: String

    init(
        stubbedError: AppError? = nil,
        deleteError: AppError? = nil,
        responseJSON: String = "{\"entry\":{\"id\":\"highlight:entry-test\"}}"
    ) {
        self.stubbedError = stubbedError
        self.deleteError = deleteError
        self.responseJSON = responseJSON
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        endpoints.append(endpoint)
        callCount += 1
        if let stubbedError {
            throw stubbedError
        }
        if let deleteError, endpoint.method == .delete {
            throw deleteError
        }
        return try JSONDecoder().decode(T.self, from: Data(responseJSON.utf8))
    }
}

actor AnnotationCancellationClient: APIClientProtocol {
    private(set) var callCount = 0
    private var firstCallStarted = false
    private var cancellationObserved = false
    private var firstCallReleased = false
    private var firstCallContinuation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        _ = endpoint
        callCount += 1
        firstCallStarted = true
        let currentStartWaiters = startWaiters
        startWaiters.removeAll()
        currentStartWaiters.forEach { $0.resume() }

        await withTaskCancellationHandler {
            await waitForFirstCallRelease()
        } onCancel: {
            Task { await self.recordCancellation() }
        }
        return try JSONDecoder().decode(T.self, from: Data("{\"deleted\":true}".utf8))
    }

    func waitUntilFirstCallStarts() async {
        guard !firstCallStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func waitUntilCancellationIsObserved() async {
        guard !cancellationObserved else { return }
        await withCheckedContinuation { continuation in
            cancellationWaiters.append(continuation)
        }
    }

    func releaseFirstCall() {
        firstCallReleased = true
        firstCallContinuation?.resume()
        firstCallContinuation = nil
    }

    private func waitForFirstCallRelease() async {
        guard !firstCallReleased else { return }
        await withCheckedContinuation { continuation in
            firstCallContinuation = continuation
        }
    }

    private func recordCancellation() {
        cancellationObserved = true
        let currentWaiters = cancellationWaiters
        cancellationWaiters.removeAll()
        currentWaiters.forEach { $0.resume() }
    }
}

// swiftlint:disable:next force_try
let annotationJournalContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()

@MainActor
func resetAnnotationJournal() throws -> ModelContext {
    let context = annotationJournalContainer.mainContext
    try context.delete(model: PendingMutation.self)
    try context.delete(model: LocalAnnotation.self)
    try context.save()
    return context
}

@MainActor
func insertHighlightCreate(in context: ModelContext) {
    insertServableHighlightCreate(annotationId: "annotation-highlight", in: context)
}

/// Inserts a highlight create the deployed route can actually serve. Highlights
/// are the ONLY create `POST /book/me/notebook` accepts
/// (`notebook-highlights-core.ts:178-185`), so they are the vehicle for the
/// journal machinery — reconcile-before-removal, tombstone preservation,
/// account isolation. The unservable creates are covered separately by
/// `unservableCreatesAreHeldWithoutTransport`.
@MainActor
func insertServableHighlightCreate(
    annotationId: String,
    syncState: LocalAnnotationSyncState = .pending,
    in context: ModelContext
) {
    let annotation = LocalAnnotation(
        annotationId: annotationId,
        bookId: "book-a",
        chapterId: "chapter-a",
        type: "highlight",
        anchorJSON: "{\"variantKey\":\"medium\"}",
        colorRaw: "yellow",
        snippet: "text",
        syncState: syncState.rawValue
    )
    let payload = ServableHighlightCreatePayload(
        localAnnotationId: annotation.annotationId,
        bookId: annotation.bookId,
        chapterId: annotation.chapterId,
        chapterNumber: 3,
        variantKey: "medium",
        toneKey: "direct",
        blockIndex: 0,
        blockType: "paragraph",
        startChar: 0,
        endChar: 4,
        snippet: "text",
        color: "yellow"
    )
    // swiftlint:disable:next force_try
    let mutation = try! PendingMutation.make(
        mutationId: AnnotationMutationID.create(localAnnotationId: annotation.annotationId),
        userId: "account-a",
        kind: .highlightWrite,
        payload: payload
    )
    context.insert(annotation)
    context.insert(mutation)
}

@MainActor
func insertNotebookCreate(
    syncState: LocalAnnotationSyncState = .pending,
    in context: ModelContext
) {
    insertServableHighlightCreate(
        annotationId: "annotation-create",
        syncState: syncState,
        in: context
    )
}

/// Inserts a note create — a mutation the deployed backend has no route for at
/// all (`notebook-highlights-core.ts:178-185`).
@MainActor
func insertNoteCreate(in context: ModelContext) {
    let annotation = LocalAnnotation(
        annotationId: "annotation-note",
        bookId: "book-a",
        chapterId: "chapter-a",
        type: "note",
        content: "private note"
    )
    let payload = NotebookWritePayload(
        localAnnotationId: annotation.annotationId,
        bookId: annotation.bookId,
        chapterId: annotation.chapterId,
        type: annotation.type,
        content: annotation.content
    )
    // swiftlint:disable:next force_try
    let mutation = try! PendingMutation.make(
        mutationId: AnnotationMutationID.create(localAnnotationId: annotation.annotationId),
        userId: "account-a",
        kind: .notebookWrite,
        payload: payload
    )
    context.insert(annotation)
    context.insert(mutation)
}

/// Inserts a highlight create in the shape today's producer writes: no
/// `chapterNumber`, which the deployed route requires.
@MainActor
func insertChapterlessHighlightCreate(in context: ModelContext) {
    let annotation = LocalAnnotation(
        annotationId: "annotation-chapterless",
        bookId: "book-a",
        chapterId: "chapter-a",
        type: "highlight",
        anchorJSON: "{\"variantKey\":\"medium\"}",
        colorRaw: "yellow",
        snippet: "text"
    )
    let payload = HighlightWritePayload(
        localAnnotationId: annotation.annotationId,
        bookId: annotation.bookId,
        chapterId: annotation.chapterId,
        variantKey: "medium",
        toneKey: "direct",
        blockIndex: 0,
        blockType: "paragraph",
        startChar: 0,
        endChar: 4,
        snippet: "text",
        color: "yellow"
    )
    // swiftlint:disable:next force_try
    let mutation = try! PendingMutation.make(
        mutationId: AnnotationMutationID.create(localAnnotationId: annotation.annotationId),
        userId: "account-a",
        kind: .highlightWrite,
        payload: payload
    )
    context.insert(annotation)
    context.insert(mutation)
}

@MainActor
func insertAnnotationDelete(in context: ModelContext) {
    let annotation = LocalAnnotation(
        annotationId: "annotation-delete",
        bookId: "book-a",
        chapterId: "chapter-a",
        type: "note",
        content: "private note",
        syncState: LocalAnnotationSyncState.pendingDelete.rawValue,
        serverEntryId: "entry-delete"
    )
    // swiftlint:disable:next force_try
    let mutation = try! makeDeleteMutation(
        localAnnotationID: annotation.annotationId,
        serverEntryID: "entry-delete"
    )
    context.insert(annotation)
    context.insert(mutation)
}

func makeDeleteMutation(
    localAnnotationID: String,
    serverEntryID: String
) throws -> PendingMutation {
    try PendingMutation.make(
        mutationId: AnnotationMutationID.delete(localAnnotationId: localAnnotationID),
        userId: "account-a",
        kind: .notebookDelete,
        payload: NotebookDeletePayload(
            localAnnotationId: localAnnotationID,
            serverEntryId: serverEntryID
        )
    )
}

// MARK: - First-class notebook rows (W3-NOTEBOOK)

/// Journal rows in the stored shape the wave-3 producers write, and the server
/// answers the W1-BE-NOTEBOOK contract gives back for them.
///
/// The rows are raw JSON on purpose: the bytes in `payloadJSON` ARE the durable
/// format, so a fixture written as JSON pins what an older or newer build must
/// still read, not just what today's Swift type happens to encode.
///
/// Server answers are copied from the backend contract at
/// BACKEND=e37a8b2602c38dc461b45952c39a3bb71e2e9e05,
/// `app/app/api/book/_contracts/native-contract-registry.ts`:
/// - `notebook.post:success` (lines 618-648, produced by executing
///   `notebookEntryItemToNotebookEntry(buildNotebookEntryItem(...))`);
/// - `notebook.get:success` (lines 650-684, `buildFirstClassNotebookEntries`),
///   whose `entries[0]` is a book-level note and `entries[1]` a bookmark.
/// The capture entry has no registry fixture; its shape is the W1-BE-NOTEBOOK
/// brief's "Contracts → New and extended shapes" capture entry.
enum FirstClassNotebookFixtures {
    static let account = "account-a"
    static let noteEntryId = "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a"
    static let bookLevelNoteEntryId = "note:0b7d4c3e-8a91-4f6b-a2d5-3c4e5f6a7b8c"
    static let bookmarkEntryId = "bookmark:9e8d7c6b-5a49-4382-b1a0-f9e8d7c6b5a4"
    static let captureId = "3f2504e0-4f89-41d3-9a0c-0305e82c3301"

    /// `notebook.post:success`, verbatim.
    static let noteCreateResponse = #"""
    {"entry":{"id":"note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a","type":"note","bookId":"atomic-habits","bookTitle":"Atomic Habits","chapterNumber":3,"chapterTitle":"The Habit Loop","content":"Make the cue obvious.","tags":["ai-answer"],"createdAt":"2026-10-01T12:00:00.000Z","updatedAt":"2026-10-01T12:00:00.000Z","snippet":"The cue triggers the brain","color":"yellow","anchor":{"variant":"standard","tone":"direct","blockType":"paragraph","blockIndex":2,"startChar":10,"endChar":42},"mutable":true}}
    """#

    /// `{ entry }` around `notebook.get:success` `entries[0]` (a book-level note).
    static let bookLevelNoteCreateResponse = #"""
    {"entry":{"id":"note:0b7d4c3e-8a91-4f6b-a2d5-3c4e5f6a7b8c","type":"note","bookId":"atomic-habits","bookTitle":"Atomic Habits","chapterNumber":null,"chapterTitle":null,"content":"Habits are the compound interest of self-improvement.","tags":["ai-answer"],"createdAt":"2026-10-02T08:00:00.000Z","updatedAt":"2026-10-02T08:00:00.000Z","mutable":true}}
    """#

    /// `{ entry }` around `notebook.get:success` `entries[1]` (a bookmark). The
    /// route answers 201 for the first create and 200 with this same entry for a
    /// repeat on the same chapter; the client cannot and need not tell them apart.
    static let bookmarkCreateResponse = #"""
    {"entry":{"id":"bookmark:9e8d7c6b-5a49-4382-b1a0-f9e8d7c6b5a4","type":"bookmark","bookId":"atomic-habits","bookTitle":"Atomic Habits","chapterNumber":3,"chapterTitle":"The Habit Loop","content":"The cue triggers the brain","tags":[],"createdAt":"2026-10-01T12:00:00.000Z","updatedAt":"2026-10-01T12:00:00.000Z","snippet":"The cue triggers the brain","mutable":true}}
    """#

    static let captureCreateResponse = #"""
    {"entry":{"id":"capture:3f2504e0-4f89-41d3-9a0c-0305e82c3301","type":"capture","bookId":null,"bookTitle":null,"chapterNumber":null,"chapterTitle":null,"content":"A line worth keeping","tags":[],"createdAt":"2026-10-01T12:00:00.000Z","updatedAt":"2026-10-01T12:00:00.000Z","kind":"text","sourceTitle":"An article","capturedAt":"2026-10-01T11:58:00.000Z","mutable":true}}
    """#

    /// A reader note made in chapter 3 (the Stage-2 producer shape).
    static func readerNoteCreatePayload(localAnnotationId: String, chapterNumber: Int?) -> String {
        let chapter = chapterNumber.map { #","chapterNumber":\#($0)"# } ?? ""
        return #"{"localAnnotationId":"\#(localAnnotationId)","bookId":"atomic-habits","chapterId":"ch-habit-loop","type":"note","content":"Make the cue obvious.","quote":"The cue triggers the brain","color":"yellow","anchor":{"variantKey":"standard","toneKey":"direct","blockIndex":2,"blockType":"paragraph","startChar":10,"endChar":42,"snippet":"The cue triggers the brain"}\#(chapter)}"#
    }

    /// A reader bookmark made in chapter 3.
    static func readerBookmarkCreatePayload(localAnnotationId: String, chapterNumber: Int?) -> String {
        let chapter = chapterNumber.map { #","chapterNumber":\#($0)"# } ?? ""
        return #"{"localAnnotationId":"\#(localAnnotationId)","bookId":"atomic-habits","chapterId":"ch-habit-loop","type":"bookmark","quote":"The cue triggers the brain"\#(chapter)}"#
    }

    /// A reader highlight create in the base (pre-W3) stored shape: no chapterNumber.
    static func baseHighlightCreatePayload(localAnnotationId: String, chapterId: String) -> String {
        #"{"localAnnotationId":"\#(localAnnotationId)","bookId":"atomic-habits","chapterId":"\#(chapterId)","variantKey":"standard","toneKey":"direct","blockIndex":2,"blockType":"paragraph","startChar":10,"endChar":42,"snippet":"The cue triggers the brain","color":"yellow"}"#
    }

    /// Ask's "Save to Notebook": a book-level note, no local annotation, tagged.
    static let bookLevelAINotePayload =
        #"{"bookId":"atomic-habits","chapterId":"","type":"note","content":"Q: What is a habit?\n\nA: Habits are the compound interest of self-improvement.","tags":["ai-answer"],"isBookLevel":true}"#

    /// An imported Share/Action capture upload.
    static let captureCreatePayload =
        #"{"type":"capture","captureId":"3f2504e0-4f89-41d3-9a0c-0305e82c3301","kind":"text","content":"A line worth keeping","sourceTitle":"An article","capturedAt":812548680}"#

    /// A note text edit addressed to a first-class note.
    static let noteEditPayload =
        #"{"entryId":"note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a","bookId":"atomic-habits","chapterId":"","type":"note","content":"Make the cue obvious and easy.","tags":[]}"#

    /// A delete of a server entry that has no local annotation row.
    static func serverEntryDeletePayload(_ serverEntryId: String) -> String {
        #"{"serverEntryId":"\#(serverEntryId)"}"#
    }

    static func row(
        _ mutationId: String,
        kind: MutationKind,
        payload: String,
        status: MutationStatus = .pending,
        lastError: String? = nil,
        userId: String = account,
        createdAt: Date = Date()
    ) -> PendingMutation {
        PendingMutation(
            mutationId: mutationId,
            userId: userId,
            kindRaw: kind.rawValue,
            payloadJSON: payload,
            createdAt: createdAt,
            lastError: lastError,
            statusRaw: status.rawValue
        )
    }

    static func readerAnnotation(_ annotationId: String, type: String) -> LocalAnnotation {
        LocalAnnotation(
            annotationId: annotationId,
            bookId: "atomic-habits",
            chapterId: "ch-habit-loop",
            type: type,
            anchorJSON: #"{"variantKey":"standard"}"#,
            colorRaw: type == "bookmark" ? nil : "yellow",
            content: type == "note" ? "Make the cue obvious." : nil,
            snippet: "The cue triggers the brain"
        )
    }
}

/// Scripted transport for the first-class notebook suites: answers each call
/// from `responder` and records every endpoint it was handed.
actor FirstClassNotebookClient: APIClientProtocol {
    private(set) var endpoints: [Endpoint] = []
    private let responder: @Sendable (Endpoint) -> Result<String, AppError>

    init(responder: @escaping @Sendable (Endpoint) -> Result<String, AppError>) {
        self.responder = responder
    }

    init(answering json: String) {
        self.init { _ in .success(json) }
    }

    var callCount: Int { endpoints.count }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        endpoints.append(endpoint)
        switch responder(endpoint) {
        case .success(let json):
            return try JSONDecoder().decode(T.self, from: Data(json.utf8))
        case .failure(let error):
            throw error
        }
    }
}

func firstClassBodyObject(_ endpoint: Endpoint) throws -> [String: Any] {
    let data = try #require(endpoint.httpBody)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}
