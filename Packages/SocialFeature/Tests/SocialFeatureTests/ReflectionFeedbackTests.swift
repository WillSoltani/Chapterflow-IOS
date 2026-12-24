import Foundation
import Testing
import CoreKit
import Networking
import os
@testable import SocialFeature

// MARK: - Fixtures (the deployed route's own writers)
//
// `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
// `app/app/api/book/me/reflections/[bookId]/[chapterNumber]/feedback/route.ts`:
// - token `:165`: `data: ${JSON.stringify({ type: "token", text: chunk })}\n\n`
// - done `:171`: `data: ${JSON.stringify({ type: "done", fullText, cached: false })}\n\n`
// - error `:220-224`: `data: ${JSON.stringify({ type: "error", message: userMessage, retryable: true })}\n\n`,
//   `userMessage` "Couldn't generate feedback right now. Please try again." (`:214`)
// - cached reply `:108-113`: `JSON.stringify({ feedbackText: cachedText, cached: true })`, `application/json`
// - stream headers `:230-236`: `"Content-Type": "text/event-stream"`
// - parsed body `:49-55`: `exampleId`, `reflectionText` (trimmed; the prompt keys default to `""`)
// - refusals: 429 `rate_limited` (`:129-131`), 503 `ai_unavailable` (`:141-144`),
//   403 `chapter_locked` / `book_not_started` from the chapter read (`:85-91`).
// No test calls the live route: it is billable AI.
enum FeedbackFixture {
    static let bookId = "atomic-habits"
    static let chapterN = 3
    static let exampleId = "ex-cue-2"
    static let path = "/book/me/reflections/atomic-habits/3/feedback"
    static let reflection = "I stack the new habit onto brushing my teeth every morning."

    static let tokens = ["You named a clear cue, ", "which makes the habit easier to start."]
    static let fullText = tokens.joined()
    static let serverErrorMessage = "Couldn't generate feedback right now. Please try again."

    static func token(_ text: String) -> String { #"data: {"type":"token","text":"\#(text)"}"# + "\n\n" }
    static func done(_ text: String) -> String { #"data: {"type":"done","fullText":"\#(text)","cached":false}"# + "\n\n" }
    static let errorEvent = #"data: {"type":"error","message":"\#(serverErrorMessage)","retryable":true}"# + "\n\n"

    static let stream = tokens.map(token).joined() + done(fullText)
    static let cachedReply = #"{"feedbackText":"\#(fullText)","cached":true}"#

    static func envelope(_ code: String, _ message: String) -> String {
        #"{"error":{"code":"\#(code)","message":"\#(message)","requestId":"req-0123456789abcdefghij"}}"#
    }

    static var target: ReflectionFeedbackTarget {
        ReflectionFeedbackTarget(exampleId: exampleId, text: reflection)
    }

    /// A reflection the server listed (`.saved`).
    static func savedRow(
        text: String = reflection,
        exampleId: String? = FeedbackFixture.exampleId,
        feedbackText: String? = nil
    ) -> ReflectionRow {
        ReflectionRow(server: ChapterReflection(
            reflectionId: "\(bookId):\(chapterN):\(exampleId ?? "none")",
            bookId: bookId,
            chapterN: chapterN,
            text: text,
            createdAt: Date(timeIntervalSince1970: 1_790_000_000),
            feedbackText: feedbackText,
            exampleId: exampleId
        ))
    }

    /// A consent store, granted for `namespace` when `granted`.
    static func consent(granting namespace: String?) -> AIProcessingConsent {
        let consent = AIProcessingConsent(suiteName: "social-feedback-tests-\(UUID().uuidString)")
        if let namespace { consent.grant(forAccount: namespace) }
        return consent
    }
}

// MARK: - HTTP stub (real APIClient, real ErrorMapper)

/// One canned answer of the feedback route.
struct FeedbackHTTPAnswer: Sendable {
    let status: Int
    let contentType: String
    let body: Data

    static func stream(_ body: String) -> FeedbackHTTPAnswer {
        FeedbackHTTPAnswer(status: 200, contentType: "text/event-stream", body: Data(body.utf8))
    }

    static func json(_ status: Int, _ body: String) -> FeedbackHTTPAnswer {
        FeedbackHTTPAnswer(status: status, contentType: "application/json", body: Data(body.utf8))
    }
}

/// Serves the feedback route per test host, answering each request with the
/// next queued answer (the last repeats), and records every request.
final class FeedbackHTTPStub: URLProtocol, @unchecked Sendable {
    // `@unchecked`: URLProtocol instances are driven by the URL loading system;
    // the shared state is the two locked dictionaries.
    private static let answers = OSAllocatedUnfairLock(initialState: [String: [FeedbackHTTPAnswer]]())
    private static let received = OSAllocatedUnfairLock(initialState: [String: [SocialHTTPRequest]]())

    /// A live feedback repository whose requests `answers` answer, in order.
    static func repository(
        _ answers: [FeedbackHTTPAnswer],
        consentNamespace: String = freshStorageNamespace(),
        drops: DropRecorder = DropRecorder()
    ) throws -> (repository: LiveReflectionFeedbackRepository, host: String) {
        let (client, host) = try client(answers)
        let repository = LiveReflectionFeedbackRepository(
            client: client,
            consentNamespace: consentNamespace,
            reportDrop: { drops.record($0) }
        )
        return (repository, host)
    }

    /// A real `APIClient` whose requests `answers` answer, in order, on a host
    /// of its own.
    static func client(_ answers: [FeedbackHTTPAnswer]) throws -> (client: APIClient, host: String) {
        let host = "feedback-\(UUID().uuidString.lowercased()).test"
        self.answers.withLock { $0[host] = answers }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FeedbackHTTPStub.self]
        let client = APIClient(
            baseURL: try #require(URL(string: "https://\(host)/app/api")),
            tokenProvider: FeedbackTokenProvider(),
            session: URLSession(configuration: configuration),
            maxRetries: 0,
            retryBaseDelay: .zero
        )
        return (client, host)
    }

    static func requests(host: String) -> [SocialHTTPRequest] {
        received.withLock { $0[host] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let path = url.path.hasPrefix("/app/api") ? String(url.path.dropFirst("/app/api".count)) : url.path
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read)
        Self.received.withLock {
            $0[host, default: []].append(SocialHTTPRequest(method: request.httpMethod ?? "GET", path: path, body: body))
        }
        let answer = Self.answers.withLock { queue -> FeedbackHTTPAnswer? in
            guard let next = queue[host]?.first else { return nil }
            if (queue[host]?.count ?? 0) > 1 { queue[host]?.removeFirst() }
            return next
        } ?? .json(404, "<!DOCTYPE html><html><body>404</body></html>")
        if let response = HTTPURLResponse(
            url: url,
            statusCode: answer.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": answer.contentType]
        ) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private struct FeedbackTokenProvider: TokenProviding {
    func validToken() async throws -> String? { "test-token" }
    func refresh() async throws {}
    func stepUp() async throws {}
    func reportSessionError(_ error: AppError) async {}
}

/// The reasons a live repository reported for the events it dropped.
final class DropRecorder: Sendable {
    private let reasons = OSAllocatedUnfairLock(initialState: [String]())

    func record(_ reason: String) { reasons.withLock { $0.append(reason) } }

    var recorded: [String] { reasons.withLock { $0 } }
}

// MARK: - Helpers

/// A consented feedback model over the live stack answering with `answers`.
@MainActor
private func consentedModel(
    _ answers: [FeedbackHTTPAnswer]
) throws -> (model: ReflectionFeedbackModel, host: String) {
    let namespace = freshStorageNamespace()
    let (repository, host) = try FeedbackHTTPStub.repository(answers, consentNamespace: namespace)
    let model = ReflectionFeedbackModel(
        repository: repository,
        bookId: FeedbackFixture.bookId,
        chapterN: FeedbackFixture.chapterN,
        consent: FeedbackFixture.consent(granting: namespace)
    )
    return (model, host)
}

/// Every update one request yields, how it ended, and the events it dropped.
private struct FeedbackRead {
    let updates: [ReflectionFeedbackUpdate]
    let error: (any Error)?
    let drops: [String]
}

/// Every update one request yields, and how it ended.
private func updates(
    _ answers: [FeedbackHTTPAnswer]
) async throws -> FeedbackRead {
    let drops = DropRecorder()
    let (repository, _) = try FeedbackHTTPStub.repository(answers, drops: drops)
    var collected: [ReflectionFeedbackUpdate] = []
    do {
        for try await update in repository.streamFeedback(
            bookId: FeedbackFixture.bookId,
            chapterN: FeedbackFixture.chapterN,
            exampleId: FeedbackFixture.exampleId,
            reflectionText: FeedbackFixture.reflection
        ) { collected.append(update) }
        return FeedbackRead(updates: collected, error: nil, drops: drops.recorded)
    } catch {
        return FeedbackRead(updates: collected, error: error, drops: drops.recorded)
    }
}

private let reviewedRetryable = UserFacingError(category: .serviceUnavailable)

// MARK: - Stream decode, terminal state, malformed events, refusals, retry (V2-14)

@MainActor
@Suite("V2-14 reflection AI feedback")
struct ReflectionFeedbackTests {

    // B: the route's own stream decodes to the feedback and a terminal state.
    @Test("the deployed event stream decodes to its tokens and the done fullText, complete")
    func streamDecodesToCompleteFeedback() async throws {
        let read = try await updates([.stream(FeedbackFixture.stream)])
        #expect(read.error == nil)
        #expect(read.updates == FeedbackFixture.tokens.map(ReflectionFeedbackUpdate.token) + [.complete(FeedbackFixture.fullText)])

        let (model, host) = try consentedModel([.stream(FeedbackFixture.stream)])
        await model.request(FeedbackFixture.target)?.value
        #expect(model.phase(for: FeedbackFixture.target) == .complete(text: FeedbackFixture.fullText))
        #expect(!model.canRequest(FeedbackFixture.target), "complete feedback offers no second request")

        // Invariant 2: one POST to the route, carrying exampleId and the trimmed text only.
        let sent = FeedbackHTTPStub.requests(host: host)
        #expect(sent.map { "\($0.method) \($0.path)" } == ["POST \(FeedbackFixture.path)"])
        let body = try #require(sent.first?.jsonBody)
        #expect(Set(body.keys) == ["exampleId", "reflectionText"])
        #expect(body["exampleId"] as? String == FeedbackFixture.exampleId)
        #expect(body["reflectionText"] as? String == FeedbackFixture.reflection)
    }

    @Test("the cached application/json reply is complete feedback")
    func cachedReplyIsComplete() async throws {
        let (model, _) = try consentedModel([.json(200, FeedbackFixture.cachedReply)])
        await model.request(FeedbackFixture.target)?.value
        #expect(model.phase(for: FeedbackFixture.target) == .complete(text: FeedbackFixture.fullText))
    }

    // C: a stream cut before `done` is incomplete, with what arrived and a retry.
    @Test("a stream that ends before done keeps the partial text, incomplete, with a retry")
    func streamCutBeforeDoneIsIncomplete() async throws {
        let cut = FeedbackFixture.tokens.map(FeedbackFixture.token).joined()
        let read = try await updates([.stream(cut)])
        #expect(read.updates == FeedbackFixture.tokens.map(ReflectionFeedbackUpdate.token))
        #expect(read.error as? ReflectionFeedbackStreamFailure == .incomplete)

        let (model, _) = try consentedModel([.stream(cut)])
        await model.request(FeedbackFixture.target)?.value
        #expect(model.phase(for: FeedbackFixture.target)
            == .incomplete(partial: FeedbackFixture.fullText, error: reviewedRetryable))
        #expect(model.canRequest(FeedbackFixture.target))
    }

    @Test("the route's error event is incomplete with reviewed copy, never the server's message")
    func errorEventIsIncompleteWithReviewedCopy() async throws {
        let body = FeedbackFixture.token(FeedbackFixture.tokens[0]) + FeedbackFixture.errorEvent
            + FeedbackFixture.done("arrives after the terminal error and is ignored")
        let (model, _) = try consentedModel([.stream(body)])
        await model.request(FeedbackFixture.target)?.value
        let phase = model.phase(for: FeedbackFixture.target)
        #expect(phase == .incomplete(partial: FeedbackFixture.tokens[0], error: reviewedRetryable))
        guard case .incomplete(let partial, let error) = phase else { return }
        let shown = [error.title, error.message, ReflectionFeedbackCopy.incompleteAccessibility(partial: partial, error: error)]
        #expect(shown.allSatisfy { !$0.contains(FeedbackFixture.serverErrorMessage) })
    }

    // D: a malformed event is dropped; the rest of the answer survives.
    @Test("malformed and unknown events are dropped and the answer is kept")
    func malformedEventDroppedAnswerKept() async throws {
        let noise = "data: {not json\n\n" + #"data: {"type":"mystery","text":"x"}"# + "\n\n"
            + #"data: {"type":"token"}"# + "\n\n" + "data: plain words\n\n"
        let body = FeedbackFixture.token(FeedbackFixture.tokens[0]) + noise
            + FeedbackFixture.token(FeedbackFixture.tokens[1]) + FeedbackFixture.done(FeedbackFixture.fullText)
        let read = try await updates([.stream(body)])
        #expect(read.error == nil)
        #expect(read.updates == FeedbackFixture.tokens.map(ReflectionFeedbackUpdate.token) + [.complete(FeedbackFixture.fullText)])
        // Invariant 4's "logged": each dropped event is reported with its
        // reason, and only its reason, never the event's own text.
        #expect(read.drops == ["unreadable event", "unknown event type", "token without text", "unreadable event"])
        #expect(read.drops.allSatisfy { !$0.contains("plain words") && !$0.contains("mystery") })
        // A well-formed stream drops nothing.
        #expect(try await updates([.stream(FeedbackFixture.stream)]).drops.isEmpty)

        // Cut after the noise: what arrived is still kept, marked incomplete.
        let (model, _) = try consentedModel([.stream(
            FeedbackFixture.token(FeedbackFixture.tokens[0]) + noise + FeedbackFixture.token(FeedbackFixture.tokens[1])
        )])
        await model.request(FeedbackFixture.target)?.value
        #expect(model.phase(for: FeedbackFixture.target)
            == .incomplete(partial: FeedbackFixture.fullText, error: reviewedRetryable))
    }

    @Test("an unreadable cached reply or an empty done is never complete")
    func unreadableTerminalIsIncomplete() async throws {
        let unreadable = try await updates([.json(200, #"{"cached":true}"#)])
        #expect(unreadable.updates.isEmpty)
        #expect(unreadable.error as? ReflectionFeedbackStreamFailure == .incomplete)

        let empty = try await updates([.stream(FeedbackFixture.done(""))])
        #expect(empty.updates.isEmpty)
        #expect(empty.error as? ReflectionFeedbackStreamFailure == .incomplete)
    }

    // F: the route's HTTP refusals map to reviewed categories, never raw text.
    /// One HTTP refusal of the route and the reviewed category it reads as.
    struct Refusal: Sendable, CustomTestStringConvertible {
        let status: Int
        let code: String
        let message: String
        let category: UserFacingError.Category
        let recovery: UserFacingError.Recovery
        var testDescription: String { "\(status) \(code)" }
    }

    nonisolated static let refusals = [
        Refusal(status: 429, code: "rate_limited", message: "Feedback already requested for this example today",
                category: .dailyLimitReached, recovery: .none),
        Refusal(status: 403, code: "chapter_locked", message: "This chapter is locked.",
                category: .lockedContent, recovery: .none),
        Refusal(status: 403, code: "book_not_started", message: "Start this book first.",
                category: .lockedContent, recovery: .none),
        Refusal(status: 503, code: "ai_unavailable", message: "AI feedback is not available",
                category: .serviceUnavailable, recovery: .retry),
    ]

    @Test("HTTP refusals map to reviewed UserFacingError categories", arguments: refusals)
    func refusalsMapToReviewedCategories(_ refusal: Refusal) async throws {
        let (status, code, message) = (refusal.status, refusal.code, refusal.message)
        let (category, recovery) = (refusal.category, refusal.recovery)
        let (model, host) = try consentedModel([.json(status, FeedbackFixture.envelope(code, message))])
        await model.request(FeedbackFixture.target)?.value
        guard case .incomplete(let partial, let error) = model.phase(for: FeedbackFixture.target) else {
            Issue.record("a \(status) \(code) is not incomplete: \(model.phase(for: FeedbackFixture.target))")
            return
        }
        #expect(partial.isEmpty)
        #expect(error.category == category)
        #expect(error.recovery == recovery)
        #expect(![error.title, error.message].contains { $0.contains(message) })
        // A refusal that is not retryable offers no retry and sends nothing more.
        #expect(model.canRequest(FeedbackFixture.target) == (recovery == .retry))
        if recovery == .none {
            #expect(model.request(FeedbackFixture.target) == nil)
            #expect(FeedbackHTTPStub.requests(host: host).count == 1)
        }
    }

    // Invariant 3: a retry is a new request, never a replay.
    @Test("a retry after an incomplete stream sends a new request")
    func retrySendsANewRequest() async throws {
        let cut = FeedbackFixture.token(FeedbackFixture.tokens[0])
        let (model, host) = try consentedModel([.stream(cut), .stream(FeedbackFixture.stream)])
        await model.request(FeedbackFixture.target)?.value
        #expect(model.phase(for: FeedbackFixture.target)
            == .incomplete(partial: FeedbackFixture.tokens[0], error: reviewedRetryable))
        #expect(FeedbackHTTPStub.requests(host: host).count == 1)

        let retry = try #require(model.request(FeedbackFixture.target), "the retry sent nothing")
        await retry.value
        #expect(FeedbackHTTPStub.requests(host: host).count == 2)
        #expect(model.phase(for: FeedbackFixture.target) == .complete(text: FeedbackFixture.fullText))
    }

    @Test("feedback still arriving is not complete, and is not requested twice")
    func streamingIsNotComplete() async throws {
        let namespace = "ns-streaming"
        let fake = FakeReflectionFeedbackRepository(consentNamespace: namespace, answers: [
            FakeReflectionFeedbackRepository.Answer([.token("Half ")], hangs: true),
        ])
        let model = ReflectionFeedbackModel(
            repository: fake, bookId: FeedbackFixture.bookId, chapterN: FeedbackFixture.chapterN,
            consent: FeedbackFixture.consent(granting: namespace)
        )
        let task = try #require(model.request(FeedbackFixture.target))
        for _ in 0..<500 where model.phase(for: FeedbackFixture.target) != .streaming(partial: "Half ") {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.phase(for: FeedbackFixture.target) == .streaming(partial: "Half "))
        #expect(model.request(FeedbackFixture.target) == nil)
        #expect(fake.requests.count == 1)
        task.cancel()
        await task.value
        #expect(model.phase(for: FeedbackFixture.target) == .incomplete(partial: "Half ", error: reviewedRetryable))
    }

    // MARK: Eligibility (`route.ts:60-65`, JS `.length` = UTF-16 units)

    @Test("only a server-confirmed reflection with an example and 20 to 2000 UTF-16 units is eligible")
    func eligibility() {
        func eligible(_ row: ReflectionRow) -> Bool { ReflectionFeedbackModel.eligibleTarget(row) != nil }
        #expect(ReflectionFeedbackModel.eligibleTarget(FeedbackFixture.savedRow(text: "  \(FeedbackFixture.reflection)\n"))
            == FeedbackFixture.target)
        #expect(!eligible(FeedbackFixture.savedRow(text: String(repeating: "a", count: 19))))
        #expect(eligible(FeedbackFixture.savedRow(text: String(repeating: "a", count: 20))))
        #expect(eligible(FeedbackFixture.savedRow(text: String(repeating: "😀", count: 10))), "10 emoji are 20 UTF-16 units")
        #expect(eligible(FeedbackFixture.savedRow(text: String(repeating: "a", count: 2_000))))
        #expect(!eligible(FeedbackFixture.savedRow(text: String(repeating: "😀", count: 1_001))), "2002 UTF-16 units")
        #expect(!eligible(FeedbackFixture.savedRow(exampleId: nil)))
        #expect(!eligible(FeedbackFixture.savedRow(exampleId: "  ")))
        #expect(!eligible(FeedbackFixture.savedRow(feedbackText: "Already has feedback from the history read.")))
        for state in [PendingReflectionItem.SyncState.pending, .sent, .synced, .rejected] {
            let local = ReflectionRow(local: PendingReflectionItem(
                bookId: FeedbackFixture.bookId, chapterN: FeedbackFixture.chapterN,
                exampleId: FeedbackFixture.exampleId, text: FeedbackFixture.reflection, syncState: state
            ))
            #expect(!eligible(local), "a \(state) row is not server-confirmed")
        }
    }

    /// What asking sends is readable on screen, not only spoken. The sentence is
    /// drawn inside the control, whose accessibility label replaces what it
    /// draws, so VoiceOver reads the sentence once: as the hint.
    @Test("the request control shows what it sends, and VoiceOver reads it once")
    func requestSaysWhatItSendsOnce() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SocialFeature/Views/Reflections/ReflectionsView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let start = try #require(source.range(of: "private var requestButton: some View {"))
        let end = try #require(source.range(of: "private func arriving(", range: start.upperBound..<source.endIndex))
        let request = source[start.upperBound..<end.lowerBound]
        #expect(request.components(separatedBy: ".accessibilityHint(ReflectionFeedbackCopy.requestHint)").count == 2)
        let shown = try #require(request.range(of: "Text(ReflectionFeedbackCopy.requestHint)"), "the sentence is not drawn")
        let style = try #require(request.range(of: ".buttonStyle("))
        #expect(shown.upperBound < style.lowerBound, "drawn outside the control, the sentence is a second VoiceOver stop")
        #expect(request[style.upperBound...].contains(".accessibilityLabel(ReflectionFeedbackCopy.requestAccessibility)"))
    }

    // Invariant 7: the route caches the feedback server-side, but no read returns it.
    @Test("no feedback copy claims the feedback was saved")
    func copyNeverClaimsSaved() {
        let error = UserFacingError(category: .serviceUnavailable)
        let copy = [
            ReflectionFeedbackCopy.request, ReflectionFeedbackCopy.requestAccessibility,
            ReflectionFeedbackCopy.requestHint, ReflectionFeedbackCopy.heading, ReflectionFeedbackCopy.arriving,
            ReflectionFeedbackCopy.incomplete, ReflectionFeedbackCopy.partialNote, ReflectionFeedbackCopy.retry,
            ReflectionFeedbackCopy.retryAccessibility, ReflectionFeedbackCopy.arrivingAccessibility("x"),
            ReflectionFeedbackCopy.completeAccessibility("x"),
            ReflectionFeedbackCopy.incompleteAccessibility(partial: "x", error: error),
            ReflectionFeedbackCopy.incompleteAccessibility(partial: "", error: error),
        ]
        #expect(copy.allSatisfy { !$0.lowercased().contains("save") })
    }
}
