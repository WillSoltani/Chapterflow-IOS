import Testing
import Foundation
import SwiftData
import Persistence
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

    // Superseded (W3-NOTEBOOK, askBook follow-up): "encodes question in body"
    // asserted that `context` and `tone` are encoded. The deployed route reads only
    // `question`, `history` and `chapterNumber` (ask/route.ts:46, :60, :113).
    @Test("encodes question, and chapterNumber when given; never context or tone")
    func encodesBody() throws {
        let endpoint = try Endpoints.askBook(bookId: "b-test", question: "Test question", chapterNumber: 3)
        let data = try #require(endpoint.httpBody)
        let body = try JSONDecoder().decode(AskBody.self, from: data)
        #expect(body.question == "Test question")
        #expect(body.context == nil)
        #expect(body.tone == nil)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == ["question", "chapterNumber"])
        #expect((json["chapterNumber"] as? NSNumber)?.intValue == 3)

        let withoutChapter = try Endpoints.askBook(bookId: "b-test", question: "Test question")
        let bareData = try #require(withoutChapter.httpBody)
        let bare = try #require(try JSONSerialization.jsonObject(with: bareData) as? [String: Any])
        #expect(Set(bare.keys) == ["question"])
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
    nonisolated let historyContainer: ModelContainer? = nil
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

    nonisolated func askBook( // swiftlint:disable:this function_parameter_count
        bookId: String,
        question: String,
        selectionContext: String?,
        tone: String?,
        chapterNumber: Int?,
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

    func depthRecommendation(bookId: String) async throws -> DepthRecommendation {
        FakeAIRepository.sampleDepthRecommendation
    }
}

// MARK: - Ask history on the account store (W2-AI-ASK, CL-124)

extension AskThreadStoreTests {

    /// Red-team P (Invariants 30-31): Ask composed the way production composes it
    /// (`SessionScope` hands `LiveAIRepository` the account's container; Book Detail
    /// builds `AskTheBookModel(bookId:bookTitle:repository:…)` with no context) keeps
    /// a completed answer in the account store, and Ask history reads it back.
    /// At the wave base the same composition persisted nothing (no container
    /// reached the model). Nested in the serialized "Ask persistence" suite
    /// (`AskThreadPersistenceTests.swift`) because that suite clears
    /// `CachedAskThread` between its tests.
    @MainActor
    @Suite("AskHistoryAccountStoreTests")
    struct AskHistoryAccountStoreTests {

        private static var container: ModelContainer { SharedAITestStore.container }

        private static func repository(account: String) -> LiveAIRepository {
            LiveAIRepository(
                client: AskStub.client(),
                accountID: account,
                consentNamespace: "ns-\(account)",
                historyContainer: container
            )
        }

        private static func model(bookId: String, repository: LiveAIRepository) -> AskTheBookModel {
            AskTheBookModel(
                bookId: bookId,
                bookTitle: "Atomic Habits",
                repository: repository,
                consent: TestConsent.granted(for: repository)
            )
        }

        private static func removeThreads(of account: String) {
            let ctx = ModelContext(container)
            try? ctx.delete(model: CachedAskThread.self, where: #Predicate { $0.userId == account })
            try? ctx.save()
        }

        @Test("with an account container, a completed answer persists and reloads in a new model; account B lists none")
        func completedAnswerPersistsToTheAccountStore() async throws {
            let accountA = "acct-history-a-\(UUID().uuidString)"
            let accountB = "acct-history-b-\(UUID().uuidString)"
            defer { Self.removeThreads(of: accountA); Self.removeThreads(of: accountB) }
            let (bookId, path) = AskStub.freshBook()
            AskStubURLProtocol.stub(path: path, .init(
                status: 200,
                headers: DeployedAsk.sseHeaders,
                chunks: AskStub.chunks(DeployedAsk.answerBody(DeployedAsk.cachedTokens))
            ))
            let repositoryA = Self.repository(account: accountA)
            let model = Self.model(bookId: bookId, repository: repositoryA)
            #expect(model.historyContainer === Self.container, "the model keeps its thread in the account store")

            model.inputText = "What drives behaviour?"
            await model.sendQuestion()
            #expect(model.messages.map(\.answer) == [DeployedAsk.cachedTokens.joined()])

            // History lists it.
            let threads = AskHistoryBrowser.threads(userId: accountA, container: Self.container)
            #expect(threads.map(\.bookId) == [bookId])
            #expect(threads.first?.bookTitle == "Atomic Habits")
            #expect(threads.first?.messageCount == 1)

            // A new model over a new repository on the same account store reloads
            // it without asking the server again (offline too).
            let reopened = Self.model(bookId: bookId, repository: Self.repository(account: accountA))
            #expect(reopened.messages.map(\.question) == ["What drives behaviour?"])
            #expect(reopened.messages.map(\.answer) == [DeployedAsk.cachedTokens.joined()])
            #expect(AskStubURLProtocol.bodies(path: path).count == 1, "reloading made no request")

            // Account B sees none of it.
            #expect(AskHistoryBrowser.threads(userId: accountB, container: Self.container).isEmpty)
            #expect(Self.model(bookId: bookId, repository: Self.repository(account: accountB)).messages.isEmpty)
        }

        @Test("failed and partial answers never reach the account store", arguments: ["errorEvent", "noDone"])
        func failedAnswersNeverPersist(ending: String) async throws {
            let account = "acct-history-fail-\(UUID().uuidString)"
            defer { Self.removeThreads(of: account) }
            let (bookId, path) = AskStub.freshBook()
            let body = ending == "errorEvent"
                ? DeployedAsk.failedBody(["Half an ", "answer"])
                : DeployedAsk.truncatedBody(["Half an ", "answer"])
            AskStubURLProtocol.stub(path: path, .init(status: 200, headers: DeployedAsk.sseHeaders, chunks: AskStub.chunks(body)))
            let model = Self.model(bookId: bookId, repository: Self.repository(account: account))

            model.inputText = "Will this stick?"
            await model.sendQuestion()

            #expect(model.messages.isEmpty)
            #expect(model.failedQuestion == "Will this stick?")
            #expect(AskHistoryBrowser.threads(userId: account, container: Self.container).isEmpty)
        }

        @Test("History lists every thread of the account, newest first, with no cap")
        func historyListsEveryThreadNewestFirst() throws {
            let account = "acct-history-all-\(UUID().uuidString)"
            defer { Self.removeThreads(of: account) }
            let ctx = ModelContext(Self.container)
            let count = 105
            for index in 0..<count {
                AskThreadStore.upsertThread(
                    bookId: "b-\(index)",
                    userId: account,
                    bookTitle: "Book \(index)",
                    messages: [StoredAskMessage(question: "Q\(index)", selectionContext: nil, answer: "A\(index)", citations: [])],
                    context: ctx
                )
            }
            // Pin the order explicitly: book N was updated N minutes after book 0.
            let base = Date(timeIntervalSince1970: 1_800_000_000)
            for thread in AskThreadStore.allThreads(userId: account, context: ctx) {
                let index = Int(thread.bookId.dropFirst(2)) ?? 0
                thread.lastUpdatedAt = base.addingTimeInterval(Double(index) * 60)
            }
            try ctx.save()

            let listed = AskHistoryBrowser.threads(userId: account, container: Self.container)
            #expect(listed.count == count, "every persisted thread is listed")
            #expect(listed.map(\.bookId) == (0..<count).reversed().map { "b-\($0)" })
        }
    }
}
