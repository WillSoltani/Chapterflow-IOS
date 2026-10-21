import Foundation
import SwiftData
import Models
import Networking

/// The data contract for the AI features lane (P6.*).
///
/// Concrete implementations: ``LiveAIRepository`` (production) and, in Debug
/// builds only, ``FakeAIRepository`` (tests and previews).
public protocol AIRepository: Sendable {
    /// Immutable account authority used to key private conversation state.
    nonisolated var accountID: String { get }

    /// The account's opaque `AccountContext.storageNamespace`, which keys its
    /// `AIProcessingConsent` decision (NL-app-store-submission-07). It is never
    /// derived from ``accountID``; an empty value is never granted.
    nonisolated var consentNamespace: String { get }

    /// The signed-in account's SwiftData container, where completed Ask answers
    /// are kept (`CachedAskThread`) and Ask history reads them back (CL-124,
    /// Invariant 30). Production passes the account's
    /// `persistence.controller.container` (`SessionScope`); `nil` keeps a thread
    /// in memory only and offers no History (tests and previews).
    ///
    /// Deliberately a requirement with no default, so no conformer can drop the
    /// account store without saying so.
    nonisolated var historyContainer: ModelContainer? { get }

    /// Asks the server a question about a book and streams the answer.
    ///
    /// One call is at most one `POST`, and it is never retried automatically: the
    /// route reserves daily quota before it streams (`route.ts:259-269`).
    ///
    /// The stream yields ``AskStreamUpdate/token(_:)`` in order and then
    /// ``AskStreamUpdate/done``. It fails with ``AskStreamFailure/serverError(message:)``
    /// for an SSE `error` event, ``AskStreamFailure/incomplete`` for a close with
    /// neither `done` nor `error`, an `AppError` for an HTTP or transport failure
    /// (a 429 `question_limit` is `AppError.isDailyLimit`), a Networking
    /// `EventStreamFailure` for a timeout, or `CancellationError` when the consumer
    /// is cancelled (which also cancels the request).
    ///
    /// - Parameters:
    ///   - selectionContext: Accepted for callers that hold a selection. It never
    ///     reaches the server: the deployed route never reads `context`
    ///     (`route.ts:46-113`), and the request body has no key for it, so nothing
    ///     may claim it shaped the answer.
    ///   - tone: Likewise accepted and never sent (the route never reads `tone`).
    ///   - chapterNumber: The chapter the user is asking from. The live repository
    ///     sends it as the body's integer `chapterNumber` (`route.ts:113`, the
    ///     prompt's chapter focus); `nil` sends no `chapterNumber` key.
    ///   - history: Completed prior messages of this book's thread, already in the
    ///     route's `{role, content}` shape and within its caps
    ///     (``AskHistoryBuilder``). `nil` asks a standalone question.
    func askBook( // swiftlint:disable:this function_parameter_count
        bookId: String,
        question: String,
        selectionContext: String?,
        tone: String?,
        chapterNumber: Int?,
        history: [AskConversationTurn]?
    ) -> AsyncThrowingStream<AskStreamUpdate, any Error>

    /// Fetches the server's adaptive reading-depth recommendation for this user/book pair.
    ///
    /// The returned `DepthRecommendation.isConfident` flag indicates whether the server
    /// has enough data to surface the suggestion. Low-confidence results should be hidden.
    ///
    /// - Parameter bookId: The book for which to fetch a depth recommendation.
    /// - Returns: A ``DepthRecommendation`` with a recommended depth and confidence score.
    /// - Throws: `AppError.offline` when there is no network; other `AppError` cases for failures.
    func depthRecommendation(bookId: String) async throws -> DepthRecommendation
}

// MARK: - Stream steps

/// One step of a streamed Ask answer, as ``AIRepository/askBook(bookId:question:selectionContext:tone:chapterNumber:history:)``
/// delivers it.
///
/// The deployed route answers `200 text/event-stream` on both exits
/// (`~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts:237-244`
/// cached, `:384-391` live) and frames each event as `data: <json>\n\n`:
/// `{"type":"token","text":…}` per text delta (`:226-228`, `:300-305`), then
/// `{"type":"done"}` (`:231-232`, `:309-311`). A mid-stream failure sends
/// `{"type":"error","message":…,"retryable":true}` and closes with no `done`
/// (`:336-341`). There is no `citations` or `remainingQuestions` field on any exit.
public enum AskStreamUpdate: Sendable, Equatable {
    /// The next piece of the answer text, in order.
    case token(String)
    /// The server finished the answer: the tokens so far are the whole answer.
    case done
}

/// Why a streamed Ask answer ended without completing.
public enum AskStreamFailure: Error, Sendable, Equatable, LocalizedError {
    /// The route sent an SSE `error` event (`route.ts:336-341`). `message` is the
    /// route's curated user-facing text (`:328-334`). Always retryable: the route
    /// marks it `retryable: true`.
    case serverError(message: String)
    /// The stream closed with neither `done` nor `error`.
    case incomplete

    public var errorDescription: String? {
        switch self {
        case .serverError(let message):
            return message
        case .incomplete:
            return "The answer stopped before it finished. Please try again."
        }
    }
}

/// The JSON payload of one Ask SSE event (`route.ts:228`, `:232`, `:304`, `:310`, `:338`).
/// Unknown `type` values are skipped by the reader, never treated as an answer.
struct AskStreamEvent: Decodable, Sendable, Equatable {
    let type: String
    let text: String?
    let message: String?
}
