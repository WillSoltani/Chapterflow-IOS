import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

/// WP-NOTE-02 — a notebook/highlight create the server has already accepted must
/// never be sent twice.
///
/// The deployed backend mints a fresh id for every `POST /book/me/notebook`
/// (`notebook/route.ts:198`) and does not dedupe by idempotency key, so a second
/// POST for the same local annotation is a *duplicate entry in the user's
/// notebook*, not a no-op. The only thing standing between the user and that
/// duplicate is the local reconciliation record written from the create response
/// — therefore recording server truth may not be skipped just because the drain
/// that carried it is being torn down.
///
/// WP-READTIME-01 corrected the fixtures, not the claims: the route creates
/// HIGHLIGHTS only, and requires an integer `chapterNumber`
/// (`notebook-highlights-core.ts:178-194`). A create the route cannot represent
/// is refused before transport. W3-NOTEBOOK adds the book-level note Ask saves
/// (``bookLevelAINoteIsSentOnceAndNotDuplicated``), which the W1-BE-NOTEBOOK
/// create accepts with `chapterNumber: null`.
@Suite("Confirmed notebook create durability", .serialized)
struct ConfirmedCreateDurabilityTests {

    @Test("a server-confirmed highlight create is not POSTed again after teardown")
    @MainActor
    func confirmedCreateIsNotDuplicatedWhenDrainIsCancelled() async throws {
        let context = try resetConfirmedCreateJournal()
        insertConfirmedCreateFixture(in: context)
        try context.save()

        // Pass 1: the POST succeeds, but the account scope is torn down between
        // the server's acceptance and the drain's bookkeeping.
        let firstClient = LateReturningCreateClient(responseJSON: #"{"entry":{"id":"highlight:entry-first"}}"#)
        let firstEngine = SyncEngine(apiClient: firstClient, container: confirmedCreateContainer)
        await firstEngine.triggerDrain(userId: "account-a")
        await firstClient.waitUntilFirstCallStarts()
        let stopTask = Task { await firstEngine.stop() }
        await firstClient.waitUntilCancellationIsObserved()
        await firstClient.releaseFirstCall()
        await stopTask.value

        #expect(await firstClient.callCount == 1)

        // Server truth is durable even though the drain never got to finish.
        let afterTeardown = ModelContext(confirmedCreateContainer)
        let reconciled = try #require(fetchConfirmedCreateAnnotation(from: afterTeardown))
        #expect(reconciled.serverEntryId == "entry-first")
        #expect(reconciled.syncStatus == .synced)

        // Pass 2 (reconnect / next launch): the retained journal row must resolve
        // from the recorded server id, not by creating a second entry.
        let secondClient = RecordingCreateClient(responseJSON: #"{"entry":{"id":"highlight:entry-second"}}"#)
        let secondEngine = SyncEngine(apiClient: secondClient, container: confirmedCreateContainer)
        await secondEngine.drainAndWait(userId: "account-a")

        #expect(await secondClient.callCount == 0)

        let settled = ModelContext(confirmedCreateContainer)
        let annotation = try #require(fetchConfirmedCreateAnnotation(from: settled))
        #expect(annotation.serverEntryId == "entry-first")
        #expect(fetchConfirmedCreateMutation(from: settled) == nil)
    }

    @Test("a create cancelled before the server answers stays pending and is retried once")
    @MainActor
    func unansweredCreateStaysPendingAndIsRetriedExactlyOnce() async throws {
        let context = try resetConfirmedCreateJournal()
        insertConfirmedCreateFixture(in: context)
        try context.save()

        let failingClient = RecordingCreateClient(stubbedError: .offline)
        let engine = SyncEngine(apiClient: failingClient, container: confirmedCreateContainer)
        await engine.drainAndWait(userId: "account-a")

        // Nothing was confirmed, so nothing may be reconciled: the row stays
        // durable and the annotation is still unsynced (honest state, not "saved").
        let afterFailure = ModelContext(confirmedCreateContainer)
        let pending = try #require(fetchConfirmedCreateAnnotation(from: afterFailure))
        #expect(pending.serverEntryId == nil)
        #expect(pending.syncStatus == .pending)
        #expect(fetchConfirmedCreateMutation(from: afterFailure)?.status == .failed)

        let retryClient = RecordingCreateClient(responseJSON: #"{"entry":{"id":"highlight:entry-retry"}}"#)
        let retryEngine = SyncEngine(apiClient: retryClient, container: confirmedCreateContainer)
        await retryEngine.drainAndWait(userId: "account-a")

        #expect(await retryClient.callCount == 1)
        let settled = ModelContext(confirmedCreateContainer)
        #expect(fetchConfirmedCreateAnnotation(from: settled)?.serverEntryId == "entry-retry")
        #expect(fetchConfirmedCreateMutation(from: settled) == nil)
    }

    @Test("account B never drains an account A create, even after teardown")
    @MainActor
    func confirmedCreateStaysScopedToItsAccount() async throws {
        let context = try resetConfirmedCreateJournal()
        insertConfirmedCreateFixture(in: context)
        try context.save()

        let otherAccountClient = RecordingCreateClient(responseJSON: #"{"entry":{"id":"highlight:entry-b"}}"#)
        let engine = SyncEngine(apiClient: otherAccountClient, container: confirmedCreateContainer)
        await engine.drainAndWait(userId: "account-b")

        #expect(await otherAccountClient.callCount == 0)
        let verification = ModelContext(confirmedCreateContainer)
        #expect(fetchConfirmedCreateAnnotation(from: verification)?.serverEntryId == nil)
        #expect(fetchConfirmedCreateMutation(from: verification)?.status == .pending)
    }

    // MARK: - Producers that keep no local annotation row
    //
    // `AskTheBookModel.saveToNotebook` ("Save to Notebook" on an AI answer) queues
    // a `.notebookWrite` create with NO `localAnnotationId` — it caches a
    // `CachedNotebookEntry`, not a `LocalAnnotation`. The annotation-reconciliation
    // dedupe therefore cannot see it, so this path needs the same protection from
    // its own evidence.

    @Test("an AI answer saved to the notebook is not POSTed again after teardown")
    @MainActor
    func aiNotebookCreateIsNotDuplicatedWhenDrainIsCancelled() async throws {
        let context = try resetConfirmedCreateJournal()
        insertAINotebookCreateFixture(in: context)
        try context.save()

        // Pass 1: the POST succeeds, then the scope is torn down before the drain
        // can remove the journal row.
        let firstClient = LateReturningCreateClient(responseJSON: #"{"entry":{"id":"highlight:entry-ai-first"}}"#)
        let firstEngine = SyncEngine(apiClient: firstClient, container: confirmedCreateContainer)
        await firstEngine.triggerDrain(userId: "account-a")
        await firstClient.waitUntilFirstCallStarts()
        let stopTask = Task { await firstEngine.stop() }
        await firstClient.waitUntilCancellationIsObserved()
        await firstClient.releaseFirstCall()
        await stopTask.value

        #expect(await firstClient.callCount == 1)
        let afterTeardown = ModelContext(confirmedCreateContainer)
        #expect(fetchAINotebookCreateMutation(from: afterTeardown) != nil)

        // Pass 2 (reconnect / next launch): the entry already exists in the
        // account, so a second POST would leave the reader with two copies of the
        // same saved answer.
        let secondClient = RecordingCreateClient(responseJSON: #"{"entry":{"id":"highlight:entry-ai-second"}}"#)
        let secondEngine = SyncEngine(apiClient: secondClient, container: confirmedCreateContainer)
        await secondEngine.drainAndWait(userId: "account-a")

        #expect(await secondClient.callCount == 0)
        let settled = ModelContext(confirmedCreateContainer)
        #expect(fetchAINotebookCreateMutation(from: settled) == nil)
    }

    @Test("the AI note create is sent once as a book-level note (chapterNumber null) and not re-sent after teardown")
    @MainActor
    func bookLevelAINoteIsSentOnceAndNotDuplicated() async throws {
        // W3-NOTEBOOK replaces "the AI note create today's producer writes is
        // refused before transport". Ask's "Save to Notebook" journals a
        // book-level note (no local annotation, tag `ai-answer`), which the
        // W1-BE-NOTEBOOK POST accepts with `chapterNumber: null`
        // (BACKEND=e37a8b2, `parseNoteCreateInput` / `optionalChapterNumber`).
        // The row is the fixture shape ``FirstClassNotebookFixtures/bookLevelAINotePayload``.
        let context = try resetConfirmedCreateJournal()
        insertBookLevelAINoteFixture(in: context)
        try context.save()

        // Pass 1: offline. The request is built and carries the book-level body.
        let offlineClient = RecordingCreateClient(stubbedError: .offline)
        let offlineEngine = SyncEngine(apiClient: offlineClient, container: confirmedCreateContainer)
        await offlineEngine.drainAndWait(userId: "account-a")
        let endpoint = try #require(await offlineClient.endpoints.first)
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/notebook")
        #expect(endpoint.idempotencyKey == bookLevelAINoteMutationID)
        let body = try firstClassBodyObject(endpoint)
        #expect(body["type"] as? String == "note")
        #expect(body["chapterNumber"] is NSNull)
        #expect(body["tags"] as? [String] == ["ai-answer"])
        #expect(body["chapterId"] == nil)

        // Pass 2: the POST succeeds, then the scope is torn down mid-drain.
        let firstClient = LateReturningCreateClient(
            responseJSON: FirstClassNotebookFixtures.bookLevelNoteCreateResponse
        )
        let firstEngine = SyncEngine(apiClient: firstClient, container: confirmedCreateContainer)
        await firstEngine.triggerDrain(userId: "account-a")
        await firstClient.waitUntilFirstCallStarts()
        let stopTask = Task { await firstEngine.stop() }
        await firstClient.waitUntilCancellationIsObserved()
        await firstClient.releaseFirstCall()
        await stopTask.value
        #expect(await firstClient.callCount == 1)

        // Pass 3 (next launch): the note exists in the account; no second POST.
        let secondClient = RecordingCreateClient(
            responseJSON: FirstClassNotebookFixtures.bookLevelNoteCreateResponse
        )
        let secondEngine = SyncEngine(apiClient: secondClient, container: confirmedCreateContainer)
        await secondEngine.drainAndWait(userId: "account-a")
        #expect(await secondClient.callCount == 0)
        #expect(fetchBookLevelAINoteMutation(from: ModelContext(confirmedCreateContainer)) == nil)
    }

    @Test("an AI create the server never answered is still sent on the next pass")
    @MainActor
    func unansweredAINotebookCreateIsRetriedExactlyOnce() async throws {
        let context = try resetConfirmedCreateJournal()
        insertAINotebookCreateFixture(in: context)
        try context.save()

        let failingClient = RecordingCreateClient(stubbedError: .offline)
        let engine = SyncEngine(apiClient: failingClient, container: confirmedCreateContainer)
        await engine.drainAndWait(userId: "account-a")

        // Offline is retryable, so the pass spends its attempts; the point here is
        // that it was sent at all and that nothing was recorded as confirmed.
        #expect(await failingClient.callCount > 0)
        let afterFailure = ModelContext(confirmedCreateContainer)
        #expect(fetchAINotebookCreateMutation(from: afterFailure)?.status == .failed)

        let retryClient = RecordingCreateClient(responseJSON: #"{"entry":{"id":"highlight:entry-ai-retry"}}"#)
        let retryEngine = SyncEngine(apiClient: retryClient, container: confirmedCreateContainer)
        await retryEngine.drainAndWait(userId: "account-a")

        #expect(await retryClient.callCount == 1)
        let settled = ModelContext(confirmedCreateContainer)
        #expect(fetchAINotebookCreateMutation(from: settled) == nil)
    }
}

// MARK: - Clients

/// Records every call and answers immediately.
private actor RecordingCreateClient: APIClientProtocol {
    private(set) var callCount = 0
    private(set) var endpoints: [Endpoint] = []
    private let stubbedError: AppError?
    private let responseJSON: String

    init(stubbedError: AppError? = nil, responseJSON: String = #"{"entry":{"id":"highlight:entry-test"}}"#) {
        self.stubbedError = stubbedError
        self.responseJSON = responseJSON
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        endpoints.append(endpoint)
        callCount += 1
        if let stubbedError { throw stubbedError }
        return try JSONDecoder().decode(T.self, from: Data(responseJSON.utf8))
    }
}

/// Holds the first call open until the test releases it, so the test can cancel
/// the drain while the request is in flight and still deliver a *successful*
/// response — the exact ordering that loses server truth.
private actor LateReturningCreateClient: APIClientProtocol {
    private(set) var callCount = 0
    private let responseJSON: String
    private var firstCallStarted = false
    private var cancellationObserved = false
    private var firstCallReleased = false
    private var firstCallContinuation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []

    init(responseJSON: String) {
        self.responseJSON = responseJSON
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        _ = endpoint
        callCount += 1
        firstCallStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }

        await withTaskCancellationHandler {
            await waitForRelease()
        } onCancel: {
            Task { await self.recordCancellation() }
        }
        return try JSONDecoder().decode(T.self, from: Data(responseJSON.utf8))
    }

    func waitUntilFirstCallStarts() async {
        guard !firstCallStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func waitUntilCancellationIsObserved() async {
        guard !cancellationObserved else { return }
        await withCheckedContinuation { cancellationWaiters.append($0) }
    }

    func releaseFirstCall() {
        firstCallReleased = true
        firstCallContinuation?.resume()
        firstCallContinuation = nil
    }

    private func waitForRelease() async {
        guard !firstCallReleased else { return }
        await withCheckedContinuation { firstCallContinuation = $0 }
    }

    private func recordCancellation() {
        cancellationObserved = true
        let waiters = cancellationWaiters
        cancellationWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

// MARK: - Journal fixture

private let confirmedCreateAnnotationID = "annotation-confirmed-create"

// swiftlint:disable:next force_try
private let confirmedCreateContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()

@MainActor
private func resetConfirmedCreateJournal() throws -> ModelContext {
    let context = confirmedCreateContainer.mainContext
    try context.delete(model: PendingMutation.self)
    try context.delete(model: LocalAnnotation.self)
    // Create receipts live in CachedKeyValue; a leftover one would mask the very
    // duplicate these tests exist to catch.
    try context.delete(model: CachedKeyValue.self)
    try context.save()
    return context
}

@MainActor
private func fetchConfirmedCreateAnnotation(from context: ModelContext) -> LocalAnnotation? {
    let annotationID = confirmedCreateAnnotationID
    let descriptor = FetchDescriptor<LocalAnnotation>(
        predicate: #Predicate { $0.annotationId == annotationID }
    )
    return try? context.fetch(descriptor).first
}

@MainActor
private func fetchConfirmedCreateMutation(from context: ModelContext) -> PendingMutation? {
    let mutationID = AnnotationMutationID.create(localAnnotationId: confirmedCreateAnnotationID)
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}

private let aiNotebookCreateMutationID = "mutation-ai-save-to-notebook"

@MainActor
private func fetchAINotebookCreateMutation(from context: ModelContext) -> PendingMutation? {
    let mutationID = aiNotebookCreateMutationID
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}

/// A `.notebookWrite` create with NO `localAnnotationId` — the `AskTheBookModel`
/// shape, in a form the deployed route can serve: a highlight carrying the
/// integer `chapterNumber` the create requires. The receipt is the only dedupe
/// available here, because there is no local annotation row to reconcile.
private struct ServableNotebookCreatePayload: Encodable {
    let bookId: String
    let chapterId: String
    let chapterNumber: Int
    let type: String
    let quote: String
    let color: String
    let anchor: Anchor

    struct Anchor: Encodable {
        let variantKey: String
        let toneKey: String
        let blockIndex: Int
        let blockType: String
        let startChar: Int
        let endChar: Int
        let snippet: String
    }
}

@MainActor
private func insertAINotebookCreateFixture(in context: ModelContext) {
    let payload = ServableNotebookCreatePayload(
        bookId: "book-a",
        chapterId: "chapter-a",
        chapterNumber: 4,
        type: "highlight",
        quote: "the thesis is …",
        color: "yellow",
        anchor: ServableNotebookCreatePayload.Anchor(
            variantKey: "medium",
            toneKey: "direct",
            blockIndex: 0,
            blockType: "paragraph",
            startChar: 0,
            endChar: 15,
            snippet: "the thesis is …"
        )
    )
    // swiftlint:disable:next force_try
    let mutation = try! PendingMutation.make(
        mutationId: aiNotebookCreateMutationID,
        userId: "account-a",
        kind: .notebookWrite,
        payload: payload
    )
    context.insert(mutation)
}

private let bookLevelAINoteMutationID = "mutation-ai-save-to-notebook-book-level"

@MainActor
private func fetchBookLevelAINoteMutation(from context: ModelContext) -> PendingMutation? {
    let mutationID = bookLevelAINoteMutationID
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}

/// Ask's "Save to Notebook" row: a book-level note with no `localAnnotationId`.
@MainActor
private func insertBookLevelAINoteFixture(in context: ModelContext) {
    context.insert(FirstClassNotebookFixtures.row(
        bookLevelAINoteMutationID,
        kind: .notebookWrite,
        payload: FirstClassNotebookFixtures.bookLevelAINotePayload
    ))
}

@MainActor
private func insertConfirmedCreateFixture(in context: ModelContext) {
    let annotation = LocalAnnotation(
        annotationId: confirmedCreateAnnotationID,
        bookId: "book-a",
        chapterId: "chapter-a",
        type: "highlight",
        anchorJSON: #"{"variantKey":"medium"}"#,
        colorRaw: "yellow",
        snippet: "text"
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
