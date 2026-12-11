#if DEBUG
import SwiftData
import CoreKit
import Models
import Networking

/// In-memory ``AIRepository`` for unit tests and SwiftUI previews (Debug builds only).
///
/// It streams like the deployed Ask route: the answer's tokens in order, then the
/// configured ``Ending`` (`route.ts:226-232`, `:300-311`, `:336-341`). It never
/// invents a citation list or a remaining-question count; the route sends neither.
public actor FakeAIRepository: AIRepository {

    /// A canned answer, delivered as `token` events in order.
    public struct Answer: Sendable, Equatable {
        public let tokens: [String]

        public init(tokens: [String]) {
            self.tokens = tokens
        }

        /// The whole answer, as the client holds it after `done`.
        public var text: String { tokens.joined() }
    }

    /// How the fake stream ends after the tokens.
    public enum Ending: Sendable, Equatable {
        /// `{"type":"done"}` (`route.ts:231-232`, `:309-311`).
        case done
        /// `{"type":"error","message":…}` and no `done` (`route.ts:336-341`).
        case errorEvent(String)
        /// The stream closes with neither `done` nor `error`.
        case closesWithoutDone
    }

    public nonisolated let accountID: String
    public nonisolated let consentNamespace: String
    public nonisolated let historyContainer: ModelContainer?

    private let response: Answer?
    private let ending: Ending
    private let depthResponse: DepthRecommendation?
    private let forcedError: AppError?
    /// Artificial delay in seconds to simulate network latency in previews.
    private let delay: Double

    public init(
        response: Answer? = FakeAIRepository.sampleResponse,
        ending: Ending = .done,
        depth: DepthRecommendation? = FakeAIRepository.sampleDepthRecommendation,
        error: AppError? = nil,
        delay: Double = 0.0,
        accountID: String = "preview-user",
        consentNamespace: String = "account-v1-preview",
        historyContainer: ModelContainer? = nil
    ) {
        self.accountID = accountID
        self.consentNamespace = consentNamespace
        self.historyContainer = historyContainer
        self.response = response
        self.ending = ending
        self.depthResponse = depth
        self.forcedError = error
        self.delay = delay
    }

    public nonisolated func askBook( // swiftlint:disable:this function_parameter_count
        bookId: String,
        question: String,
        selectionContext: String?,
        tone: String?,
        chapterNumber: Int?,
        history: [AskConversationTurn]?
    ) -> AsyncThrowingStream<AskStreamUpdate, any Error> {
        // With no delay and no forced error, the whole stream is buffered up front,
        // so a consumer reads it without waiting on another task.
        if delay <= 0, forcedError == nil {
            return AsyncThrowingStream { continuation in
                Self.fill(continuation, response: response, ending: ending)
            }
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.play(into: continuation)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func play(into continuation: AsyncThrowingStream<AskStreamUpdate, any Error>.Continuation) async throws {
        if delay > 0 {
            try await Task.sleep(for: .seconds(delay))
        }
        if let error = forcedError { throw error }
        try Task.checkCancellation()
        Self.fill(continuation, response: response, ending: ending)
    }

    private static func fill(
        _ continuation: AsyncThrowingStream<AskStreamUpdate, any Error>.Continuation,
        response: Answer?,
        ending: Ending
    ) {
        guard let response else {
            continuation.finish(throwing: AskStreamFailure.incomplete)
            return
        }
        for token in response.tokens {
            continuation.yield(.token(token))
        }
        switch ending {
        case .done:
            continuation.yield(.done)
            continuation.finish()
        case .errorEvent(let message):
            continuation.finish(throwing: AskStreamFailure.serverError(message: message))
        case .closesWithoutDone:
            continuation.finish(throwing: AskStreamFailure.incomplete)
        }
    }

    public func depthRecommendation(bookId: String) async throws -> DepthRecommendation {
        if delay > 0 {
            try await Task.sleep(for: .seconds(delay))
        }
        if let error = forcedError { throw error }
        guard let depth = depthResponse else {
            throw AppError.server(code: "no_depth", message: "No fake depth recommendation configured.", requestId: nil)
        }
        return depth
    }

    // MARK: - Sample data

    /// A sample answer that cites chapters the way the route's prompt asks
    /// ("In Chapter 3..." or "[Ch. 3]", `route.ts:290`), so its chips come from
    /// the text itself.
    public static let sampleResponse = Answer(tokens: [
        "Atomic habits work through the **compound effect** of small, ",
        "consistent changes. In Chapter 1, the author shows that improving ",
        "by just *1% each day* compounds.\n\n",
        "Key mechanisms include:\n",
        "- **Cue → Craving → Response → Reward** loops [Ch. 1]\n",
        "- Identity-based change: becoming the type of person who does the habit [Ch. 2]\n",
        "- `Environment design` that makes the desired behaviour easier (Chapter 4)\n\n",
        "You don't *rise* to your goals, you *fall* to the level of your systems."
    ])

    /// A confident recommendation (medium/balanced) for use in previews and tests.
    public static let sampleDepthRecommendation = DepthRecommendation(
        recommendedDepth: .medium,
        confidence: 0.85
    )

    /// A low-confidence recommendation — should be hidden by the UI.
    public static let lowConfidenceDepthRecommendation = DepthRecommendation(
        recommendedDepth: .hard,
        confidence: 0.4
    )

    /// A burst 429 (no envelope): retryable, today's behaviour.
    public static let rateLimitedError = AppError.rateLimited(retryAfter: nil)
    /// The daily cap: not retryable. The message is the earlier deployed wording,
    /// which existing tests pin; production (`e8ed5bbd6`, `ask/route.ts:120, :285`) now
    /// says "You've asked all N of today's questions. You can ask more tomorrow." and the
    /// campaign backend (`220cc8ae`, `:35-38`) adds `Retry-After`; daily either way (V8-02).
    public static let dailyLimitError = AppError.rateLimited(
        retryAfter: nil,
        envelope: AppError.ServerEnvelope(
            code: "question_limit",
            message: "Daily question limit reached (5/day)",
            requestId: "req-fake"
        ),
        scope: .daily
    )
    public static let offlineError = AppError.offline
    /// 403 `book_not_accessible` (`ask/route.ts:113-125` at backend `220cc8ae`): the plan
    /// is not PRO and the book is not unlocked. Not retryable (V8-01).
    public static let bookNotAccessibleError = AppError.server(
        code: "book_not_accessible",
        message: "Start this book from your library to ask questions about it.",
        requestId: "req-fake",
        refusal: .forbidden
    )
}
#endif
