import Foundation
import CoreKit
import os

// MARK: - Event streams (text/event-stream)

// Why this exists: deployed routes such as Ask (`book/books/[bookId]/ask/route.ts`)
// answer `200 text/event-stream` and frame each event as `data: <json>\n\n`
// (`:226-232`, `:300-311`, `:336-341`). ``APIClient/send(_:)`` buffers a body
// and JSON-decodes it, which fails on that framing. This path reads the body
// as it arrives and hands each event to the caller. It knows nothing about any
// one route: what an event means is the caller's call.
//
// Rules (W2-AI-ASK invariants 4-9):
// - One request per call, never retried, whatever the method or failure. A
//   route may spend quota before it streams (Ask reserves a daily question,
//   `route.ts:259-269`), so only the caller may decide to try again.
// - A non-2xx response is read as the JSON error envelope and mapped by the
//   same ``ErrorMapper`` rules as `send` (a 429 `question_limit` is a daily cap
//   before any event). It is never parsed as events.
// - A 2xx response whose `Content-Type` is not `text/event-stream` is
//   `AppError.decoding(EventStreamFailure.unexpectedContentType)`, never an answer.
//   The one exception is opt-in: an endpoint with
//   ``Endpoint/streamAcceptsJSONReply`` (only the reflection-feedback factory,
//   whose route answers a cached `200 application/json`) gets a 2xx
//   `application/json` body as exactly one ``ServerSentEvent/jsonReplyType``
//   event, then the stream finishes. Every other endpoint is unchanged.
// - Cancelling the consumer cancels the URL task; nothing is delivered after.
// - No byte within ``EventStreamLimits/noBytesTimeout`` (response headers
//   included), or still open at ``EventStreamLimits/overallCeiling``, ends the
//   stream with ``EventStreamFailure``. Both are measured on the client's
//   injected clock.
// - Exactly one `APIClientObserver` observation per attempt, recorded once its
//   outcome is known, with no body.

public extension APIClientProtocol {
    /// A conformer with no transport of its own (a preview client, a test fake)
    /// cannot stream. Its stream fails at once with
    /// ``EventStreamFailure/unsupported``; it never finishes empty, which would
    /// read as "the server sent nothing". A **forwarding wrapper is not such a
    /// conformer**: it must forward this to its base, as `SessionScopedAPIClient`
    /// does, or every stream through it fails here.
    func streamEvents(_ endpoint: Endpoint) -> AsyncThrowingStream<ServerSentEvent, any Error> {
        AsyncThrowingStream { $0.finish(throwing: EventStreamFailure.unsupported) }
    }
}

extension APIClient {
    /// The largest error body read from a non-2xx stream response before mapping.
    static let eventStreamErrorBodyLimit = 64 * 1_024

    /// Streams the endpoint's events within ``EventStreamLimits/standard(for:)``.
    public nonisolated func streamEvents(_ endpoint: Endpoint) -> AsyncThrowingStream<ServerSentEvent, any Error> {
        streamEvents(endpoint, limits: .standard(for: endpoint))
    }

    nonisolated func streamEvents(
        _ endpoint: Endpoint,
        limits: EventStreamLimits
    ) -> AsyncThrowingStream<ServerSentEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.runEventStream(endpoint, limits: limits, into: continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private nonisolated func runEventStream(
        _ endpoint: Endpoint,
        limits: EventStreamLimits,
        into continuation: AsyncThrowingStream<ServerSentEvent, any Error>.Continuation
    ) async {
        let observationContext = observer.captureContext()
        let request: URLRequest
        do {
            try Task.checkCancellation()
            var prepared = try await makeRequest(for: endpoint, cachePolicy: .reloadIgnoringLocalCacheData)
            prepared.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request = prepared
        } catch {
            // No attempt reached the transport, so there is nothing to observe (as in `send`).
            continuation.finish(throwing: error)
            return
        }
        logger?.logRequest(request)

        let attempt = EventStreamAttempt(
            request: request,
            observation: APIClientObservationAttempt(number: 1, started: elapsedNow(), context: observationContext),
            policy: endpoint.reliabilityPolicy,
            acceptsJSONReply: endpoint.streamAcceptsJSONReply,
            requiresAuth: endpoint.requiresAuth,
            progress: EventStreamProgress(started: elapsedNow()),
            continuation: continuation
        )
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.readEventStream(attempt) }
            group.addTask { await self.watchEventStream(attempt.progress, limits: limits) }
            // Whichever ends first ends the attempt: the reader (finished, failed or
            // cancelled) or the watchdog (a limit fired, so the reader is cancelled).
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// The only place that finishes the continuation and records the observation.
    private nonisolated func readEventStream(_ attempt: EventStreamAttempt) async {
        var statusCode: Int?
        do {
            let (bytes, response) = try await session.bytes(for: attempt.request)
            attempt.progress.touch(elapsedNow())
            guard let http = response as? HTTPURLResponse else {
                bytes.task.cancel()
                await finish(attempt, outcome: .networkFailure, throwing: AppError.offline)
                return
            }
            statusCode = http.statusCode
            guard attempt.policy.successStatusPolicy.accepts(http.statusCode) else {
                try await failHTTP(attempt, response: http, body: bytes)
                return
            }
            let contentType = http.value(forHTTPHeaderField: "Content-Type")
            if attempt.acceptsJSONReply, Self.isJSON(contentType) {
                try await yieldJSONReply(attempt, statusCode: http.statusCode, body: bytes)
                return
            }
            guard Self.isEventStream(contentType) else {
                bytes.task.cancel()
                await finish(
                    attempt,
                    outcome: .decodingFailure,
                    statusCode: http.statusCode,
                    throwing: AppError.decoding(EventStreamFailure.unexpectedContentType(contentType))
                )
                return
            }
            var parser = ServerSentEventParser()
            for try await byte in bytes {
                attempt.progress.touch(elapsedNow())
                guard let event = parser.consume(byte) else { continue }
                try Task.checkCancellation()
                attempt.continuation.yield(event)
            }
            try Task.checkCancellation()
            await finish(attempt, outcome: .success, statusCode: http.statusCode, throwing: nil)
        } catch {
            await finishAfterFailure(attempt, error: error, statusCode: statusCode)
        }
    }

    /// An opted-in endpoint's 2xx `application/json` reply: the whole body as
    /// one ``ServerSentEvent/jsonReplyType`` event, then the stream finishes.
    /// An empty, oversized or non-UTF-8 body is never yielded: it ends the
    /// stream as `AppError.decoding(EventStreamJSONReplyFailure)`.
    private nonisolated func yieldJSONReply(
        _ attempt: EventStreamAttempt,
        statusCode: Int,
        body bytes: URLSession.AsyncBytes
    ) async throws {
        var data = Data()
        var failure: EventStreamJSONReplyFailure?
        for try await byte in bytes {
            attempt.progress.touch(elapsedNow())
            guard data.count < Self.eventStreamJSONReplyLimit else {
                bytes.task.cancel()
                failure = .tooLarge(limit: Self.eventStreamJSONReplyLimit)
                break
            }
            data.append(byte)
        }
        try Task.checkCancellation()
        let text = String(data: data, encoding: .utf8)
        if failure == nil, data.isEmpty { failure = .empty }
        if failure == nil, text == nil { failure = .notUTF8 }
        guard let text, failure == nil else {
            await finish(
                attempt,
                outcome: .decodingFailure,
                statusCode: statusCode,
                throwing: AppError.decoding(failure ?? .notUTF8)
            )
            return
        }
        attempt.continuation.yield(ServerSentEvent(type: ServerSentEvent.jsonReplyType, data: text))
        await finish(attempt, outcome: .success, statusCode: statusCode, throwing: nil)
    }

    private nonisolated func failHTTP(
        _ attempt: EventStreamAttempt,
        response: HTTPURLResponse,
        body bytes: URLSession.AsyncBytes
    ) async throws {
        var data = Data()
        for try await byte in bytes {
            attempt.progress.touch(elapsedNow())
            guard data.count < Self.eventStreamErrorBodyLimit else {
                bytes.task.cancel()
                break
            }
            data.append(byte)
        }
        logger?.logResponse(response, data: data, for: attempt.request)
        let mappedError = ErrorMapper.map(response: response, data: data)
        if case .verifierUnavailable = mappedError {
            await tokenProvider.reportSessionError(mappedError)
        } else if attempt.requiresAuth, mappedError.isAccountDeletedRefusal {
            // V5-17: a deleted account ends the session on a streamed refusal too,
            // exactly as `send` does; the thrown error is unchanged.
            await tokenProvider.accountDeletedByServer()
        }
        await finish(
            attempt,
            outcome: .httpFailure,
            statusCode: response.statusCode,
            requestId: await extractRequestId(from: data),
            throwing: mappedError
        )
    }

    private nonisolated func finishAfterFailure(
        _ attempt: EventStreamAttempt,
        error: any Error,
        statusCode: Int?
    ) async {
        if let limit = attempt.progress.firedLimit {
            await finish(attempt, outcome: .networkFailure, statusCode: statusCode, throwing: limit)
        } else if error.isCancellation || Task.isCancelled {
            await finish(attempt, outcome: .cancellation, statusCode: statusCode, throwing: CancellationError())
        } else if let urlError = error as? URLError {
            logger?.logFailure(urlError, for: attempt.request)
            await finish(attempt, outcome: .networkFailure, statusCode: statusCode, throwing: AppError.offline)
        } else {
            await finish(attempt, outcome: .networkFailure, statusCode: statusCode, throwing: error)
        }
    }

    /// Records the attempt's one observation, then ends the stream.
    private nonisolated func finish(
        _ attempt: EventStreamAttempt,
        outcome: APIRequestObservation.Outcome,
        statusCode: Int? = nil,
        requestId: String? = nil,
        throwing error: (any Error)?
    ) async {
        await recordObservation(
            request: attempt.request,
            observation: attempt.observation,
            outcome: outcome,
            statusCode: statusCode,
            requestId: requestId
        )
        attempt.continuation.finish(throwing: error)
    }

    /// Sleeps on the injected clock until the next deadline, and records which
    /// limit fired. It returns without recording anything when cancelled.
    private nonisolated func watchEventStream(_ progress: EventStreamProgress, limits: EventStreamLimits) async {
        let ceiling = progress.started + limits.overallCeiling
        while !Task.isCancelled {
            let now = elapsedNow()
            let silence = progress.lastProgress + limits.noBytesTimeout
            if now >= ceiling {
                progress.fire(.overallCeilingExceeded(limits.overallCeiling))
                return
            }
            if now >= silence {
                progress.fire(.noBytesTimeout(limits.noBytesTimeout))
                return
            }
            do {
                try await sleepFor(min(ceiling, silence) - now)
            } catch {
                return
            }
        }
    }

    static func isEventStream(_ contentType: String?) -> Bool {
        guard let mediaType = contentType?.split(separator: ";").first else { return false }
        return mediaType.trimmingCharacters(in: .whitespaces).lowercased() == "text/event-stream"
    }

    /// The largest `application/json` reply an opted-in stream reads.
    static let eventStreamJSONReplyLimit = 1_024 * 1_024

    static func isJSON(_ contentType: String?) -> Bool {
        guard let mediaType = contentType?.split(separator: ";").first else { return false }
        return mediaType.trimmingCharacters(in: .whitespaces).lowercased() == "application/json"
    }
}

public extension ServerSentEvent {
    /// The `type` of the one event an opted-in endpoint's 2xx `application/json`
    /// reply becomes (its `data` is the whole body). No parsed event can carry
    /// it: a line feed ends every line of an event stream, so no `event:`
    /// field the server sends can contain one.
    static let jsonReplyType = "\napplication/json"

    /// Whether this event is a whole `application/json` reply, not a streamed event.
    var isJSONReply: Bool { type == Self.jsonReplyType }
}

/// Why an opted-in stream's 2xx `application/json` reply was not yielded
/// (carried inside `AppError.decoding`). It is never read as an answer.
public enum EventStreamJSONReplyFailure: Error, Sendable, Equatable {
    /// The body was empty: nothing was said, which is not an empty answer.
    case empty
    /// The body was longer than `limit` bytes.
    case tooLarge(limit: Int)
    /// The body was not UTF-8 text.
    case notUTF8
}

extension Endpoint {
    /// A body endpoint that opts in to ``streamAcceptsJSONReply`` (or not). Only
    /// the reflection-feedback factory passes `true`.
    init<Body: Encodable>(
        method: HTTPMethod,
        path: String,
        body: Body,
        streamAcceptsJSONReply: Bool
    ) throws {
        try self.init(method: method, path: path, body: body)
        self.streamAcceptsJSONReply = streamAcceptsJSONReply
    }
}

/// One stream attempt's fixed inputs, shared by its reader and its watchdog.
private struct EventStreamAttempt: Sendable {
    let request: URLRequest
    let observation: APIClientObservationAttempt
    let policy: EndpointReliabilityPolicy
    let acceptsJSONReply: Bool
    /// Whether the request carried the account's token (V5-17).
    let requiresAuth: Bool
    let progress: EventStreamProgress
    let continuation: AsyncThrowingStream<ServerSentEvent, any Error>.Continuation
}

/// When the attempt last received a byte, and which limit (if any) ended it.
private final class EventStreamProgress: Sendable {
    private struct State {
        var lastProgress: Duration
        var firedLimit: EventStreamFailure?
    }

    let started: Duration
    private let state: OSAllocatedUnfairLock<State>

    init(started: Duration) {
        self.started = started
        state = OSAllocatedUnfairLock(initialState: State(lastProgress: started))
    }

    var lastProgress: Duration { state.withLock { $0.lastProgress } }
    var firedLimit: EventStreamFailure? { state.withLock { $0.firedLimit } }

    func touch(_ now: Duration) {
        state.withLock { $0.lastProgress = max($0.lastProgress, now) }
    }

    func fire(_ limit: EventStreamFailure) {
        state.withLock { $0.firedLimit = $0.firedLimit ?? limit }
    }
}
