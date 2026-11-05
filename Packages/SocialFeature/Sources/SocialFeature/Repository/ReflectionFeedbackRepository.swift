import Foundation
import CoreKit
import Networking
import os

// MARK: - Reflection AI feedback (V2-14, OD-09)
//
// The deployed route `POST /book/me/reflections/{bookId}/{n}/feedback`
// (`~/cf-wt/backend-ref` @ `ef6f6a7ee`, `.../feedback/route.ts`) answers one of:
// - a cached `200 application/json` `{feedbackText, cached: true}` (`:108-113`);
// - a `200 text/event-stream` of `data: {"type":"token","text":…}` (`:165`), then
//   `data: {"type":"done","fullText":…,"cached":false}` (`:171`), or
//   `data: {"type":"error","message":…,"retryable":true}` (`:222`) instead;
// - an error envelope: 400 `invalid_example_id` / `short_reflection` /
//   `long_reflection` / `field_too_long`, 403 `chapter_locked` /
//   `book_not_started` (the chapter read, `:85-91`), 429 `rate_limited` (the
//   per-example daily slot, `:129-131`), 503 `ai_unavailable` (`:141-144`).
//
// It sends the reflection text to an AI processor, so nothing here is called
// before the account's OD-09 consent (``ReflectionFeedbackModel``). On the
// stream path the route claims the day's slot first and writes the finished
// feedback to a server-side cache (`:176-192`), but no read the app makes
// returns that cache, so the app never calls the feedback saved.

/// One update from a reflection-feedback request.
public enum ReflectionFeedbackUpdate: Sendable, Equatable {
    /// A streamed piece of the feedback (`token`, `route.ts:165`), in order.
    case token(String)
    /// The whole feedback: the stream's `done` `fullText` (`:171`) or the cached
    /// reply's `feedbackText` (`:108-113`). The only complete state.
    case complete(String)
}

/// Why a feedback request ended without complete feedback.
public enum ReflectionFeedbackStreamFailure: Error, Sendable, Equatable {
    /// The route sent its `error` event (`:222`). Its `message` is server copy
    /// and is not kept: the app shows reviewed copy instead.
    case serverError
    /// The stream ended with neither `done` nor `error`, or what ended it said
    /// nothing (an empty `done`, an unreadable cached reply).
    case incomplete
}

/// The data contract for reflection AI feedback.
///
/// Concrete implementations: ``LiveReflectionFeedbackRepository`` (production,
/// vended by ``LiveSocialRepository``) and, in Debug builds,
/// ``FakeReflectionFeedbackRepository`` (tests and previews).
public protocol ReflectionFeedbackRepository: Sendable {
    /// The account's opaque `AccountContext.storageNamespace`, which keys its
    /// `AIProcessingConsent` decision. An empty value is never granted.
    nonisolated var consentNamespace: String { get }

    /// Sends one feedback request and streams its answer.
    ///
    /// One call is at most one `POST`, never retried automatically: the route
    /// claims the example's daily slot before it streams. The stream yields
    /// ``ReflectionFeedbackUpdate/token(_:)`` in order and at most one
    /// ``ReflectionFeedbackUpdate/complete(_:)``, then finishes. It fails with
    /// ``ReflectionFeedbackStreamFailure`` when no complete feedback arrived, an
    /// `AppError` for an HTTP or transport failure, a Networking
    /// `EventStreamFailure` for a timeout, or `CancellationError`.
    nonisolated func streamFeedback(
        bookId: String,
        chapterN: Int,
        exampleId: String,
        reflectionText: String
    ) -> AsyncThrowingStream<ReflectionFeedbackUpdate, any Error>
}

// MARK: - Live

/// Production ``ReflectionFeedbackRepository`` over the session's API client.
public struct LiveReflectionFeedbackRepository: ReflectionFeedbackRepository {
    private let client: any APIClientProtocol
    public let consentNamespace: String
    private let reportDrop: @Sendable (_ reason: String) -> Void

    /// - Parameter reportDrop: told the reason, and only the reason, for every
    ///   event the stream drops (invariant 4); never the event's text. Required,
    ///   so no construction drops an event unreported. ``LiveSocialRepository``
    ///   logs it.
    public init(
        client: any APIClientProtocol,
        consentNamespace: String,
        reportDrop: @escaping @Sendable (_ reason: String) -> Void
    ) {
        self.client = client
        self.consentNamespace = consentNamespace
        self.reportDrop = reportDrop
    }

    public nonisolated func streamFeedback(
        bookId: String,
        chapterN: Int,
        exampleId: String,
        reflectionText: String
    ) -> AsyncThrowingStream<ReflectionFeedbackUpdate, any Error> {
        let client = self.client
        let reportDrop = self.reportDrop
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // Exactly the four arguments: the body carries `exampleId`
                    // and the trimmed `reflectionText`, nothing else (`route.ts:49-55`).
                    let endpoint = try Endpoints.requestReflectionFeedback(
                        bookId: bookId,
                        chapterN: chapterN,
                        exampleId: exampleId,
                        reflectionText: reflectionText
                    )
                    await ReflectionFeedbackRelay.relay(
                        client.streamEvents(endpoint), into: continuation, reportDrop: reportDrop
                    )
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Event vocabulary

/// Reads the route's events into feedback updates.
enum ReflectionFeedbackRelay {

    /// One streamed event (`route.ts:165`, `:171`, `:222`).
    private struct StreamEvent: Decodable {
        let type: String
        let text: String?
        let fullText: String?
    }

    /// The cached reply (`route.ts:108-113`).
    private struct CachedReply: Decodable {
        let feedbackText: String
    }

    /// What one event means.
    enum Reading: Equatable {
        case token(String)
        /// `done` or the cached reply; `nil` when it carried no text.
        case complete(String?)
        case serverError
        /// Not part of the vocabulary, or unreadable: dropped (invariant 4).
        case dropped(reason: String)
    }

    /// Reads one event. Never throws: an event it cannot read is ``Reading/dropped(reason:)``.
    static func read(_ event: ServerSentEvent) -> Reading {
        if event.isJSONReply {
            guard let reply = event.decodeJSON(CachedReply.self) else {
                return .dropped(reason: "unreadable cached reply")
            }
            return .complete(reply.feedbackText)
        }
        guard let payload = event.decodeJSON(StreamEvent.self) else {
            return .dropped(reason: "unreadable event")
        }
        switch payload.type {
        case "token":
            guard let text = payload.text else { return .dropped(reason: "token without text") }
            return .token(text)
        case "done":
            return .complete(payload.fullText)
        case "error":
            return .serverError
        default:
            return .dropped(reason: "unknown event type")
        }
    }

    private enum Terminal {
        case complete
        case failed(ReflectionFeedbackStreamFailure)
    }

    /// Relays `events` into `continuation`. Complete only on `done` or the
    /// cached reply (invariant 3); a dropped event is reported to `reportDrop`
    /// and the rest of the answer is kept (invariant 4). Nothing is read after
    /// the terminal event.
    static func relay(
        _ events: AsyncThrowingStream<ServerSentEvent, any Error>,
        into continuation: AsyncThrowingStream<ReflectionFeedbackUpdate, any Error>.Continuation,
        reportDrop: @Sendable (_ reason: String) -> Void
    ) async {
        var received = ""
        var ended: Terminal?
        do {
            for try await event in events {
                guard ended == nil else { continue }
                switch read(event) {
                case .token(let text):
                    guard !text.isEmpty else { continue }
                    received += text
                    continuation.yield(.token(text))
                case .complete(let fullText):
                    // `fullText` is the server's whole answer; the tokens are the
                    // fallback only when it is missing.
                    let text = fullText.flatMap { $0.isEmpty ? nil : $0 } ?? received
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ended = .failed(.incomplete)
                    } else {
                        ended = .complete
                        continuation.yield(.complete(text))
                    }
                case .serverError:
                    ended = .failed(.serverError)
                case .dropped(let reason):
                    // The reason only: never the event's text.
                    reportDrop(reason)
                }
            }
            switch ended {
            case .complete: continuation.finish()
            case .failed(let failure): continuation.finish(throwing: failure)
            case nil: continuation.finish(throwing: ReflectionFeedbackStreamFailure.incomplete)
            }
        } catch {
            switch ended {
            // The feedback was already complete; a failure while draining changes nothing.
            case .complete: continuation.finish()
            case .failed(let failure) where !error.isCancellation: continuation.finish(throwing: failure)
            default: continuation.finish(throwing: error)
            }
        }
    }
}

// MARK: - Fake

#if DEBUG
/// In-memory ``ReflectionFeedbackRepository`` for tests and previews.
///
/// Each request plays the next scripted answer (the last one repeats) and is
/// recorded, so a test can count what was sent.
public final class FakeReflectionFeedbackRepository: ReflectionFeedbackRepository {

    /// One scripted answer: `updates` in order, then `failure` (or a clean
    /// finish), or, when `hangs`, nothing more until the reader cancels (a
    /// stream still arriving).
    public struct Answer: Sendable {
        public let updates: [ReflectionFeedbackUpdate]
        public let failure: (any Error & Sendable)?
        public let hangs: Bool

        public init(
            _ updates: [ReflectionFeedbackUpdate],
            failure: (any Error & Sendable)? = nil,
            hangs: Bool = false
        ) {
            self.updates = updates
            self.failure = failure
            self.hangs = hangs
        }
    }

    /// One request the fake received.
    public struct Request: Sendable, Equatable {
        public let bookId: String
        public let chapterN: Int
        public let exampleId: String
        public let reflectionText: String
    }

    public let consentNamespace: String
    private let state: OSAllocatedUnfairLock<(answers: [Answer], requests: [Request])>

    public init(consentNamespace: String, answers: [Answer]) {
        self.consentNamespace = consentNamespace
        self.state = OSAllocatedUnfairLock(initialState: (answers, []))
    }

    /// Every request received, in order.
    public var requests: [Request] { state.withLock { $0.requests } }

    public nonisolated func streamFeedback(
        bookId: String,
        chapterN: Int,
        exampleId: String,
        reflectionText: String
    ) -> AsyncThrowingStream<ReflectionFeedbackUpdate, any Error> {
        let answer = state.withLock { state -> Answer? in
            state.requests.append(Request(
                bookId: bookId, chapterN: chapterN, exampleId: exampleId, reflectionText: reflectionText
            ))
            guard let next = state.answers.first else { return nil }
            if state.answers.count > 1 { state.answers.removeFirst() }
            return next
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                guard let answer else {
                    continuation.finish(throwing: AppError.notFound)
                    return
                }
                for update in answer.updates { continuation.yield(update) }
                if answer.hangs {
                    while !Task.isCancelled { try? await Task.sleep(for: .seconds(60)) }
                    continuation.finish(throwing: CancellationError())
                    return
                }
                continuation.finish(throwing: answer.failure)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
#endif
