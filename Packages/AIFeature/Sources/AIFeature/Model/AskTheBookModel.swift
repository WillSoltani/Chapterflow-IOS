import Foundation
import Observation
import SwiftData
import CoreKit
import Models
import Networking
import Persistence
import OSLog

private let log = Logger(subsystem: "com.chapterflow.ai", category: "AskTheBookModel")

/// The phase the "Ask the book" sheet is in.
public enum AskPhase: Equatable {
    /// Ready for input.
    case idle
    /// A question is in flight; ``AskTheBookModel/streamingAnswer`` grows as tokens arrive.
    case asking
    /// A short burst limit (429 without a daily-cap code). Retryable;
    /// `resetsAt` comes from `Retry-After` when the server sent one.
    case rateLimited(resetsAt: Date?)
    /// The daily question cap (429 `question_limit`), with or without `Retry-After`
    /// (V8-02: the campaign backend sends one, production does not). Not retryable.
    /// `message` is the server's own text; `resetsAt` is the next 00:00 UTC (the
    /// route's day key, `ask/route.ts:105` at backend `220cc8ae`).
    case dailyLimit(message: String, resetsAt: Date)
    /// A failure a new attempt may fix (an SSE `error` event, a stream that
    /// stopped, a timeout, a 5xx). `message` is user-facing.
    case error(String)
    /// A failure no retry can fix (400 `invalid_question`, 404 `book_not_found`,
    /// a 402 or any other 403 refusal). `message` is user-facing.
    case refused(String)
    /// The device has no network connection. Retryable.
    case offline
    /// 403 `book_not_accessible` (V8-01): not retryable. `route` is the way forward the
    /// host offered when the 403 arrived (``AskTheBookModel/accessRoute``); `nil` shows
    /// the copy with no button.
    case notAccessible(route: AskAccessRoute.Kind?)

    /// Whether **Try again** is offered: only where a new attempt could succeed.
    public var isRetryable: Bool {
        switch self {
        case .rateLimited, .error, .offline: return true
        case .idle, .asking, .dailyLimit, .refused, .notAccessible: return false
        }
    }
}

/// Observable view model for the "Ask the book" chat sheet.
///
/// Owns the message thread for one book. A question streams over the deployed
/// SSE route (CL-006): ``streamingAnswer`` grows token by token, and only a
/// `done` turns it into a completed ``AskMessage``, which is then persisted to
/// the account's SwiftData store. A partial answer is never persisted, never sent
/// back as history and never shown as complete.
///
/// - Consent (NL-app-store-submission-07): until the account has agreed to the
///   AI-processing disclosure, a send makes **no** repository call; it asks for
///   the disclosure instead. **Agree** records consent and sends that question
///   once; **Not now** sends nothing and keeps the question.
/// - Keeping the question (CL-123): after any failure the typed question is back
///   in ``inputText`` (unless the user has typed something else since), and
///   ``retry()`` sends exactly that question once, only for a retryable failure.
/// - Cancellation (CR2-networking-auth-core-11): a cancelled send returns to the
///   pre-send state with the question kept and renders no text.
@Observable
@MainActor
public final class AskTheBookModel: Identifiable {

    /// The route's question limit, in UTF-16 code units like the route's
    /// JavaScript `.length` (`route.ts:46-49`).
    public static let maxQuestionLength = 500

    // MARK: - State

    /// Current UI phase.
    public private(set) var phase: AskPhase = .idle

    /// The completed exchanges of this book's thread, oldest first.
    /// Seeded from the SwiftData store on init; appended only on `done`.
    public private(set) var messages: [AskMessage] = []

    /// The text currently in the input field.
    public var inputText: String = ""

    /// The set of message IDs that have been pinned/saved to the notebook.
    public private(set) var pinnedMessageIds: Set<String> = []

    /// The question in flight, while ``phase`` is ``AskPhase/asking``.
    public private(set) var askingQuestion: String?

    /// The answer text received so far for the question in flight. It is
    /// incomplete by definition and is cleared when the attempt ends: on `done` it
    /// becomes a message, on any failure it is dropped.
    public private(set) var streamingAnswer: String?

    /// The exact question of the last failed attempt, which ``retry()`` resends.
    public private(set) var failedQuestion: String?

    /// `true` while the AI-processing disclosure must be shown before anything is sent.
    public private(set) var isDisclosurePresented = false

    // MARK: - Configuration

    /// The book this model is asking about.
    public let bookId: String

    /// Optional book title used for copy/share attribution.
    public let bookTitle: String?

    /// Immutable account authority used for thread and outbox keying.
    public let accountID: String

    /// Optional highlighted passage shown as a context chip. It never reaches the
    /// server: the deployed route never reads `context` (`route.ts:46-113`) and the
    /// request body has no key for it. A passage reaches the server only when the
    /// host quotes it into the question the user sends.
    public let selectionContext: String?

    /// The reader's tone preference. It never reaches the server: the route never
    /// reads `tone`, and the request body has no key for it.
    public let tone: String?

    /// The chapter the user is asking from, sent as the body's integer
    /// `chapterNumber` (`route.ts:113`) on every ask this model makes: the first
    /// question, follow-ups and resends. `nil` (Book Detail) sends no key.
    public let chapterNumber: Int?

    /// The book's chapter count when known; citation chips outside `1...chapterCount`
    /// are not shown.
    public let chapterCount: Int?

    // MARK: - Navigation callback

    /// Called when the user taps a citation chip to jump to that chapter.
    public var onJumpToChapter: ((Int) -> Void)?

    /// The host's way forward for a 403 `book_not_accessible`, read when that 403
    /// arrives (V8-01). Book Detail sets it; the reader's host leaves it `nil`.
    public var accessRoute: (@MainActor () -> AskAccessRoute?)?
    /// The route read when the last 403 `book_not_accessible` arrived.
    var offeredAccessRoute: AskAccessRoute?

    // MARK: - Private

    private let repository: any AIRepository
    private let consent: AIProcessingConsent
    /// SwiftData context for thread persistence: the caller's, else one on the
    /// repository's account container. Nil → in-memory only (previews/tests).
    private let modelContext: ModelContext?
    private let now: @Sendable () -> Date
    private let timeZone: TimeZone
    private let locale: Locale
    /// The question waiting for the disclosure's answer.
    private var questionAwaitingConsent: String?
    /// The sends, retries and agreements the sheet started and that have not
    /// finished, so leaving the sheet can cancel them.
    private var inFlight: [UUID: Task<Void, Never>] = [:]

    // MARK: - Init

    /// - Parameters:
    ///   - selectionContext: Shown as a context chip and kept with each message;
    ///     never sent (see ``selectionContext``).
    ///   - tone: Kept for callers that hold one; never sent (see ``tone``).
    ///   - chapterNumber: The chapter being asked from; it rides every ask
    ///     (see ``chapterNumber``). Defaults to none.
    ///   - modelContext: Where the thread is kept. `nil` (production) uses a
    ///     context on the repository's ``AIRepository/historyContainer``, the
    ///     signed-in account's store (CL-124); with neither, the thread lives in
    ///     memory only.
    ///   - consent: The durable AI-processing consent store; production uses the
    ///     standard suite, keyed by the repository's ``AIRepository/consentNamespace``.
    ///   - now, timeZone, locale: Injected for the daily-limit reset time.
    public init(
        bookId: String,
        bookTitle: String? = nil,
        repository: any AIRepository,
        selectionContext: String? = nil,
        tone: String? = nil,
        chapterCount: Int? = nil,
        chapterNumber: Int? = nil,
        modelContext: ModelContext? = nil,
        consent: AIProcessingConsent = AIProcessingConsent(),
        now: @escaping @Sendable () -> Date = { Date() },
        timeZone: TimeZone = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) {
        self.bookId = bookId
        self.accountID = repository.accountID
        self.bookTitle = bookTitle
        self.repository = repository
        self.selectionContext = selectionContext
        self.tone = tone
        self.chapterCount = chapterCount
        self.chapterNumber = chapterNumber
        self.modelContext = modelContext ?? repository.historyContainer.map { ModelContext($0) }
        self.consent = consent
        self.now = now
        self.timeZone = timeZone
        self.locale = locale
        loadPersistedThread()
    }

    // MARK: - Actions

    /// Sends the trimmed ``inputText`` as a question and streams the answer.
    ///
    /// Does nothing for an empty or over-long question, while a question is in
    /// flight, while the disclosure is up, or during a daily limit. Without
    /// consent it makes no repository call and presents the disclosure instead.
    public func sendQuestion() async {
        let question = trimmedInput
        guard !question.isEmpty,
              question.utf16.count <= Self.maxQuestionLength,
              phase != .asking,
              !isDisclosurePresented,
              !isDailyLimited else { return }
        guard consent.isGranted(forAccount: repository.consentNamespace) else {
            questionAwaitingConsent = question
            isDisclosurePresented = true
            return
        }
        await ask(question)
    }

    /// Resends the last failed question, once, when the failure is retryable.
    public func retry() async {
        guard phase.isRetryable, let question = failedQuestion,
              !isDisclosurePresented,
              consent.isGranted(forAccount: repository.consentNamespace) else { return }
        await ask(question)
    }

    /// The sheet's send button: starts ``sendQuestion()`` in a task that leaving
    /// the sheet can cancel (``cancelInFlight()``).
    public func submit() {
        start { await $0.sendQuestion() }
    }

    /// The sheet's **Try again** button (see ``retry()``).
    public func retryTapped() {
        start { await $0.retry() }
    }

    /// Cancels the question in flight (the sheet is going away). The request is
    /// cancelled, nothing is persisted, and the question is kept.
    public func cancelInFlight() {
        inFlight.values.forEach { $0.cancel() }
    }

    /// **Agree** on the disclosure: records consent for this account, then sends
    /// the question that was waiting, exactly once.
    public func agreeToAIProcessing() async {
        guard isDisclosurePresented else { return }
        consent.grant(forAccount: repository.consentNamespace)
        isDisclosurePresented = false
        guard let question = questionAwaitingConsent else { return }
        questionAwaitingConsent = nil
        guard consent.isGranted(forAccount: repository.consentNamespace) else {
            log.error("AskTheBookModel: consent was not recorded (empty account namespace); nothing sent")
            return
        }
        await ask(question)
    }

    /// The disclosure's **Agree** button (see ``agreeToAIProcessing()``).
    public func agreeTapped() {
        start { await $0.agreeToAIProcessing() }
    }

    /// **Not now** on the disclosure (or swiping it away): sends nothing and
    /// leaves the question in the input.
    public func declineAIProcessing() {
        isDisclosurePresented = false
        questionAwaitingConsent = nil
    }

    /// Triggers the chapter-jump callback.
    public func jumpToChapter(_ number: Int) {
        onJumpToChapter?(number)
    }

    /// Whether **Save to Notebook** can be offered: only when the model holds the
    /// signed-in account's store (its own context, or one on the repository's
    /// ``AIRepository/historyContainer``, which production passes). With no store
    /// there is nowhere to journal the note, so the sheet does not offer it.
    public var canSaveToNotebook: Bool { modelContext != nil }

    /// The answer whose last **Save to Notebook** did not commit, so the sheet can
    /// say so on that answer. Cleared by the next attempt.
    public private(set) var notebookSaveFailedMessageId: String?

    /// Commits the save's inserts. A seam so a test can make the commit fail;
    /// production saves the context.
    @ObservationIgnored
    var notebookCommit: (ModelContext) throws -> Void = { try $0.save() }

    /// Saves an answer to the user's notebook as a book-level note (CL-055).
    ///
    /// Journals exactly one ``MutationKind/notebookWrite`` create: a
    /// ``NotebookWritePayload`` of `type` `note`, `isBookLevel` `true`, no
    /// `chapterNumber`, tags `["ai-answer"]`, the question and answer as content
    /// and the selection as `quote`. The SyncEngine sends it to the account; until
    /// the server confirms it the row is still owed. A ``CachedNotebookEntry`` is
    /// kept beside it in the same commit.
    ///
    /// The answer is pinned only after the commit returned. If the commit throws,
    /// the inserts are rolled back, nothing is pinned, and
    /// ``notebookSaveFailedMessageId`` names the answer. Does nothing without a
    /// store (``canSaveToNotebook``) or for an answer already pinned.
    public func saveToNotebook(_ message: AskMessage) {
        let messageId = message.id.uuidString
        guard let context = modelContext, !pinnedMessageIds.contains(messageId) else { return }
        notebookSaveFailedMessageId = nil

        let content = buildNotebookContent(question: message.question, answer: message.answer)
        let now = ISO8601DateFormatter().string(from: Date())
        let domain = NotebookEntry(
            entryId: UUID().uuidString,
            bookId: bookId,
            chapterId: nil,
            type: .note,
            content: content,
            quote: message.selectionContext,
            createdAt: now,
            updatedAt: now,
            bookTitle: bookTitle,
            tags: ["ai-answer"]
        )
        // The W1 book-level note create (`chapterNumber: null`); `chapterId` is
        // the payload's required string, which a book-level note leaves empty.
        let payload = NotebookWritePayload(
            bookId: bookId,
            chapterId: "",
            type: NotebookEntryType.note.rawValue,
            content: content,
            quote: message.selectionContext,
            tags: ["ai-answer"],
            isBookLevel: true
        )
        do {
            context.insert(try CachedNotebookEntry.from(domain, userId: accountID))
            context.insert(try PendingMutation.make(userId: accountID, kind: .notebookWrite, payload: payload))
            try notebookCommit(context)
        } catch {
            context.rollback()
            notebookSaveFailedMessageId = messageId
            log.error("AskTheBookModel: notebook save did not commit — \(error.localizedDescription)")
            return
        }

        // Committed: only now is the answer shown as saved.
        pinnedMessageIds.insert(messageId)
        updateStoredPinState(messageId: messageId, isPinned: true)
    }

    /// Returns a share-ready string for an answer with attribution.
    public func shareText(for message: AskMessage) -> String {
        Self.shareText(for: message, bookTitle: bookTitle)
    }

    /// The share-ready text for `message` from the book titled `bookTitle`.
    public static func shareText(for message: AskMessage, bookTitle: String?) -> String {
        var parts: [String] = []
        parts.append("Q: \(message.question)")
        parts.append("")
        parts.append("A: \(message.answer)")
        if !message.citations.isEmpty {
            let chapList = message.citations.map { "Ch. \($0)" }.joined(separator: ", ")
            parts.append("")
            parts.append("Sources: \(chapList)")
        }
        if let title = bookTitle {
            parts.append("")
            parts.append("— \(title) via ChapterFlow")
        }
        return parts.joined(separator: "\n")
    }

    // MARK: - Helpers

    /// The container this model's thread is kept in: the signed-in account's
    /// store in production. Ask history reads the same store; `nil` means the
    /// thread is in memory only and the sheet offers no History.
    public var historyContainer: ModelContainer? { modelContext?.container }

    /// Whether a question can currently be submitted.
    public var canSend: Bool {
        let question = trimmedInput
        return phase != .asking
            && !isDisclosurePresented
            && !isDailyLimited
            && !question.isEmpty
            && question.utf16.count <= Self.maxQuestionLength
    }

    /// The trimmed question's length as the route counts it (UTF-16 code units).
    public var questionLength: Int { trimmedInput.utf16.count }

    /// `true` when the question is longer than the route accepts; the input bar
    /// says so and the send button stays disabled (Invariant 11).
    public var isQuestionTooLong: Bool { questionLength > Self.maxQuestionLength }

    /// The daily limit's reset as a local clock time ("4:00 PM"), in the user's time
    /// zone, while ``phase`` is ``AskPhase/dailyLimit(message:resetsAt:)``.
    public var dailyLimitResetTime: String? {
        guard case .dailyLimit(_, let resetsAt) = phase else { return nil }
        return AskDailyLimit.localTime(of: resetsAt, timeZone: timeZone, locale: locale)
    }

    // MARK: - Private helpers

    private var trimmedInput: String {
        inputText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A daily cap holds until its reset time on the injected clock.
    private var isDailyLimited: Bool {
        guard case .dailyLimit(_, let resetsAt) = phase else { return false }
        return now() < resetsAt
    }

    private func start(_ work: @escaping @MainActor (AskTheBookModel) async -> Void) {
        let id = UUID()
        inFlight[id] = Task { [weak self] in
            guard let self else { return }
            await work(self)
            self.inFlight[id] = nil
        }
    }

    /// One attempt: at most one repository call, never retried automatically.
    private func ask(_ question: String) async {
        phase = .asking
        askingQuestion = question
        streamingAnswer = ""
        failedQuestion = nil
        if trimmedInput == question { inputText = "" }

        let history = AskHistoryBuilder.history(from: messages)
        var answer = ""
        var completed = false
        do {
            let stream = repository.askBook(
                bookId: bookId,
                question: question,
                selectionContext: selectionContext,
                tone: tone,
                chapterNumber: chapterNumber,
                history: history
            )
            for try await update in stream {
                switch update {
                case .token(let text):
                    guard !completed else { continue }
                    answer += text
                    streamingAnswer = answer
                case .done:
                    completed = true
                }
            }
            if !completed, Task.isCancelled { throw CancellationError() }
            guard completed, !answer.isEmpty else { throw AskStreamFailure.incomplete }
            complete(question: question, answer: answer)
        } catch where completed && !answer.isEmpty {
            // `done` already arrived: the answer is whole whatever happens after it.
            complete(question: question, answer: answer)
        } catch where error.isCancellation || Task.isCancelled {
            restoreAfterCancellation(question)
        } catch {
            fail(question, error)
        }
    }

    private func complete(question: String, answer: String) {
        let message = AskMessage(
            question: question,
            selectionContext: selectionContext,
            answer: answer,
            citations: AskCitations.chapters(in: answer, chapterCount: chapterCount)
        )
        messages.append(message)
        askingQuestion = nil
        streamingAnswer = nil
        phase = .idle
        persistThread()
    }

    /// Back to the pre-send state: no text rendered, nothing persisted, question kept.
    private func restoreAfterCancellation(_ question: String) {
        askingQuestion = nil
        streamingAnswer = nil
        if trimmedInput.isEmpty { inputText = question }
        phase = .idle
    }

    private func fail(_ question: String, _ error: any Error) {
        askingQuestion = nil
        streamingAnswer = nil
        failedQuestion = question
        // The question goes back in the box, unless the user has typed since.
        if trimmedInput.isEmpty { inputText = question }
        phase = Self.phase(for: error, now: now())
        if case .notAccessible = phase { phase = .notAccessible(route: readAccessRoute()) }
    }

    /// How a failed attempt is shown. Never a raw `localizedDescription`.
    static func phase(for error: any Error, now: Date) -> AskPhase {
        switch error {
        case let failure as AskStreamFailure:
            return .error(failure.errorDescription ?? genericFailure)
        case let failure as EventStreamFailure:
            return .error(failure.errorDescription ?? genericFailure)
        case let appError as AppError:
            return phase(for: appError, now: now)
        default:
            return .error(genericFailure)
        }
    }

    private static func phase(for error: AppError, now: Date) -> AskPhase {
        // 403 `book_not_accessible` (V8-01): fixed client copy; `fail` adds the host's route.
        if error.forbiddenReason == .bookNotAccessible { return .notAccessible(route: nil) }
        if error.isDailyLimit {
            return .dailyLimit(
                message: error.errorDescription ?? genericDailyLimit,
                resetsAt: AskDailyLimit.nextReset(after: now)
            )
        }
        switch error {
        case .rateLimited(let retryAfter, _, _):
            return .rateLimited(resetsAt: retryAfter.map { now.addingTimeInterval($0) })
        case .offline:
            return .offline
        case .notFound:
            // 404 `book_not_found` (`route.ts:121-124`, `:191-194`): this book has no
            // authored package for Ask, although the reader renders it.
            return .refused("Ask isn't available for this book yet.")
        default:
            let message = error.errorDescription ?? genericFailure
            return error.isRetryable ? .error(message) : .refused(message)
        }
    }

    private static let genericFailure = "Something went wrong. Please try again."
    private static let genericDailyLimit = "You've reached today's question limit."

    /// Loads the persisted thread from SwiftData and seeds `messages`.
    private func loadPersistedThread() {
        guard let context = modelContext else { return }
        let stored = AskThreadStore.loadMessages(bookId: bookId, userId: accountID, context: context)
        messages = stored.map { $0.asAskMessage() }
        pinnedMessageIds = Set(stored.filter { $0.isPinned }.map { $0.id })
    }

    /// Saves the current thread (completed exchanges only) to SwiftData.
    private func persistThread() {
        guard let context = modelContext else { return }
        let stored = messages.map { msg -> StoredAskMessage in
            var s = msg.toStored()
            s.isPinned = pinnedMessageIds.contains(msg.id.uuidString)
            return s
        }
        AskThreadStore.upsertThread(
            bookId: bookId,
            userId: accountID,
            bookTitle: bookTitle,
            messages: stored,
            context: context
        )
    }

    /// Updates the pin state for a single message in the SwiftData store.
    private func updateStoredPinState(messageId: String, isPinned: Bool) {
        guard let context = modelContext else { return }
        AskThreadStore.updatePinState(
            messageId: messageId,
            isPinned: isPinned,
            bookId: bookId,
            userId: accountID,
            context: context
        )
    }

    /// Formats a Q&A pair as a notebook note body.
    private func buildNotebookContent(question: String, answer: String) -> String {
        "**Q:** \(question)\n\n**A:** \(answer)"
    }
}
