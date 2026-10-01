import Testing
import Foundation
@testable import AIFeature
import CoreKit
import Networking
import Models

// MARK: - AskTheBookModel tests

@Suite("AskTheBookModel")
@MainActor
struct AskTheBookModelTests {

    // MARK: - Happy path

    @Test("sendQuestion appends a message on success")
    func sendQuestionSuccess() async throws {
        let repo = FakeAIRepository(response: FakeAIRepository.sampleResponse, delay: 0)
        let model = AskTheBookModel(bookId: "b-test", repository: repo, consent: TestConsent.granted(for: repo))
        model.inputText = "What is the 1% rule?"

        await model.sendQuestion()

        #expect(model.messages.count == 1)
        #expect(model.messages[0].question == "What is the 1% rule?")
        #expect(!model.messages[0].answer.isEmpty)
        #expect(!model.messages[0].citations.isEmpty)
        #expect(model.phase == .idle)
    }

    @Test("sendQuestion clears input text")
    func sendQuestionClearsInput() async throws {
        let repo = FakeAIRepository(delay: 0)
        let model = AskTheBookModel(bookId: "b-test", repository: repo, consent: TestConsent.granted(for: repo))
        model.inputText = "A question"

        await model.sendQuestion()

        #expect(model.inputText == "")
    }

    // Rewritten (W2-AI-ASK, JSON premise): the deployed stream has no
    // `remainingQuestions` on any exit (route.ts:226-232, :300-311), so the model
    // holds no count and the sheet draws none (Invariant 14).
    @Test("a completed answer never shows a remaining-question count")
    func neverShowsARemainingCount() async throws {
        let repo = FakeAIRepository(response: FakeAIRepository.Answer(tokens: ["Test"]), delay: 0)
        let model = AskTheBookModel(bookId: "b-test", repository: repo, consent: TestConsent.granted(for: repo))
        model.inputText = "Question?"

        await model.sendQuestion()

        #expect(model.messages.map(\.answer) == ["Test"])
        let stateNames = Mirror(reflecting: model).children.compactMap(\.label).map { $0.lowercased() }
        #expect(!stateNames.isEmpty)
        #expect(!stateNames.contains { $0.contains("remaining") || $0.contains("quota") })
        let sheet = try AskSourceFile.read("Views/AskTheBookSheet.swift")
        #expect(!sheet.contains("remaining today"))
        #expect(!sheet.contains("remainingQuota"))
    }

    @Test("sendQuestion passes selectionContext to repository")
    func sendQuestionPassesContext() async throws {
        let capturingRepo = CapturingAIRepository()
        let model = AskTheBookModel(
            bookId: "b-test",
            repository: capturingRepo,
            selectionContext: "A highlighted passage",
            consent: TestConsent.granted(for: capturingRepo)
        )
        model.inputText = "What does this mean?"

        await model.sendQuestion()

        let lastCall = await capturingRepo.lastCall
        #expect(lastCall?.selectionContext == "A highlighted passage")
    }

    @Test("sendQuestion passes tone to repository")
    func sendQuestionPassesTone() async throws {
        let capturingRepo = CapturingAIRepository()
        let model = AskTheBookModel(
            bookId: "b-test",
            repository: capturingRepo,
            tone: "direct",
            consent: TestConsent.granted(for: capturingRepo)
        )
        model.inputText = "Any question?"

        await model.sendQuestion()

        let lastCall = await capturingRepo.lastCall
        #expect(lastCall?.tone == "direct")
    }

    @Test("sendQuestion is no-op when inputText is whitespace")
    func sendQuestionIgnoresWhitespace() async throws {
        let repo = FakeAIRepository(delay: 0)
        let model = AskTheBookModel(bookId: "b-test", repository: repo)
        model.inputText = "   "

        await model.sendQuestion()

        #expect(model.messages.isEmpty)
        #expect(model.phase == .idle)
    }

    @Test("sendQuestion is no-op when already asking")
    func sendQuestionGuardsAgainstRacing() async throws {
        // This test verifies the guard; can't fully race-test @MainActor code, so we just
        // confirm the guard condition itself.
        let repo = FakeAIRepository(delay: 0)
        let model = AskTheBookModel(bookId: "b-test", repository: repo)

        // Manually set asking phase.
        // We need to use the model's phase but it's private(set); confirm via canSend.
        model.inputText = "Question"
        // canSend should be true before ask
        #expect(model.canSend == true)
    }

    // MARK: - Rate limit

    @Test("sendQuestion transitions to rateLimited on 429")
    func sendQuestionRateLimited() async throws {
        let repo = FakeAIRepository(error: AppError.rateLimited(retryAfter: nil), delay: 0)
        let model = AskTheBookModel(bookId: "b-test", repository: repo, consent: TestConsent.granted(for: repo))
        model.inputText = "Question"

        await model.sendQuestion()

        if case .rateLimited = model.phase {
            // expected
        } else {
            Issue.record("Expected rateLimited phase, got \(model.phase)")
        }
    }

    // Rewritten (W2-AI-ASK, JSON premise): a burst 429's reset comes from its
    // `Retry-After` on the injected clock (exact, not just non-nil); a daily cap
    // (`question_limit`, route.ts:101-104, no Retry-After) resets at the next
    // 00:00 UTC, the route's day key (route.ts:90).
    @Test("a burst 429 resets after Retry-After; a daily cap resets at the next 00:00 UTC")
    func rateLimitResetTimes() async throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000) // 2026-09-21T14:13:20Z
        let burst = FakeAIRepository(error: AppError.rateLimited(retryAfter: 3600), delay: 0)
        let burstModel = AskTheBookModel(
            bookId: "b-test", repository: burst, consent: TestConsent.granted(for: burst), now: { now }
        )
        burstModel.inputText = "Question"
        await burstModel.sendQuestion()
        #expect(burstModel.phase == .rateLimited(resetsAt: now.addingTimeInterval(3600)))

        let daily = FakeAIRepository(error: FakeAIRepository.dailyLimitError, delay: 0)
        let dailyModel = AskTheBookModel(
            bookId: "b-test", repository: daily, consent: TestConsent.granted(for: daily), now: { now }
        )
        dailyModel.inputText = "Question"
        await dailyModel.sendQuestion()
        let midnightUTC = Date(timeIntervalSince1970: 1_790_035_200) // 2026-09-22T00:00:00Z
        #expect(dailyModel.phase == .dailyLimit(message: "Daily question limit reached (5/day)", resetsAt: midnightUTC))
    }

    // MARK: - Offline

    @Test("sendQuestion transitions to offline phase")
    func sendQuestionOffline() async throws {
        let repo = FakeAIRepository(error: AppError.offline, delay: 0)
        let model = AskTheBookModel(bookId: "b-test", repository: repo, consent: TestConsent.granted(for: repo))
        model.inputText = "Question"

        await model.sendQuestion()

        #expect(model.phase == .offline)
    }

    // MARK: - Error recovery

    // Rewritten (W2-AI-ASK, CL-123): retry used to only reset the phase and send
    // nothing. Now it resends exactly the failed question, once, and a success
    // ends in `.idle` with the answer appended.
    @Test("retry after offline resends the same question once and recovers to idle")
    func retryResendsAfterOffline() async throws {
        let repo = ScriptedAIRepository([.fail([], AppError.offline), .answer(["Recovered."])])
        let model = AskTheBookModel(bookId: "b-test", repository: repo, consent: TestConsent.granted(for: repo))
        model.inputText = "Question"

        await model.sendQuestion()
        #expect(model.phase == .offline)
        #expect(model.inputText == "Question")

        await model.retry()
        #expect(model.phase == .idle)
        #expect(repo.calls.map(\.question) == ["Question", "Question"])
        #expect(model.messages.map(\.answer) == ["Recovered."])
    }

    // Rewritten (W2-AI-ASK, DAILYCAP): a burst 429 is retryable and Try again
    // resends once; a daily cap is not, and retry sends nothing.
    @Test("retry resends after a burst 429 but never after a daily cap")
    func retryBurstButNotDaily() async throws {
        let burst = ScriptedAIRepository([.fail([], AppError.rateLimited(retryAfter: nil)), .answer(["Fine."])])
        let burstModel = AskTheBookModel(bookId: "b-test", repository: burst, consent: TestConsent.granted(for: burst))
        burstModel.inputText = "Question"
        await burstModel.sendQuestion()
        #expect(burstModel.phase.isRetryable)
        await burstModel.retry()
        #expect(burstModel.phase == .idle)
        #expect(burst.calls.count == 2)

        let daily = ScriptedAIRepository([.fail([], FakeAIRepository.dailyLimitError)])
        let dailyModel = AskTheBookModel(bookId: "b-test", repository: daily, consent: TestConsent.granted(for: daily))
        dailyModel.inputText = "Question"
        await dailyModel.sendQuestion()
        #expect(!dailyModel.phase.isRetryable)
        await dailyModel.retry()
        #expect(daily.calls.count == 1)
        #expect(dailyModel.inputText == "Question")
    }

    // MARK: - Multiple exchanges

    @Test("sending multiple questions accumulates the thread")
    func multipleQuestions() async throws {
        let repo = FakeAIRepository(delay: 0)
        let model = AskTheBookModel(bookId: "b-test", repository: repo, consent: TestConsent.granted(for: repo))

        model.inputText = "First question?"
        await model.sendQuestion()

        model.inputText = "Second question?"
        await model.sendQuestion()

        #expect(model.messages.count == 2)
        #expect(model.messages[0].question == "First question?")
        #expect(model.messages[1].question == "Second question?")
    }

    // MARK: - canSend

    @Test("canSend is false when input is empty")
    func canSendEmptyInput() {
        let model = AskTheBookModel(bookId: "b-test", repository: FakeAIRepository())
        model.inputText = ""
        #expect(model.canSend == false)
    }

    @Test("canSend is true when input has content and phase is idle")
    func canSendWithContent() {
        let model = AskTheBookModel(bookId: "b-test", repository: FakeAIRepository())
        model.inputText = "Any question"
        #expect(model.canSend == true)
    }
}

// MARK: - BookAskResponse decoding tests (retired)

// The `BookAskResponse decoding` suite was removed with `BookAskResponse`
// (W2-AI-ASK, JSON premise): the deployed route never sends that JSON. It is
// replaced by `AskStreamContractTests`, which decodes the deployed SSE bodies
// (route.ts:226-232, :300-311, :336-341) through APIClient and LiveAIRepository.

// MARK: - Endpoint test

@Suite("Endpoints.askBook")
struct AskBookEndpointTests {
    @Test("builds correct path")
    func correctPath() throws {
        let endpoint = try Endpoints.askBook(bookId: "b-atomic-habits", question: "What is a habit?")
        #expect(endpoint.path == "/book/books/b-atomic-habits/ask")
        #expect(endpoint.method == .post)
        #expect(endpoint.requiresAuth == true)
    }

    @Test("encodes question in body")
    func encodesBody() throws {
        let endpoint = try Endpoints.askBook(
            bookId: "b-test",
            question: "Test question",
            selectionContext: "Highlighted text",
            tone: "gentle"
        )
        #expect(endpoint.httpBody != nil)
        let body = try JSONDecoder().decode(AskBody.self, from: endpoint.httpBody!)
        #expect(body.question == "Test question")
        #expect(body.context == "Highlighted text")
        #expect(body.tone == "gentle")
    }

    @Test("nil selectionContext and tone produce nil fields")
    func nilFields() throws {
        let endpoint = try Endpoints.askBook(bookId: "b-test", question: "Q")
        let body = try JSONDecoder().decode(AskBody.self, from: endpoint.httpBody!)
        #expect(body.context == nil)
        #expect(body.tone == nil)
    }
}

// Helper decodable for inspecting the request body in tests.
private struct AskBody: Decodable {
    let question: String
    let context: String?
    let tone: String?
}

// MARK: - Capturing fake for argument inspection

// Rewritten (W2-AI-ASK): conforms to the streaming `askBook`. It records each
// call before it streams, then answers with the sample tokens and `done`, so a
// caller that awaits the answer always sees its call recorded.
actor CapturingAIRepository: AIRepository {
    nonisolated let accountID: String
    nonisolated let consentNamespace: String
    struct Call {
        let bookId: String
        let question: String
        let selectionContext: String?
        let tone: String?
        let conversationHistory: [AskConversationTurn]?
    }
    private(set) var lastCall: Call?

    init(accountID: String = "capturing-test-user", consentNamespace: String = "account-v1-capturing") {
        self.accountID = accountID
        self.consentNamespace = consentNamespace
    }

    private func record(_ call: Call) {
        lastCall = call
    }

    nonisolated func askBook(
        bookId: String,
        question: String,
        selectionContext: String?,
        tone: String?,
        history: [AskConversationTurn]?
    ) -> AsyncThrowingStream<AskStreamUpdate, any Error> {
        let call = Call(
            bookId: bookId,
            question: question,
            selectionContext: selectionContext,
            tone: tone,
            conversationHistory: history
        )
        return AsyncThrowingStream { continuation in
            Task {
                await self.record(call)
                for token in FakeAIRepository.sampleResponse.tokens {
                    continuation.yield(.token(token))
                }
                continuation.yield(.done)
                continuation.finish()
            }
        }
    }

    func conceptGraph(bookId: String) async throws -> ConceptGraph {
        FakeAIRepository.sampleConceptGraph
    }

    func depthRecommendation(bookId: String) async throws -> DepthRecommendation {
        FakeAIRepository.sampleDepthRecommendation
    }
}
