import Foundation
import Testing
import CoreKit
@testable import Networking
@testable import AIFeature

// Fixtures: `DeployedAsk` (AskTestSupport.swift) quotes
// `~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts` @ `ef6f6a7ee`:
// headers :237-244 / :384-391, tokens :226-228 / :300-305, done :231-232 / :309-311,
// error event :336-341, envelopes via `_lib/http.ts:141-153`.

/// Red-team C (CL-006): `LiveAIRepository` over a real `APIClient` serving the
/// deployed `text/event-stream` body. At the wave base the same request failed with
/// `AppError.decoding` ("Unexpected character d"), because the client JSON-decoded
/// a `BookAskResponse`.
@MainActor
@Suite("AskStreamContractTests")
struct AskStreamContractTests {

    private static func stub(_ path: String, status: Int = 200, headers: [String: String] = DeployedAsk.sseHeaders, chunks: [Data]) {
        AskStubURLProtocol.stub(path: path, .init(status: status, headers: headers, chunks: chunks))
    }

    private static func drain(_ stream: AsyncThrowingStream<AskStreamUpdate, any Error>) async -> ([AskStreamUpdate], (any Error)?) {
        var updates: [AskStreamUpdate] = []
        do {
            for try await update in stream { updates.append(update) }
            return (updates, nil)
        } catch {
            return (updates, error)
        }
    }

    private static func model(bookId: String, chapterCount: Int? = 12) -> AskTheBookModel {
        let repository = LiveAIRepository(client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil)
        return AskTheBookModel(
            bookId: bookId,
            repository: repository,
            chapterCount: chapterCount,
            consent: TestConsent.granted("account-v1-a")
        )
    }

    @Test("LiveAIRepository over APIClient serving the deployed body returns the concatenated answer")
    func liveRepositoryReturnsTheConcatenatedAnswer() async throws {
        let (bookId, path) = AskStub.freshBook()
        Self.stub(path, chunks: AskStub.chunks(DeployedAsk.answerBody(DeployedAsk.liveTokens)))
        let model = Self.model(bookId: bookId)
        model.inputText = "What is a habit loop?"

        await model.sendQuestion()

        #expect(model.phase == .idle)
        #expect(model.messages.map(\.answer) == [DeployedAsk.liveTokens.joined()])
        #expect(model.messages.first?.question == "What is a habit loop?")
        #expect(model.messages.first?.citations == [3])
        #expect(model.inputText.isEmpty)
        #expect(AskStubURLProtocol.bodies(path: path).count == 1, "one send is exactly one POST")
    }

    /// Where a split falls: nowhere (one chunk, as a buffering proxy delivers it),
    /// or inside `data:`, between the two line feeds of every event boundary, and
    /// after the first byte of every multi-byte character.
    enum Split: String, CaseIterable, Sendable {
        case oneChunk
        case everyBoundaryAndCharacter

        func cuts(_ body: String) -> [Int] {
            guard self == .everyBoundaryAndCharacter else { return [] }
            let bytes = Array(body.utf8)
            var cuts = [3]
            for index in bytes.indices.dropLast() {
                if bytes[index] == 0x0A, bytes[index + 1] == 0x0A { cuts.append(index + 1) }
                if bytes[index] >= 0xC0 { cuts.append(index + 1) }
            }
            return cuts.sorted()
        }
    }

    @Test(
        "both exits (route.ts:209-235 cached, :300-311 live) stream the same way, however the bytes are split",
        arguments: [DeployedAsk.cachedTokens, DeployedAsk.liveTokens], Split.allCases
    )
    func bothExitsAnySplit(tokens: [String], split: Split) async throws {
        let (bookId, path) = AskStub.freshBook()
        let body = DeployedAsk.answerBody(tokens)
        let cuts = split.cuts(body)
        if split == .everyBoundaryAndCharacter { #expect(cuts.count > tokens.count) }
        AskStubURLProtocol.stub(path: path, .init(
            status: 200, headers: DeployedAsk.sseHeaders, chunks: AskStub.chunks(body, cuts: cuts)
        ))
        let repository = LiveAIRepository(client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil)

        let (updates, error) = await Self.drain(
            repository.askBook(bookId: bookId, question: "Q?", selectionContext: nil, tone: nil, chapterNumber: nil, history: nil)
        )

        #expect(error == nil)
        #expect(updates == tokens.map(AskStreamUpdate.token) + [.done])
    }

    @Test("an SSE error event ends the attempt as a retryable failure that shows the event's message")
    func errorEventIsARetryableFailure() async throws {
        let (bookId, path) = AskStub.freshBook()
        Self.stub(path, chunks: AskStub.chunks(DeployedAsk.failedBody(["In Chapter 3, "])))
        let repository = LiveAIRepository(client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil)

        let (updates, error) = await Self.drain(
            repository.askBook(bookId: bookId, question: "Q?", selectionContext: nil, tone: nil, chapterNumber: nil, history: nil)
        )

        #expect(updates == [.token("In Chapter 3, ")])
        #expect(error as? AskStreamFailure == .serverError(message: DeployedAsk.errorMessage))

        let model = Self.model(bookId: bookId)
        model.inputText = "Why?"
        await model.sendQuestion()
        #expect(model.phase == .error(DeployedAsk.errorMessage))
        #expect(model.phase.isRetryable)
        #expect(model.messages.isEmpty)
        #expect(model.inputText == "Why?")
    }

    @Test("a stream that closes with neither done nor error is an incomplete failure")
    func closeWithoutDoneIsIncomplete() async throws {
        let (bookId, path) = AskStub.freshBook()
        Self.stub(path, chunks: AskStub.chunks(DeployedAsk.truncatedBody(DeployedAsk.liveTokens)))
        let repository = LiveAIRepository(client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil)

        let (updates, error) = await Self.drain(
            repository.askBook(bookId: bookId, question: "Q?", selectionContext: nil, tone: nil, chapterNumber: nil, history: nil)
        )

        #expect(updates == DeployedAsk.liveTokens.map(AskStreamUpdate.token))
        #expect(error as? AskStreamFailure == .incomplete)
    }

    @Test("an unknown event type and a non-JSON data line are skipped without dropping later events")
    func unknownEventsAreSkipped() async throws {
        let (bookId, path) = AskStub.freshBook()
        let body = DeployedAsk.tokenLine("One ")
            + #"data: {"type":"ping"}"# + "\n\n"
            + "data: not json\n\n"
            + DeployedAsk.tokenLine("two.")
            + DeployedAsk.doneLine
        Self.stub(path, chunks: AskStub.chunks(body))
        let repository = LiveAIRepository(client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil)

        let (updates, error) = await Self.drain(
            repository.askBook(bookId: bookId, question: "Q?", selectionContext: nil, tone: nil, chapterNumber: nil, history: nil)
        )

        #expect(error == nil)
        #expect(updates == [.token("One "), .token("two."), .done])
    }

    @Test("a 429 question_limit envelope is the daily-limit error before any update")
    func questionLimitBeforeAnyUpdate() async throws {
        let (bookId, path) = AskStub.freshBook()
        Self.stub(
            path,
            status: 429,
            headers: ["Content-Type": "application/json"],
            chunks: [DeployedAsk.envelope("question_limit", DeployedAsk.questionLimitMessage)]
        )
        let repository = LiveAIRepository(client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil)

        let (updates, error) = await Self.drain(
            repository.askBook(bookId: bookId, question: "Q?", selectionContext: nil, tone: nil, chapterNumber: nil, history: nil)
        )

        #expect(updates.isEmpty)
        let appError = try #require(error as? AppError)
        #expect(appError.isDailyLimit)
        #expect(!appError.isRetryable)
        #expect(appError.errorDescription == DeployedAsk.questionLimitMessage)
    }

    @Test("a 200 application/json body (the JSON-era shape) is a failure, never an answer")
    func jsonSuccessIsNotAnAnswer() async throws {
        let (bookId, path) = AskStub.freshBook()
        Self.stub(
            path,
            headers: ["Content-Type": "application/json"],
            chunks: [Data(#"{"answer":"Not an SSE answer.","citations":[1],"remainingQuestions":4}"#.utf8)]
        )
        let model = Self.model(bookId: bookId)
        model.inputText = "Q?"

        await model.sendQuestion()

        #expect(model.messages.isEmpty)
        #expect(model.phase != .idle)
        #expect(model.phase != .asking)
        #expect(model.inputText == "Q?")
    }
}

/// Red-team E (CL-006 request body): the bytes `Endpoints.askBook` actually
/// encodes, captured from the wire. The route reads only `question`, `history`
/// (`{role, content}`, route.ts:57-87) and `chapterNumber` (:113); `context` and
/// `tone` are never read, and `{question, answer}` history entries are discarded.
@MainActor
@Suite("AskRequestBodyTests")
struct AskRequestBodyTests {

    private static func json(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func history(_ body: [String: Any]) throws -> [[String: String]] {
        let raw = try #require(body["history"] as? [[String: Any]])
        return raw.map { entry in entry.compactMapValues { $0 as? String } }
    }

    @Test("history is role/content, alternating, user-first; no context, tone or chapterNumber key")
    func followUpBodyShape() async throws {
        let (bookId, path) = AskStub.freshBook()
        AskStubURLProtocol.stub(path: path, .init(
            status: 200, headers: DeployedAsk.sseHeaders, chunks: AskStub.chunks(DeployedAsk.answerBody(["A1."]))
        ))
        let repository = LiveAIRepository(client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil)
        let model = AskTheBookModel(
            bookId: bookId,
            repository: repository,
            selectionContext: "A highlighted passage",
            tone: "direct",
            consent: TestConsent.granted("account-v1-a")
        )

        model.inputText = "  First question  "
        await model.sendQuestion()
        model.inputText = "Second question"
        await model.sendQuestion()
        model.inputText = "Third question"
        await model.sendQuestion()

        let bodies = try AskStubURLProtocol.bodies(path: path).map(Self.json)
        try #require(bodies.count == 3)
        #expect(Set(bodies[0].keys) == ["question"], "a first question omits history")
        #expect(bodies[0]["question"] as? String == "First question")
        #expect(Set(bodies[2].keys) == ["question", "history"])
        #expect(try Self.history(bodies[2]) == [
            ["role": "user", "content": "First question"],
            ["role": "assistant", "content": "A1."],
            ["role": "user", "content": "Second question"],
            ["role": "assistant", "content": "A1."],
        ])
        for body in bodies {
            #expect(body["context"] == nil)
            #expect(body["tone"] == nil)
            #expect(body["chapterNumber"] == nil)
        }
    }

    @Test("history stays within the route's caps: at most 10 entries, 1500 each, 6000 in total")
    func historyCaps() throws {
        let long = String(repeating: "\u{1F4D8}", count: 1_000) // 2 000 UTF-16 code units
        let messages = (1...8).map { index in
            AskMessage(question: "Question \(index)", selectionContext: nil, answer: long + " \(index)", citations: [])
        }

        let history = try #require(AskHistoryBuilder.history(from: messages))

        #expect(history.count <= 10)
        #expect(history.count.isMultiple(of: 2))
        #expect(history.allSatisfy { $0.content.utf16.count <= 1_500 })
        #expect(history.reduce(0) { $0 + $1.content.utf16.count } <= 6_000)
        #expect(history.enumerated().allSatisfy { $0.element.role == ($0.offset.isMultiple(of: 2) ? .user : .assistant) })
        // The newest exchanges are the ones kept, in order.
        #expect(history.last?.content.hasSuffix(" 8") == false, "a truncated answer drops its tail")
        #expect(history.dropLast().last?.content == "Question 8")
        // A surrogate pair is never split by truncation.
        #expect(history.allSatisfy { String(decoding: Array($0.content.utf16), as: UTF16.self) == $0.content })
    }

    @Test("more than five short exchanges keep only the newest five")
    func historyKeepsNewestFive() throws {
        let messages = (1...7).map { AskMessage(question: "Q\($0)", selectionContext: nil, answer: "A\($0)", citations: []) }

        let history = try #require(AskHistoryBuilder.history(from: messages))

        #expect(history.map(\.content) == ["Q3", "A3", "Q4", "A4", "Q5", "A5", "Q6", "A6", "Q7", "A7"])
    }

    @Test("a question over 500 characters is never sent; 500 is", arguments: [
        (String(repeating: "a", count: 500), true),
        (String(repeating: "a", count: 501), false),
        (String(repeating: "\u{1F4D8}", count: 250), true),  // 500 UTF-16 code units, as route.ts:47 counts
        (String(repeating: "\u{1F4D8}", count: 251), false),
    ])
    func questionLengthLimit(question: String, sendable: Bool) async {
        let repository = ScriptedAIRepository()
        let model = AskTheBookModel(bookId: "b-len", repository: repository, consent: TestConsent.granted(for: repository))
        model.inputText = question

        #expect(model.isQuestionTooLong == !sendable)
        #expect(model.canSend == sendable)
        await model.sendQuestion()

        #expect(repository.calls.count == (sendable ? 1 : 0))
        if !sendable {
            #expect(model.inputText == question, "the over-long question stays for editing")
        }
    }
}
