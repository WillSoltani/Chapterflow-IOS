import CoreKit
import Foundation
import Testing
@testable import Networking

extension NetworkingTests {

    /// The reflection-feedback route over the real ``APIClient`` stream and
    /// `StubURLProtocol` (nested in the serialized `NetworkingTests` suite: the
    /// stub's statics are process-wide). The live route is never called.
    ///
    /// Fixtures are the deployed route's own writers (`~/cf-wt/backend-ref` @
    /// `ef6f6a7ee`, `app/app/api/book/me/reflections/[bookId]/[chapterNumber]/feedback/route.ts`):
    /// - cached reply `:108-113`: `JSON.stringify({ feedbackText: cachedText, cached: true })`,
    ///   `status: 200, headers: { "Content-Type": "application/json" }`;
    /// - stream headers `:230-236`: `"Content-Type": "text/event-stream"`;
    /// - token `:165`: `` `data: ${JSON.stringify({ type: "token", text: chunk })}\n\n` ``;
    /// - done `:171`: `` `data: ${JSON.stringify({ type: "done", fullText, cached: false })}\n\n` ``;
    /// - error `:222`: `` `data: ${JSON.stringify({ type: "error", message: userMessage, retryable: true })}\n\n` ``;
    /// - parsed body `:49-55`: `exampleId`, `reflectionText` (plus optional prompt keys it
    ///   defaults to `""`); the daily slot `:129-131`: 429 `rate_limited`
    ///   "Feedback already requested for this example today".
    @Suite("ReflectionFeedbackStreamTests")
    struct ReflectionFeedbackStreamTests {

        static let sseHeaders = [
            "Content-Type": "text/event-stream",
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
        ]
        static let jsonHeaders = ["Content-Type": "application/json"]

        static let tokens = ["You named a clear cue, ", "which makes the habit easier to start."]
        static let fullText = tokens.joined()
        static let streamBody = tokens.map { #"data: {"type":"token","text":"\#($0)"}"# + "\n\n" }.joined()
            + #"data: {"type":"done","fullText":"\#(fullText)","cached":false}"# + "\n\n"
        static let cachedBody = #"{"feedbackText":"\#(fullText)","cached":true}"#
        static let errorLine = #"data: {"type":"error","message":"Couldn't generate feedback right now. Please try again.","retryable":true}"#
            + "\n\n"

        /// What a caller passes: exampleId and reflectionText only (invariant 2).
        static func feedbackEndpoint() throws -> Endpoint {
            try Endpoints.requestReflectionFeedback(
                bookId: "atomic-habits",
                chapterN: 3,
                exampleId: "ex-cue-2",
                reflectionText: "I stack the new habit onto brushing my teeth every morning."
            )
        }

        /// The same request without the opt-in: what every other endpoint is.
        static func unflaggedFeedbackEndpoint() throws -> Endpoint {
            let flagged = try feedbackEndpoint()
            return Endpoint(method: flagged.method, path: flagged.path, httpBody: flagged.httpBody)
        }

        static func client(_ spy: SpyAPIClientObserver = SpyAPIClientObserver()) -> APIClient {
            TestFactory.clientWithObserver(observer: spy, clock: ManualClock()).0
        }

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

        static func sentBody(_ request: URLRequest) -> Data? {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                data.append(buffer, count: read)
            }
            return data
        }

        struct FeedbackEvent: Decodable, Equatable {
            let type: String
            let text: String?
            let fullText: String?
            let cached: Bool?
            let message: String?
            let retryable: Bool?
        }

        @Test("only the reflection-feedback factory opts in to a JSON reply")
        func optInIsCarriedByTheFeedbackEndpointOnly() throws {
            #expect(try Self.feedbackEndpoint().streamAcceptsJSONReply)
            #expect(try !Self.unflaggedFeedbackEndpoint().streamAcceptsJSONReply)
            #expect(try !Endpoints.askBook(bookId: "b", question: "q").streamAcceptsJSONReply)
            #expect(try !Endpoints.postReflection(bookId: "b", chapterN: 1, exampleId: "e", text: "t").streamAcceptsJSONReply)
        }

        @Test("the route's event stream yields token, token, done from one POST carrying exactly {exampleId, reflectionText}")
        func streamYieldsTokensThenDone() async throws {
            StubURLProtocol.reset()
            // Split inside `data:` and between the two line feeds of a boundary.
            let bytes = Array(Self.streamBody.utf8)
            let cuts = [3, bytes.count - 1]
            let chunks = zip([0] + cuts, cuts + [bytes.count]).map { Data(bytes[$0..<$1]) }
            StubURLProtocol.responder = { _ in .init(statusCode: 200, headers: Self.sseHeaders, chunks: chunks) }
            let spy = SpyAPIClientObserver()

            let result = await Self.drain(Self.client(spy).streamEvents(try Self.feedbackEndpoint()))

            #expect(result.error == nil)
            #expect(result.events.count == 3)
            #expect(result.events.allSatisfy { $0.type == "message" && !$0.isJSONReply })
            let decoded = result.events.compactMap { $0.decodeJSON(FeedbackEvent.self) }
            #expect(decoded.map(\.type) == ["token", "token", "done"])
            #expect(decoded.prefix(2).map(\.text) == Self.tokens)
            #expect(decoded.last?.fullText == Self.fullText)
            #expect(decoded.last?.cached == false)

            let request = try #require(StubURLProtocol.recordedRequests.only)
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/book/me/reflections/atomic-habits/3/feedback")
            #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer initial-token")
            let body = try #require(Self.sentBody(request))
            let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(Set(object.keys) == ["exampleId", "reflectionText"])
            #expect(object["exampleId"] as? String == "ex-cue-2")
            #expect(object["reflectionText"] as? String == "I stack the new habit onto brushing my teeth every morning.")
            let observation = try #require(spy.events.only)
            #expect(observation.outcome == .success)
            #expect(observation.statusCode == 200)
        }

        @Test("a mid-stream error event is yielded as an event, after the tokens before it")
        func errorEventIsYielded() async throws {
            StubURLProtocol.reset()
            let body = #"data: {"type":"token","text":"\#(Self.tokens[0])"}"# + "\n\n" + Self.errorLine
            StubURLProtocol.responder = { _ in .init(statusCode: 200, body: Data(body.utf8), headers: Self.sseHeaders) }

            let result = await Self.drain(Self.client().streamEvents(try Self.feedbackEndpoint()))

            #expect(result.error == nil)
            let decoded = result.events.compactMap { $0.decodeJSON(FeedbackEvent.self) }
            #expect(decoded.map(\.type) == ["token", "error"])
            #expect(decoded.last?.retryable == true)
            #expect(decoded.last?.message == "Couldn't generate feedback right now. Please try again.")
        }

        @Test("the cached 200 application/json reply is exactly one JSON-reply event holding the body, then the end")
        func cachedJSONReplyIsOneEvent() async throws {
            StubURLProtocol.reset()
            StubURLProtocol.responder = { _ in
                .init(statusCode: 200, body: Data(Self.cachedBody.utf8), headers: Self.jsonHeaders)
            }
            let spy = SpyAPIClientObserver()

            let result = await Self.drain(Self.client(spy).streamEvents(try Self.feedbackEndpoint()))

            #expect(result.error == nil)
            let event = try #require(result.events.only, "exactly one event")
            #expect(event.isJSONReply)
            #expect(event.type == ServerSentEvent.jsonReplyType)
            #expect(event.data == Self.cachedBody)
            struct Cached: Decodable { let feedbackText: String; let cached: Bool }
            let cached = try #require(event.decodeJSON(Cached.self))
            #expect(cached.feedbackText == Self.fullText)
            #expect(cached.cached)
            #expect(StubURLProtocol.requestCount == 1)
            let observation = try #require(spy.events.only)
            #expect(observation.outcome == .success)
            #expect(observation.statusCode == 200)
        }

        @Test("no event the server frames can carry the JSON-reply type")
        func parsedEventsNeverCarryTheJSONReplyType() {
            var parser = ServerSentEventParser()
            let framed = "event: \napplication/json\ndata: x\n\nevent: application/json\ndata: y\n\n"
            let events = parser.consume(Array(framed.utf8))
            #expect(events.count == 2)
            #expect(!events.contains { $0.isJSONReply })
        }

        @Test("the same JSON 200 on an unflagged endpoint still fails as unexpectedContentType")
        func unflaggedJSONReplyStillFails() async throws {
            for endpoint in [try Self.unflaggedFeedbackEndpoint(), try Endpoints.askBook(bookId: "b", question: "q")] {
                StubURLProtocol.reset()
                StubURLProtocol.responder = { _ in
                    .init(statusCode: 200, body: Data(Self.cachedBody.utf8), headers: Self.jsonHeaders)
                }
                let spy = SpyAPIClientObserver()

                let result = await Self.drain(Self.client(spy).streamEvents(endpoint))

                #expect(result.events.isEmpty)
                guard case .decoding(let underlying)? = result.error as? AppError else {
                    Issue.record("expected AppError.decoding, got \(String(describing: result.error))")
                    continue
                }
                #expect(underlying as? EventStreamFailure == .unexpectedContentType("application/json"))
                #expect(spy.events.only?.outcome == .decodingFailure)
            }
        }

        @Test("the opt-in reads only application/json: any other non-stream 2xx still fails")
        func optInDoesNotWidenToOtherTypes() async throws {
            StubURLProtocol.reset()
            StubURLProtocol.responder = { _ in
                .init(statusCode: 200, body: Data("<html></html>".utf8), headers: ["Content-Type": "text/html"])
            }

            let result = await Self.drain(Self.client().streamEvents(try Self.feedbackEndpoint()))

            #expect(result.events.isEmpty)
            guard case .decoding(let underlying)? = result.error as? AppError else {
                Issue.record("expected AppError.decoding, got \(String(describing: result.error))")
                return
            }
            #expect(underlying as? EventStreamFailure == .unexpectedContentType("text/html"))
        }

        @Test("a 429 rate_limited envelope on the opted-in endpoint is the daily-cap error, never a JSON-reply event")
        func errorEnvelopeIsNeverAReply() async throws {
            StubURLProtocol.reset()
            let envelope = TestFactory.errorEnvelope(
                code: "rate_limited",
                message: "Feedback already requested for this example today",
                requestId: "req-0123456789abcdefghij"
            )
            StubURLProtocol.responder = { _ in .init(statusCode: 429, body: envelope, headers: Self.jsonHeaders) }

            let result = await Self.drain(Self.client().streamEvents(try Self.feedbackEndpoint()))

            #expect(result.events.isEmpty)
            let error = try #require(result.error as? AppError)
            #expect(error.isDailyLimit)
            #expect(error.serverEnvelope?.code == "rate_limited")
            #expect(StubURLProtocol.requestCount == 1)
        }

        @Test("an empty, non-UTF-8 or oversized JSON reply is a decoding failure, never an event")
        func unreadableJSONReplyFails() async throws {
            let oversized = Data(repeating: 0x20, count: APIClient.eventStreamJSONReplyLimit + 1)
            let cases: [(Data, EventStreamJSONReplyFailure)] = [
                (Data(), .empty),
                (Data([0x7B, 0xFF, 0xFE, 0x7D]), .notUTF8),
                (oversized, .tooLarge(limit: APIClient.eventStreamJSONReplyLimit)),
            ]
            for (body, expected) in cases {
                StubURLProtocol.reset()
                StubURLProtocol.responder = { _ in .init(statusCode: 200, body: body, headers: Self.jsonHeaders) }
                let spy = SpyAPIClientObserver()

                let result = await Self.drain(Self.client(spy).streamEvents(try Self.feedbackEndpoint()))

                #expect(result.events.isEmpty)
                guard case .decoding(let underlying)? = result.error as? AppError else {
                    Issue.record("expected AppError.decoding for \(expected), got \(String(describing: result.error))")
                    continue
                }
                #expect(underlying as? EventStreamJSONReplyFailure == expected)
                #expect(spy.events.only?.outcome == .decodingFailure)
            }
        }
    }
}
