import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import AIFeature
@testable import Persistence

// Red-team R (W3-NOTEBOOK, CL-055, Invariant 22): Ask's "Save to Notebook".
//
// With the session's account store, one tap on the sheet's action journals
// exactly one `.notebookWrite` create whose payload is the book-level note the
// W1-BE-NOTEBOOK POST accepts (`type: "note"`, `isBookLevel: true`, no
// `chapterNumber`, tags `["ai-answer"]`, no local annotation). That is the
// fixture shape `FirstClassNotebookFixtures.bookLevelAINotePayload`
// (SyncEngineTests/AnnotationJournalFixtures.swift:341-342) which
// `ConfirmedCreateDurabilityTests` "the AI note create is sent once as a
// book-level note (chapterNumber null) and not re-sent after teardown"
// dispatches as one POST /book/me/notebook (red-team S).
//
// The pin appears only after the commit returned. A failing commit leaves no
// row, no pin, and a failure the sheet shows. With no store the sheet does not
// offer the action at all.
//
// Isolation: these use the process-wide container (`SharedAITestStore`), which
// "Listening durability" also uses and counts every `PendingMutation` of across
// suspension points. So each test uses its own account, makes its only
// suspension (the question) BEFORE it writes, and deletes its own rows again
// with no suspension point in between (every suite here is main-actor isolated).
@MainActor
@Suite("AskSaveToNotebookTests", .serialized)
struct AskSaveToNotebookTests {

    private static let selection = "You do not rise to the level of your goals."

    @Test("with the session store, one tap journals exactly one notebookWrite (type note, chapterNumber null, tags [ai-answer]) and the pin appears after the commit")
    func oneTapJournalsOneBookLevelNoteThenPins() async throws {
        let account = "acct-save-\(UUID().uuidString)"
        let ctx = ModelContext(SharedAITestStore.container)
        let model = try await Self.answeredModel(account: account, context: ctx, selection: Self.selection)
        let message = try #require(model.messages.first)
        let id = message.id.uuidString

        #expect(model.canSaveToNotebook)
        let row = AskTheBookSheet.messageView(for: message, model: model)
        let save = try #require(row.onSaveToNotebook, "the sheet offers Save to Notebook when the model holds the store")
        #expect(!row.isPinned)

        var pinnedAtCommit: Bool?
        var commits = 0
        model.notebookCommit = { context in
            pinnedAtCommit = model.pinnedMessageIds.contains(id)
            commits += 1
            try context.save()
        }
        save(message)
        save(message) // a second tap on a saved answer adds nothing

        // Committed, not merely inserted: a fresh context sees only saved rows.
        let committed = ModelContext(SharedAITestStore.container)
        let rows = try committed.fetch(Self.mutations(account))
        let entries = try committed.fetchCount(Self.entries(account))
        let storedPin = AskThreadStore.loadMessages(bookId: "b-save", userId: account, context: committed).first?.isPinned
        let after = AskTheBookSheet.messageView(for: message, model: model)
        Self.cleanUp(account, ctx)

        #expect(commits == 1)
        #expect(pinnedAtCommit == false, "the pin must not appear before the commit")
        #expect(rows.count == 1)
        #expect(entries == 1)
        let journaled = try #require(rows.first)
        #expect(journaled.kind == .notebookWrite)
        #expect(journaled.status == .pending)
        #expect(journaled.userId == account)

        let payload = try JSONDecoder().decode(NotebookWritePayload.self, from: Data(journaled.payloadJSON.utf8))
        #expect(payload == NotebookWritePayload(
            bookId: "b-save",
            chapterId: "",
            type: "note",
            content: "**Q:** \(message.question)\n\n**A:** \(message.answer)",
            quote: Self.selection,
            tags: ["ai-answer"],
            isBookLevel: true
        ))
        #expect(payload.chapterNumber == nil)
        #expect(payload.localAnnotationId == nil)
        #expect(payload.entryId == nil)

        #expect(model.pinnedMessageIds == [id])
        #expect(model.notebookSaveFailedMessageId == nil)
        #expect(storedPin == true)
        #expect(after.isPinned)
        #expect(!after.saveFailed)
    }

    @Test("without a selection the journaled row has exactly the keys of the book-level fixture the engine dispatches")
    func rowMatchesTheDispatchedFixtureKeys() async throws {
        let account = "acct-save-\(UUID().uuidString)"
        let ctx = ModelContext(SharedAITestStore.container)
        let model = try await Self.answeredModel(account: account, context: ctx, selection: nil)
        let message = try #require(model.messages.first)

        AskTheBookSheet.messageView(for: message, model: model).onSaveToNotebook?(message)

        let rows = try ModelContext(SharedAITestStore.container).fetch(Self.mutations(account))
        Self.cleanUp(account, ctx)

        #expect(rows.count == 1)
        let json = try #require(rows.first?.payloadJSON)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        // FirstClassNotebookFixtures.bookLevelAINotePayload's keys
        // (SyncEngineTests/AnnotationJournalFixtures.swift:342).
        #expect(Set(object.keys) == ["bookId", "chapterId", "type", "content", "tags", "isBookLevel"])
        #expect(object["isBookLevel"] as? Bool == true)
        #expect(object["chapterNumber"] == nil)
        #expect(object["tags"] as? [String] == ["ai-answer"])
    }

    @Test("a failing save shows no pin and a failure, leaves nothing journaled, and a later tap saves once")
    func failingSaveShowsNoPinAndAFailure() async throws {
        let account = "acct-save-\(UUID().uuidString)"
        let ctx = ModelContext(SharedAITestStore.container)
        let model = try await Self.answeredModel(account: account, context: ctx, selection: Self.selection)
        let message = try #require(model.messages.first)
        let id = message.id.uuidString

        struct CommitRefused: Error {}
        model.notebookCommit = { _ in throw CommitRefused() }
        AskTheBookSheet.messageView(for: message, model: model).onSaveToNotebook?(message)

        let failedRow = AskTheBookSheet.messageView(for: message, model: model)
        let pinnedAfterFailure = model.pinnedMessageIds
        let failure = model.notebookSaveFailedMessageId
        // Rolled back: not even the model's own context still holds the inserts.
        let pendingInContext = try ctx.fetchCount(Self.mutations(account))
        let entriesInContext = try ctx.fetchCount(Self.entries(account))
        let committedAfterFailure = try ModelContext(SharedAITestStore.container).fetchCount(Self.mutations(account))
        let storedPin = AskThreadStore.loadMessages(bookId: "b-save", userId: account, context: ctx).first?.isPinned

        // The user taps again once the store accepts writes.
        model.notebookCommit = { try $0.save() }
        failedRow.onSaveToNotebook?(message)
        let committedAfterRetry = try ModelContext(SharedAITestStore.container).fetchCount(Self.mutations(account))
        let failureAfterRetry = model.notebookSaveFailedMessageId
        let pinnedAfterRetry = model.pinnedMessageIds
        Self.cleanUp(account, ctx)

        #expect(pinnedAfterFailure.isEmpty)
        #expect(failure == id)
        #expect(!failedRow.isPinned)
        #expect(failedRow.saveFailed, "the sheet shows the failure on that answer")
        #expect(failedRow.onSaveToNotebook != nil, "the action stays offered so the user can try again")
        #expect(pendingInContext == 0)
        #expect(entriesInContext == 0)
        #expect(committedAfterFailure == 0)
        #expect(storedPin == false)

        #expect(committedAfterRetry == 1)
        #expect(failureAfterRetry == nil)
        #expect(pinnedAfterRetry == [id])
    }

    @Test("with no store the action is not offered and nothing is pinned")
    func noStoreOffersNoAction() async throws {
        let repository = FakeAIRepository(delay: 0, accountID: "acct-save-none-\(UUID().uuidString)")
        let model = AskTheBookModel(
            bookId: "b-save",
            repository: repository,
            consent: TestConsent.granted(for: repository)
        )
        model.inputText = "What is the 1% rule?"
        await model.sendQuestion()
        let message = try #require(model.messages.first)

        #expect(!model.canSaveToNotebook)
        let row = AskTheBookSheet.messageView(for: message, model: model)
        #expect(row.onSaveToNotebook == nil)
        model.saveToNotebook(message)
        #expect(model.pinnedMessageIds.isEmpty)
    }

    // MARK: - W6-HONEST-SURFACES: the pin claims only what is known (V3-06, OWNER_DECISIONS §K)

    // The journaled `.notebookWrite` has no server acknowledgement this app can
    // read (no acknowledgement subject, no lasting receipt), so the confirmed
    // "Saved to Notebook" half is DEFERRED (PARENT RULING S63 (b)) and every
    // pin reads "Saved on this device". These read the text the REAL
    // `AskMessageView.body` builds for the sheet's own row.

    @Test("a journaled, unconfirmed save reads Saved on this device")
    func journaledUnconfirmedSaveReadsSavedOnThisDevice() async throws {
        let account = "acct-save-\(UUID().uuidString)"
        let ctx = ModelContext(SharedAITestStore.container)
        let model = try await Self.answeredModel(account: account, context: ctx, selection: nil)
        let message = try #require(model.messages.first)

        let before = Self.drawnText(AskTheBookSheet.messageView(for: message, model: model))
        AskTheBookSheet.messageView(for: message, model: model).onSaveToNotebook?(message)
        let rows = try ModelContext(SharedAITestStore.container).fetch(Self.mutations(account))
        let after = Self.drawnText(AskTheBookSheet.messageView(for: message, model: model))
        Self.cleanUp(account, ctx)

        #expect(!before.contains("Saved on this device") && !before.contains("Saved to Notebook"), "nothing is pinned before the save")
        #expect(rows.count == 1 && rows.first?.status == .pending, "the save is journaled, not confirmed")
        #expect(after.contains("Saved on this device"), "the pin must say where the answer is saved: \(after)")
        #expect(!after.contains("Saved to Notebook"), "no server confirmation exists: the pin must not claim the notebook")
    }

    @Test("a refused save never reads Saved to Notebook")
    func refusedSaveNeverReadsSavedToNotebook() async throws {
        let account = "acct-save-\(UUID().uuidString)"
        let ctx = ModelContext(SharedAITestStore.container)
        let model = try await Self.answeredModel(account: account, context: ctx, selection: Self.selection)
        let message = try #require(model.messages.first)

        AskTheBookSheet.messageView(for: message, model: model).onSaveToNotebook?(message)
        // The server refused the row: the engine parks it, out of the send queue.
        let row = try #require(try ctx.fetch(Self.mutations(account)).first)
        row.statusRaw = MutationStatus.quarantined.rawValue
        try ctx.save()
        let parked = Self.drawnText(AskTheBookSheet.messageView(for: message, model: model))
        // And once the row is gone: absence is not confirmation.
        ctx.delete(row)
        try ctx.save()
        let gone = Self.drawnText(AskTheBookSheet.messageView(for: message, model: model))
        Self.cleanUp(account, ctx)

        #expect(!parked.contains("Saved to Notebook"), "a refused write is not in the notebook")
        #expect(!gone.contains("Saved to Notebook"), "a row's absence is not a server confirmation")
        #expect(parked.contains("Saved on this device") && gone.contains("Saved on this device"))
    }

    /// Every `Text` the view's body builds, verbatim or by key (accessibility labels included).
    private static func drawnText(_ view: AskMessageView) -> [String] {
        texts(in: view.body)
    }

    private static func texts(in value: Any, depth: Int = 0) -> [String] {
        guard depth < 60 else { return [] }
        if let text = value as? Text {
            guard let storage = Mirror(reflecting: text).descendant("storage"),
                  let payload = Mirror(reflecting: storage).children.first else { return [] }
            if let verbatim = payload.value as? String { return [verbatim] }
            if let key = Mirror(reflecting: payload.value).descendant("key", "key") as? String { return [key] }
            return []
        }
        return Mirror(reflecting: value).children.flatMap { texts(in: $0.value, depth: depth + 1) }
    }

    // MARK: - Helpers

    /// A model on the shared store for `account`, with one completed answer.
    private static func answeredModel(
        account: String,
        context: ModelContext,
        selection: String?
    ) async throws -> AskTheBookModel {
        let repository = FakeAIRepository(delay: 0, accountID: account)
        let model = AskTheBookModel(
            bookId: "b-save",
            bookTitle: "Atomic Habits",
            repository: repository,
            selectionContext: selection,
            modelContext: context,
            consent: TestConsent.granted(for: repository)
        )
        model.inputText = "What is the 1% rule?"
        await model.sendQuestion()
        return model
    }

    private static func mutations(_ account: String) -> FetchDescriptor<PendingMutation> {
        FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.userId == account })
    }

    private static func entries(_ account: String) -> FetchDescriptor<CachedNotebookEntry> {
        FetchDescriptor<CachedNotebookEntry>(predicate: #Predicate { $0.userId == account })
    }

    /// Removes this account's rows synchronously, before the test next suspends.
    private static func cleanUp(_ account: String, _ ctx: ModelContext) {
        try? ctx.delete(model: PendingMutation.self, where: #Predicate { $0.userId == account })
        try? ctx.delete(model: CachedNotebookEntry.self, where: #Predicate { $0.userId == account })
        try? ctx.delete(model: CachedAskThread.self, where: #Predicate { $0.userId == account })
        try? ctx.save()
    }
}
