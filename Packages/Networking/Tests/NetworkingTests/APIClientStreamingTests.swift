import CoreKit
import Foundation
import Testing
@testable import Networking

extension NetworkingTests {

    /// The streaming seam over `StubURLProtocol` (nested in the serialized
    /// `NetworkingTests` suite: the stub's statics are process-wide).
    ///
    /// Fixtures are the Ask route's as an earlier deployment sent it (backend
    /// `ef6f6a7ee`, `app/app/api/book/books/[bookId]/ask/route.ts`): success headers
    /// `:237-244` / `:384-391` (`Content-Type: text/event-stream`), framing
    /// `:226-232` / `:300-311` / `:336-341`, and the daily cap `:101-104` /
    /// `:266-269` (429 `question_limit`, "Daily question limit reached (N/day)",
    /// no `Retry-After`). Production `e8ed5bbd6` words that cap "You've asked all
    /// N of today's questions. You can ask more tomorrow." (`:120`, `:285`), still
    /// with no header; the campaign backend `220cc8ae` adds `Retry-After` to it
    /// (`:35-38`), which the streamed header test injects.
    @Suite("APIClientStreamingTests")
    struct APIClientStreamingTests {

        static let sseHeaders = [
            "Content-Type": "text/event-stream",
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
        ]

        static func askEndpoint() throws -> Endpoint {
            try Endpoints.askBook(bookId: "b-atomic-habits", question: "What is a habit loop?")
        }

        /// The `question_limit` envelope as `ef6f6a7ee` sent it (route.ts:101-104 / :266-269 via `bookErr`,
        /// `_lib/http.ts:141-153`); production `e8ed5bbd6` sends newer wording, see the suite doc.
        static let questionLimitBody = Data(
            #"{"error":{"code":"question_limit","message":"Daily question limit reached (5/day)","requestId":"req-0123456789abcdefghij"}}"#.utf8
        )

        /// Drains a stream, recording events until it ends or throws.
        static func drain(
            _ stream: AsyncThrowingStream<ServerSentEvent, any Error>
        ) async -> (events: [ServerSentEvent], error: (any Error)?) {
            var events: [ServerSentEvent] = []
            do {
                for try await event in stream { events.append(event) }
                return (events, nil)
            } catch {
                return (events, error)
            }
        }

        /// Polls `condition` for up to five seconds of real time.
        static func eventually(_ condition: () -> Bool) async throws -> Bool {
            for _ in 0..<1_000 {
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(5))
            }
            return condition()
        }

        @Test("a text/event-stream 200 yields token…done in order, from one POST that asks for the stream")
        func streamsDeployedBody() async throws {
            StubURLProtocol.reset()
            // Chunk boundaries inside `data:`, inside a multi-byte character and
            // between the two line feeds of a boundary.
            let bytes = Array(DeployedAskFraming.answerBody.utf8)
            let apostrophe = try #require(bytes.firstIndex(of: 0xE2))
            let cuts = [3, apostrophe + 1, bytes.count - 1]
            let chunks = zip([0] + cuts, cuts + [bytes.count]).map { Data(bytes[$0..<$1]) }
            StubURLProtocol.responder = { _ in
                .init(statusCode: 200, headers: Self.sseHeaders, chunks: chunks)
            }
            let spy = SpyAPIClientObserver()
            let (client, _) = TestFactory.clientWithObserver(observer: spy, clock: ManualClock())

            let result = await Self.drain(client.streamEvents(try Self.askEndpoint()))

            #expect(result.error == nil)
            #expect(result.events == DeployedAskFraming.answerEvents)
            #expect(result.events.compactMap { $0.decodeJSON(DeployedAskEvent.self) }
                == DeployedAskFraming.tokenTexts.map(DeployedAskEvent.token) + [.done])
            let request = try #require(StubURLProtocol.recordedRequests.only)
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/book/books/b-atomic-habits/ask")
            #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer initial-token")
            let event = try #require(spy.events.only, "exactly one observation per attempt")
            #expect(event.outcome == .success)
            #expect(event.statusCode == 200)
            #expect(event.method == .post)
        }

        @Test("a 429 question_limit envelope throws the daily-limit error before any event, with no retry")
        func dailyCapBeforeAnyEvent() async throws {
            StubURLProtocol.reset()
            StubURLProtocol.responder = { _ in
                .init(statusCode: 429, body: Self.questionLimitBody, headers: ["Content-Type": "application/json"])
            }
            let spy = SpyAPIClientObserver()
            let (client, _) = TestFactory.clientWithObserver(observer: spy, clock: ManualClock())

            let result = await Self.drain(client.streamEvents(try Self.askEndpoint()))

            #expect(result.events.isEmpty)
            let error = try #require(result.error as? AppError)
            #expect(error.isDailyLimit)
            #expect(!error.isRetryable)
            #expect(error.errorDescription == "Daily question limit reached (5/day)")
            #expect(error.serverEnvelope?.code == "question_limit")
            #expect(StubURLProtocol.requestCount == 1)
            let event = try #require(spy.events.only)
            #expect(event.outcome == .httpFailure)
            #expect(event.statusCode == 429)
            #expect(event.requestId == "req-0123456789abcdefghij")
        }

        /// W8-IOS-SERVER-PARITY (V8-02): the campaign backend (`~/cf-wt/backend-integration` @
        /// `220cc8ae`, `ask/route.ts:35-38`, sent from `:134` and `:299`) adds `Retry-After` = seconds
        /// to the next UTC midnight. The streamed 429 is still the daily cap: no retry, the value kept.
        @Test("a streamed 429 question_limit WITH Retry-After is still the daily limit, one POST, no retry")
        func dailyCapWithRetryAfterBeforeAnyEvent() async throws {
            StubURLProtocol.reset()
            let body = Data(
                #"{"error":{"code":"question_limit","message":"You've asked all 5 of today's questions. You can ask more tomorrow.","requestId":"req-0123456789abcdefghij"}}"#.utf8
            )
            StubURLProtocol.responder = { _ in
                .init(statusCode: 429, body: body, headers: ["Content-Type": "application/json", "Retry-After": "43200"])
            }
            let spy = SpyAPIClientObserver()
            let (client, _) = TestFactory.clientWithObserver(observer: spy, clock: ManualClock())

            let result = await Self.drain(client.streamEvents(try Self.askEndpoint()))

            #expect(result.events.isEmpty)
            let error = try #require(result.error as? AppError)
            #expect(error.isDailyLimit)
            #expect(!error.isRetryable)
            #expect(error == .rateLimited(retryAfter: 43_200), "the header value is passed through")
            #expect(error.errorDescription == "You've asked all 5 of today's questions. You can ask more tomorrow.")
            #expect(StubURLProtocol.requestCount == 1)
            #expect(spy.events.only?.statusCode == 429)
        }

        @Test("a 200 application/json body is a failure, never an answer")
        func jsonSuccessIsAFailure() async throws {
            StubURLProtocol.reset()
            // The JSON-era shape the app used to expect (`BookAskResponse`), which the route never sends.
            let body = Data(#"{"answer":"An answer","citations":[],"remainingQuestions":4}"#.utf8)
            StubURLProtocol.responder = { _ in
                .init(statusCode: 200, body: body, headers: ["Content-Type": "application/json"])
            }
            let spy = SpyAPIClientObserver()
            let (client, _) = TestFactory.clientWithObserver(observer: spy, clock: ManualClock())

            let result = await Self.drain(client.streamEvents(try Self.askEndpoint()))

            #expect(result.events.isEmpty)
            guard case .decoding(let underlying)? = result.error as? AppError else {
                Issue.record("expected AppError.decoding, got \(String(describing: result.error))")
                return
            }
            #expect(underlying as? EventStreamFailure == .unexpectedContentType("application/json"))
            let event = try #require(spy.events.only)
            #expect(event.outcome == .decodingFailure)
            #expect(event.statusCode == 200)
        }

        @Test("a retryable 503 and a transient transport failure are each one POST and one observation (no automatic retry)")
        func noAutomaticRetry() async throws {
            StubURLProtocol.reset()
            // route.ts:107-110.
            let unavailable = Data(#"{"error":{"code":"ai_unavailable","message":"AI features are not available"}}"#.utf8)
            StubURLProtocol.responder = { _ in .init(statusCode: 503, body: unavailable) }
            let spy = SpyAPIClientObserver()
            let (client, _) = TestFactory.clientWithObserver(observer: spy, maxRetries: 3, clock: ManualClock())

            let failed = await Self.drain(client.streamEvents(try Self.askEndpoint()))
            #expect((failed.error as? AppError)?.isRetryable == true)
            #expect(StubURLProtocol.requestCount == 1)
            #expect(spy.events.map(\.outcome) == [.httpFailure])

            StubURLProtocol.reset()
            StubURLProtocol.responder = { _ in throw URLError(.networkConnectionLost) }
            let transportSpy = SpyAPIClientObserver()
            let (transportClient, _) = TestFactory.clientWithObserver(observer: transportSpy, maxRetries: 3, clock: ManualClock())

            let lost = await Self.drain(transportClient.streamEvents(try Self.askEndpoint()))
            #expect((lost.error as? AppError).map { if case .offline = $0 { true } else { false } } == true)
            #expect(StubURLProtocol.requestCount == 1)
            #expect(transportSpy.events.map(\.outcome) == [.networkFailure])
        }

        @Test("cancelling the consumer cancels the URL task and delivers nothing afterwards")
        func cancellationStopsDelivery() async throws {
            StubURLProtocol.reset()
            let first = Data(DeployedAskFraming.tokenLine(DeployedAskFraming.tokenTexts[0]).utf8)
            StubURLProtocol.responder = { _ in
                .init(statusCode: 200, headers: Self.sseHeaders, chunks: [first], finishes: false)
            }
            let spy = SpyAPIClientObserver()
            let (client, _) = TestFactory.clientWithObserver(observer: spy, clock: ManualClock())
            let received = EventLog()
            let stream = client.streamEvents(try Self.askEndpoint())
            let consumer = Task {
                for try await event in stream { received.append(event) }
            }
            #expect(try await Self.eventually { received.count == 1 })

            consumer.cancel()
            #expect(try await Self.eventually { StubURLProtocol.stopLoadingCount == 1 }, "the URL task was cancelled")
            StubURLProtocol.pushChunk(Data(DeployedAskFraming.doneLine.utf8))
            _ = try? await consumer.value

            #expect(received.count == 1, "nothing is delivered after cancellation")
            #expect(try await Self.eventually { spy.events.count == 1 })
            #expect(spy.events.map(\.outcome) == [.cancellation])
        }

        @Test("no byte within the no-bytes timeout ends the stream as a timeout and cancels the URL task")
        func noBytesTimeout() async throws {
            StubURLProtocol.reset()
            StubURLProtocol.responder = { _ in
                .init(statusCode: 200, headers: Self.sseHeaders, chunks: [], finishes: false)
            }
            let clock = ManualClock()
            let spy = SpyAPIClientObserver()
            let (client, _) = TestFactory.clientWithObserver(observer: spy, clock: clock)
            let limits = EventStreamLimits(noBytesTimeout: .seconds(60), overallCeiling: .seconds(120))
            let stream = client.streamEvents(try Self.askEndpoint(), limits: limits)
            let consumer = Task { await Self.drain(stream) }
            #expect(try await Self.eventually { StubURLProtocol.requestCount == 1 && clock.sleeperCount == 1 })

            clock.advance(by: .seconds(59))
            #expect(clock.sleeperCount == 1, "59 s of silence is still inside the timeout")
            clock.advance(by: .seconds(1))
            let result = await consumer.value

            #expect(result.events.isEmpty)
            #expect(result.error as? EventStreamFailure == .noBytesTimeout(.seconds(60)))
            #expect(try await Self.eventually { StubURLProtocol.stopLoadingCount == 1 })
            #expect(spy.events.map(\.outcome) == [.networkFailure])
        }

        @Test("a stream still open at the overall ceiling ends, however steadily bytes arrive")
        func overallCeiling() async throws {
            StubURLProtocol.reset()
            StubURLProtocol.responder = { _ in
                .init(statusCode: 200, headers: Self.sseHeaders, chunks: [], finishes: false)
            }
            let clock = ManualClock()
            let spy = SpyAPIClientObserver()
            let (client, _) = TestFactory.clientWithObserver(observer: spy, clock: clock)
            let limits = EventStreamLimits.standard(for: try Self.askEndpoint())
            #expect(limits == EventStreamLimits(noBytesTimeout: .seconds(60), overallCeiling: .seconds(120)))
            let received = EventLog()
            let stream = client.streamEvents(try Self.askEndpoint(), limits: limits)
            let consumer = Task { () -> (any Error)? in
                do {
                    for try await event in stream { received.append(event) }
                    return nil
                } catch {
                    return error
                }
            }
            #expect(try await Self.eventually { StubURLProtocol.requestCount == 1 && clock.sleeperCount == 1 })

            // A token every 50 s: never 60 s of silence.
            for (index, text) in DeployedAskFraming.tokenTexts.prefix(2).enumerated() {
                clock.advance(by: .seconds(50))
                StubURLProtocol.pushChunk(Data(DeployedAskFraming.tokenLine(text).utf8))
                #expect(try await Self.eventually { received.count == index + 1 })
            }
            clock.advance(by: .seconds(21))
            let error = await consumer.value

            #expect(received.count == 2)
            #expect(error as? EventStreamFailure == .overallCeilingExceeded(.seconds(120)))
            #expect(try await Self.eventually { StubURLProtocol.stopLoadingCount == 1 })
            #expect(spy.events.map(\.outcome) == [.networkFailure])
        }
    }
}

/// Events seen by a consumer task, readable from the test.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ServerSentEvent] = []

    var count: Int { lock.withLock { events.count } }

    func append(_ event: ServerSentEvent) {
        lock.withLock { events.append(event) }
    }
}
