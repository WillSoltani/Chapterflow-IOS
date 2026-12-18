import Foundation
import Testing
import SwiftData
import os
import CoreKit
import Models
import Networking
@testable import AIFeature
@testable import Persistence

// Stream shapes follow the deployed Ask route
// (`~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts`): tokens
// :226-228 / :300-305, done :231-232 / :309-311, error event :336-341 (no done).

/// An ``AIRepository`` whose stream the test drives step by step.
final class GatedAIRepository: AIRepository, @unchecked Sendable {
    nonisolated let accountID = "gated-account"
    nonisolated let consentNamespace = "account-v1-gated"
    nonisolated let historyContainer: ModelContainer? = nil

    private let continuations = OSAllocatedUnfairLock(initialState: [AsyncThrowingStream<AskStreamUpdate, any Error>.Continuation]())

    var callCount: Int { continuations.withLock { $0.count } }

    /// The stream of the latest call.
    func send(_ update: AskStreamUpdate) {
        _ = continuations.withLock { $0.last?.yield(update) }
    }

    func finish(throwing error: (any Error)? = nil) {
        continuations.withLock { $0.last?.finish(throwing: error) }
    }

    func askBook( // swiftlint:disable:this function_parameter_count
        bookId: String,
        question: String,
        selectionContext: String?,
        tone: String?,
        chapterNumber: Int?,
        history: [AskConversationTurn]?
    ) -> AsyncThrowingStream<AskStreamUpdate, any Error> {
        let (stream, continuation) = AsyncThrowingStream<AskStreamUpdate, any Error>.makeStream()
        continuations.withLock { $0.append(continuation) }
        return stream
    }

    func depthRecommendation(bookId: String) async throws -> DepthRecommendation { FakeAIRepository.sampleDepthRecommendation }
}

/// Red-team F (CL-006 terminal rules, Invariant 3): partial text grows while the
/// answer streams; only `done` makes it a message; an `error` event, a close
/// without `done` and a cancellation never append it, persist it, or send it back
/// as history.
@MainActor
@Suite("AskTheBookModelStreamTests")
struct AskTheBookModelStreamTests {

    @Test("the answer grows token by token and becomes a message only on done")
    func partialTextGrowsThenCompletes() async throws {
        let repository = GatedAIRepository()
        let model = AskTheBookModel(bookId: "b-stream", repository: repository, consent: TestConsent.granted(for: repository))
        model.inputText = "What is a habit loop?"

        model.submit()
        #expect(await eventually { repository.callCount == 1 && model.phase == .asking })
        #expect(model.askingQuestion == "What is a habit loop?")
        #expect(model.inputText.isEmpty)

        repository.send(.token("In Chapter 3, "))
        #expect(await eventually { model.streamingAnswer == "In Chapter 3, " })
        #expect(model.messages.isEmpty, "partial text is never a message")

        repository.send(.token("cue, craving, response, reward."))
        #expect(await eventually { model.streamingAnswer == "In Chapter 3, cue, craving, response, reward." })
        #expect(model.phase == .asking)
        #expect(model.messages.isEmpty)

        repository.send(.done)
        repository.finish()
        #expect(await eventually { model.phase == .idle })
        #expect(model.messages.map(\.answer) == ["In Chapter 3, cue, craving, response, reward."])
        #expect(model.streamingAnswer == nil)
        #expect(model.askingQuestion == nil)
    }

    @Test(
        "an error event, a close without done and a cancellation never append or send the partial answer as history",
        arguments: ["error event", "close without done", "cancellation"]
    )
    func failedAttemptsLeaveNoTrace(ending: String) async throws {
        let failing: ScriptedAIRepository.Script = switch ending {
        case "error event": .fail(["Partial "], AskStreamFailure.serverError(message: DeployedAsk.errorMessage))
        case "close without done": .closeWithoutDone(["Partial "])
        default: .fail(["Partial "], CancellationError())
        }
        let repository = ScriptedAIRepository([.answer(["First answer."]), failing, .answer(["Third answer."])])
        let model = AskTheBookModel(bookId: "b-stream", repository: repository, consent: TestConsent.granted(for: repository))

        model.inputText = "First"
        await model.sendQuestion()
        model.inputText = "Second"
        await model.sendQuestion()

        #expect(model.messages.map(\.answer) == ["First answer."], "\(ending): nothing appended")
        #expect(model.streamingAnswer == nil, "\(ending): no partial text left on screen")
        #expect(model.inputText == "Second", "\(ending): the question is kept")

        model.inputText = "Third"
        await model.sendQuestion()

        let history = try #require(repository.calls.last?.history)
        #expect(!history.contains { $0.content.contains("Partial") }, "\(ending): partial text never sent as history")
        #expect(history.map(\.content) == ["First", "First answer."])
        #expect(model.messages.map(\.answer) == ["First answer.", "Third answer."])
    }

    @Test("tokens after done are ignored and done appends exactly once")
    func doneAppendsOnce() async throws {
        let repository = GatedAIRepository()
        let model = AskTheBookModel(bookId: "b-stream", repository: repository, consent: TestConsent.granted(for: repository))
        model.inputText = "Q"
        model.submit()
        #expect(await eventually { repository.callCount == 1 })

        repository.send(.token("Whole."))
        repository.send(.done)
        repository.send(.token(" Stray."))
        repository.send(.done)
        repository.finish()

        #expect(await eventually { model.phase == .idle })
        #expect(model.messages.map(\.answer) == ["Whole."])
    }

    @Test("a done with no text is not shown as an answer")
    func emptyDoneIsIncomplete() async {
        let repository = ScriptedAIRepository([.answer([])])
        let model = AskTheBookModel(bookId: "b-stream", repository: repository, consent: TestConsent.granted(for: repository))
        model.inputText = "Q"

        await model.sendQuestion()

        #expect(model.messages.isEmpty)
        #expect(model.phase == .error(AskStreamFailure.incomplete.errorDescription ?? ""))
        #expect(model.inputText == "Q")
    }
}

/// Red-team O (CR2-networking-auth-core-11, AIFeature half): cancellation is not
/// an error. The model goes back to its pre-send state with the question kept and
/// renders no text.
@MainActor
@Suite("AskCancellationTests")
struct AskCancellationTests {

    private static func assertPreSendState(_ model: AskTheBookModel, question: String, _ label: String) {
        #expect(model.phase == .idle, "\(label)")
        #expect(model.inputText == question, "\(label)")
        #expect(model.messages.isEmpty, "\(label)")
        #expect(model.streamingAnswer == nil, "\(label)")
        #expect(model.askingQuestion == nil, "\(label)")
        #expect(model.failedQuestion == nil, "\(label)")
    }

    @Test("cancelling the send task leaves phase idle, no CancellationError text, the question kept")
    func cancellingTheSendTask() async throws {
        let repository = ScriptedAIRepository([.hang(["Half an ans"])])
        let model = AskTheBookModel(bookId: "b-cancel", repository: repository, consent: TestConsent.granted(for: repository))
        model.inputText = "What is identity-based change?"

        model.submit()
        #expect(await eventually { model.streamingAnswer == "Half an ans" })
        model.cancelInFlight()
        #expect(await eventually { model.phase == .idle })

        Self.assertPreSendState(model, question: "What is identity-based change?", "cancelInFlight")
        #expect(!"\(model.phase)".contains("CancellationError"))
    }

    @Test("an outer task cancelled mid-stream is cancellation, not an error")
    func outerTaskCancellation() async throws {
        let repository = ScriptedAIRepository([.hang(["Half"])])
        let model = AskTheBookModel(bookId: "b-cancel", repository: repository, consent: TestConsent.granted(for: repository))
        model.inputText = "Q?"

        let task = Task { await model.sendQuestion() }
        #expect(await eventually { model.streamingAnswer == "Half" })
        task.cancel()
        await task.value

        Self.assertPreSendState(model, question: "Q?", "outer task")
    }

    @Test(
        "CancellationError and URLError.cancelled from the repository never render text",
        arguments: [0, 1]
    )
    func cancellationErrorsFromTheRepository(kind: Int) async {
        let error: any Error & Sendable = kind == 0 ? CancellationError() : URLError(.cancelled)
        let repository = ScriptedAIRepository([.fail([], error)])
        let model = AskTheBookModel(bookId: "b-cancel", repository: repository, consent: TestConsent.granted(for: repository))
        model.inputText = "Q?"

        await model.sendQuestion()

        Self.assertPreSendState(model, question: "Q?", "kind \(kind)")
    }

    @Test("the user's newer text is not overwritten by a cancelled question")
    func newerTextSurvivesCancellation() async {
        let repository = ScriptedAIRepository([.hang([])])
        let model = AskTheBookModel(bookId: "b-cancel", repository: repository, consent: TestConsent.granted(for: repository))
        model.inputText = "First"
        model.submit()
        #expect(await eventually { model.phase == .asking })

        model.inputText = "Something newer"
        model.cancelInFlight()
        #expect(await eventually { model.phase == .idle })

        #expect(model.inputText == "Something newer")
    }
}

/// Red-team S (Invariant 15): chips come only from chapters the final answer text
/// itself cites, the way the route's prompt asks for them (route.ts:290), and only
/// within the book's chapter count when it is known.
@Suite("AskCitationsTests")
struct AskCitationsTests {

    @Test("'In Chapter 3 … [Ch. 5]' with 12 chapters yields [3, 5]")
    func citesBothForms() {
        #expect(AskCitations.chapters(in: "In Chapter 3, Clear argues this. See [Ch. 5].", chapterCount: 12) == [3, 5])
    }

    @Test("'Chapter 40' with 12 chapters yields []")
    func outOfRangeIsDropped() {
        #expect(AskCitations.chapters(in: "As Chapter 40 says…", chapterCount: 12).isEmpty)
    }

    @Test("no reference yields []")
    func noReference() {
        #expect(AskCitations.chapters(in: "Habits compound. Each choice is a vote.", chapterCount: 12).isEmpty)
        #expect(AskCitations.chapters(in: "", chapterCount: nil).isEmpty)
    }

    @Test("repeats keep first-cited order; lower case, 'Ch 7' and an unknown chapter count are read")
    func ordering() {
        let text = "chapter 7 builds on [Ch. 2]; Chapter 7 again, and Ch 2 (Chapter 0 is not a chapter)."
        #expect(AskCitations.chapters(in: text, chapterCount: nil) == [7, 2])
        #expect(AskCitations.chapters(in: text, chapterCount: 5) == [2])
    }

    @Test("words that merely contain 'ch' and decimals are not citations")
    func notCitations() {
        #expect(AskCitations.chapters(in: "Which 3 habits? Each 4 days. Chapter 3.5 of the guide.", chapterCount: nil).isEmpty)
    }

    @Test("the model's message carries exactly the cited chapters")
    @MainActor
    func modelUsesTheExtractor() async {
        let repository = ScriptedAIRepository([.answer(["In Chapter 3 he says it; ", "[Ch. 15] disagrees; [Ch. 5] agrees."])])
        let model = AskTheBookModel(
            bookId: "b-cite", repository: repository, chapterCount: 12, consent: TestConsent.granted(for: repository)
        )
        model.inputText = "Q"

        await model.sendQuestion()

        #expect(model.messages.first?.citations == [3, 5])
    }
}

// MARK: - Account-store tests

// These write to the process-wide in-memory container (`SharedAITestStore`),
// which the serialized "Ask persistence" and "Listening durability" suites also
// use, in parallel with these. So these never call `freshContext()` (which
// deletes every row of the shared tables), never insert a `PendingMutation`
// (which "Listening durability" counts), use their own account ids, count only
// their own rows, and check the store with no suspension point after the write
// they check (every suite here is main-actor isolated).

/// Red-team F (persistence half): only a completed answer reaches the store.
@MainActor
@Suite("AskStreamPersistenceTests")
struct AskStreamPersistenceTests {

    @Test("done persists the exchange exactly once; failed and cancelled attempts persist nothing")
    func onlyCompletedAnswersPersist() async throws {
        let ctx = ModelContext(SharedAITestStore.container)
        let account = "acct-persist-\(UUID().uuidString)"
        let repository = ScriptedAIRepository(
            [
                .fail(["Partial"], AskStreamFailure.serverError(message: DeployedAsk.errorMessage)),
                .closeWithoutDone(["Partial"]),
                .fail(["Partial"], CancellationError()),
                .answer(["Kept."]),
            ],
            accountID: account
        )
        let model = AskTheBookModel(
            bookId: "b-persist",
            repository: repository,
            modelContext: ctx,
            consent: TestConsent.granted(for: repository)
        )

        for question in ["Q1", "Q2", "Q3"] {
            model.inputText = question
            await model.sendQuestion()
            #expect(AskThreadStore.loadMessages(bookId: "b-persist", userId: account, context: ctx).isEmpty, "\(question)")
        }
        model.inputText = "Q4"
        await model.sendQuestion()

        let stored = AskThreadStore.loadMessages(bookId: "b-persist", userId: account, context: ctx)
        #expect(stored.map(\.answer) == ["Kept."])
        #expect(stored.map(\.question) == ["Q4"])
        let reopened = AskTheBookModel(bookId: "b-persist", repository: repository, modelContext: ctx)
        #expect(reopened.messages.map(\.answer) == ["Kept."])
    }

    @Test("dismissing the sheet mid-stream cancels, persists nothing and shows nothing")
    func dismissMidStreamPersistsNothing() async throws {
        let ctx = ModelContext(SharedAITestStore.container)
        let account = "acct-dismiss-\(UUID().uuidString)"
        let repository = ScriptedAIRepository([.hang(["Half"])], accountID: account)
        let model = AskTheBookModel(
            bookId: "b-dismiss",
            repository: repository,
            modelContext: ctx,
            consent: TestConsent.granted(for: repository)
        )
        model.inputText = "Q?"
        model.submit()
        #expect(await eventually { model.streamingAnswer == "Half" })

        model.cancelInFlight() // what AskTheBookSheet's onDisappear calls
        #expect(await eventually { model.phase == .idle })

        #expect(AskThreadStore.loadMessages(bookId: "b-dismiss", userId: account, context: ctx).isEmpty)
        #expect(model.streamingAnswer == nil)
        #expect(model.messages.isEmpty)
    }
}

/// Red-team R (Invariant 32): the production sheet offers no Save to Notebook
/// when there is no store to save into, so a full Ask cycle enqueues no
/// `.notebookWrite`. W3-NOTEBOOK Invariant 22 re-enabled the action for a model
/// that holds the account store (that half is `AskSaveToNotebookTests`), so this
/// case now builds the model with no store (W3-NOTEBOOK: construction only).
@MainActor
@Suite("AskNotebookWithdrawalTests")
struct AskNotebookWithdrawalTests {

    @Test("the production-composed sheet passes no save action and a full ask cycle inserts no PendingMutation")
    func productionSheetNeverSavesToNotebook() async throws {
        let ctx = ModelContext(SharedAITestStore.container)
        let account = "acct-notebook-\(UUID().uuidString)"
        let repository = FakeAIRepository(delay: 0, accountID: account)
        let model = AskTheBookModel(
            bookId: "b-notebook",
            bookTitle: "Atomic Habits",
            repository: repository,
            consent: TestConsent.granted(for: repository)
        )
        model.inputText = "What is the 1% rule?"
        await model.sendQuestion()
        let message = try #require(model.messages.first)

        let row = AskTheBookSheet.messageView(for: message, model: model)
        #expect(row.onSaveToNotebook == nil)
        #expect(row.shareText == model.shareText(for: message), "Copy and Share keep working")
        row.onSaveToNotebook?(message) // what a long-press "Save to Notebook" would do

        let mutations = FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.userId == account })
        let entries = FetchDescriptor<CachedNotebookEntry>(predicate: #Predicate { $0.userId == account })
        #expect(try ctx.fetchCount(mutations) == 0)
        #expect(try ctx.fetchCount(entries) == 0)
        #expect(model.pinnedMessageIds.isEmpty)
    }
}
