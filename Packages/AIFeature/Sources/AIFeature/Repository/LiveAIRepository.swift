import SwiftData
import Networking
import Models
import CoreKit

/// Production ``AIRepository`` that calls the ChapterFlow REST API.
public actor LiveAIRepository: AIRepository {

    private let client: any APIClientProtocol
    public nonisolated let accountID: String
    public nonisolated let consentNamespace: String
    public nonisolated let historyContainer: ModelContainer?

    /// - Parameters:
    ///   - consentNamespace: The account's opaque `AccountContext.storageNamespace`
    ///     (see ``AIRepository/consentNamespace``).
    ///   - historyContainer: The account's SwiftData container (see
    ///     ``AIRepository/historyContainer``). Production passes the account's
    ///     `persistence.controller.container`; there is no default.
    public init(
        client: any APIClientProtocol,
        accountID: String,
        consentNamespace: String,
        historyContainer: ModelContainer?
    ) {
        self.client = client
        self.accountID = accountID
        self.consentNamespace = consentNamespace
        self.historyContainer = historyContainer
    }

    /// Streams the deployed SSE answer (`route.ts:202-245` cached, `:276-391` live).
    ///
    /// `selectionContext` and `tone` are not sent: the route reads only `question`,
    /// `history` and `chapterNumber` (`route.ts:46-113`), so the body carries
    /// neither key. After `done` (or an `error` event) the rest of the stream is
    /// drained, not abandoned, so the request ends with the server's close and
    /// records its real outcome; later events are ignored.
    public nonisolated func askBook(
        bookId: String,
        question: String,
        selectionContext: String?,
        tone: String?,
        history: [AskConversationTurn]?
    ) -> AsyncThrowingStream<AskStreamUpdate, any Error> {
        let client = self.client
        return AsyncThrowingStream { continuation in
            let task = Task {
                await Self.relay(
                    client: client,
                    bookId: bookId,
                    question: question,
                    history: history,
                    into: continuation
                )
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func relay(
        client: any APIClientProtocol,
        bookId: String,
        question: String,
        history: [AskConversationTurn]?,
        into continuation: AsyncThrowingStream<AskStreamUpdate, any Error>.Continuation
    ) async {
        var ended: AskStreamTerminal?
        do {
            let endpoint = try Endpoints.askBook(
                bookId: bookId,
                question: question,
                selectionContext: nil,
                tone: nil,
                conversationHistory: history
            )
            for try await event in client.streamEvents(endpoint) {
                guard ended == nil, let payload = event.decodeJSON(AskStreamEvent.self) else { continue }
                switch payload.type {
                case "token":
                    if let text = payload.text, !text.isEmpty { continuation.yield(.token(text)) }
                case "done":
                    ended = .done
                    continuation.yield(.done)
                case "error":
                    ended = .failed(.serverError(message: errorMessage(payload.message)))
                default:
                    continue
                }
            }
            switch ended {
            case .done: continuation.finish()
            case .failed(let failure): continuation.finish(throwing: failure)
            case nil: continuation.finish(throwing: AskStreamFailure.incomplete)
            }
        } catch {
            switch ended {
            // The answer was already complete; a failure while draining changes nothing.
            case .done: continuation.finish()
            case .failed(let failure) where !error.isCancellation: continuation.finish(throwing: failure)
            default: continuation.finish(throwing: error)
            }
        }
    }

    /// The route always sends a curated message (`route.ts:328-334`); this is only
    /// for an `error` event that somehow arrives without one.
    private static func errorMessage(_ message: String?) -> String {
        guard let message, !message.isEmpty else {
            return "Something went wrong reaching the assistant. Please try again."
        }
        return message
    }

    public func depthRecommendation(bookId: String) async throws -> DepthRecommendation {
        let endpoint = Endpoints.getDepthRecommendation(bookId: bookId)
        return try await client.send(endpoint)
    }
}

/// How the relay's read of the event stream ended.
private enum AskStreamTerminal: Equatable {
    case done
    case failed(AskStreamFailure)
}
