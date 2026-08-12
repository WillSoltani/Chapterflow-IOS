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
    private let responseJSON: String

    init(
        stubbedError: AppError? = nil,
        responseJSON: String = "{\"entry\":{\"id\":\"highlight:entry-test\"}}"
    ) {
        self.stubbedError = stubbedError
        self.responseJSON = responseJSON
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        endpoints.append(endpoint)
        callCount += 1
        if let stubbedError {
            throw stubbedError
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
