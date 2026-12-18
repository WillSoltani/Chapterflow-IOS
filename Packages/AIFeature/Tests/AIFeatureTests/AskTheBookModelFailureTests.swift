import Foundation
import Testing
import CoreKit
@testable import Networking
@testable import AIFeature

// Fixtures: `DeployedAsk` (AskTestSupport.swift) quotes
// `~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts` @ `ef6f6a7ee`.

/// Red-team G (NL-app-store-submission-07): nothing leaves the device before the
/// account agrees to the AI-processing disclosure.
@MainActor
@Suite("AskConsentTests")
struct AskConsentTests {

    @Test("without consent the repository records zero calls and the disclosure is requested")
    func noConsentNoCall() async {
        let repository = ScriptedAIRepository()
        let consent = TestConsent.store()
        let model = AskTheBookModel(bookId: "b-consent", repository: repository, consent: consent)
        model.inputText = "What is a habit loop?"

        await model.sendQuestion()

        #expect(repository.calls.isEmpty)
        #expect(model.isDisclosurePresented)
        #expect(model.phase == .idle)
        #expect(model.inputText == "What is a habit loop?")
        #expect(!model.canSend, "no second send while the disclosure is up")
        await model.sendQuestion()
        #expect(repository.calls.isEmpty)
    }

    @Test("Not now sends nothing, records nothing and keeps the question")
    func notNowKeepsTheQuestion() async {
        let repository = ScriptedAIRepository()
        let consent = TestConsent.store()
        let model = AskTheBookModel(bookId: "b-consent", repository: repository, consent: consent)
        model.inputText = "What is a habit loop?"
        await model.sendQuestion()

        model.declineAIProcessing()

        #expect(!model.isDisclosurePresented)
        #expect(repository.calls.isEmpty)
        #expect(model.inputText == "What is a habit loop?")
        #expect(!consent.isGranted(forAccount: repository.consentNamespace))
        await model.agreeToAIProcessing() // a late Agree after Not now does nothing
        #expect(repository.calls.isEmpty)
    }

    @Test("Agree records consent and sends the pending question exactly once")
    func agreeSendsOnce() async {
        let repository = ScriptedAIRepository([.answer(["An answer."])])
        let consent = TestConsent.store()
        let model = AskTheBookModel(bookId: "b-consent", repository: repository, consent: consent)
        model.inputText = "What is a habit loop?"
        await model.sendQuestion()
        #expect(repository.calls.isEmpty)

        await model.agreeToAIProcessing()
        await model.agreeToAIProcessing() // a double tap

        #expect(repository.calls.map(\.question) == ["What is a habit loop?"])
        #expect(consent.isGranted(forAccount: repository.consentNamespace))
        #expect(!model.isDisclosurePresented)
        #expect(model.messages.map(\.answer) == ["An answer."])

        model.inputText = "A follow-up"
        await model.sendQuestion()
        #expect(!model.isDisclosurePresented, "asked once per account")
        #expect(repository.calls.count == 2)
    }

    @Test("consent is per account: B is asked even after A agreed on the same store")
    func consentIsPerAccount() async {
        let consent = TestConsent.store()
        let accountA = ScriptedAIRepository(consentNamespace: "account-v1-a")
        let modelA = AskTheBookModel(bookId: "b-consent", repository: accountA, consent: consent)
        modelA.inputText = "Q"
        await modelA.sendQuestion()
        await modelA.agreeToAIProcessing()
        #expect(accountA.calls.count == 1)

        let accountB = ScriptedAIRepository(consentNamespace: "account-v1-b")
        let modelB = AskTheBookModel(bookId: "b-consent", repository: accountB, consent: consent)
        modelB.inputText = "Q"
        await modelB.sendQuestion()

        #expect(accountB.calls.isEmpty)
        #expect(modelB.isDisclosurePresented)
    }

    @Test("an account with no namespace is never granted, so Agree sends nothing")
    func emptyNamespaceSendsNothing() async {
        let repository = ScriptedAIRepository(consentNamespace: "")
        let model = AskTheBookModel(bookId: "b-consent", repository: repository, consent: TestConsent.store())
        model.inputText = "Q"
        await model.sendQuestion()

        await model.agreeToAIProcessing()

        #expect(repository.calls.isEmpty)
    }
}

/// Red-team I (CL-123): after any failure the typed question is back in the
/// input, and Try again sends it once, only when a new attempt could succeed.
/// HTTP failures go through the real `APIClient` and `ErrorMapper`.
@MainActor
@Suite("AskTheBookModelFailureTests")
struct AskTheBookModelFailureTests {

    struct Failure: Sendable, CustomTestStringConvertible {
        let name: String
        let status: Int
        let headers: [String: String]
        let body: String?
        let retryable: Bool
        var testDescription: String { name }
    }

    nonisolated static let failures: [Failure] = [
        Failure(
            name: "429 question_limit (route.ts:101-104)", status: 429, headers: ["Content-Type": "application/json"],
            body: #"{"error":{"code":"question_limit","message":"Daily question limit reached (5/day)","requestId":"req-1"}}"#,
            retryable: false
        ),
        Failure(name: "offline (no response)", status: 0, headers: [:], body: nil, retryable: true),
        Failure(
            name: "503 ai_unavailable (route.ts:107-110)", status: 503, headers: ["Content-Type": "application/json"],
            body: #"{"error":{"code":"ai_unavailable","message":"AI features are not available","requestId":"req-1"}}"#,
            retryable: true
        ),
        Failure(
            name: "SSE error event (route.ts:336-341)", status: 200, headers: DeployedAsk.sseHeaders,
            body: DeployedAsk.failedBody(["In Chapter 3, "]), retryable: true
        ),
        Failure(
            name: "a close with no done", status: 200, headers: DeployedAsk.sseHeaders,
            body: DeployedAsk.truncatedBody(["In Chapter 3, "]), retryable: true
        ),
        Failure(
            name: "400 invalid_question (route.ts:46-49)", status: 400, headers: ["Content-Type": "application/json"],
            body: #"{"error":{"code":"invalid_question","message":"Question must be 1-500 characters","requestId":"req-1"}}"#,
            retryable: false
        ),
        Failure(
            name: "404 book_not_found (route.ts:121-124)", status: 404, headers: ["Content-Type": "application/json"],
            body: #"{"error":{"code":"book_not_found","message":"Book not found","requestId":"req-1"}}"#,
            retryable: false
        ),
        // W8-IOS-SERVER-PARITY (V8-01, V8-02): backend `220cc8ae` (`~/cf-wt/backend-integration`).
        Failure(
            name: "403 book_not_accessible (220cc8ae route.ts:119-124)", status: 403, headers: ["Content-Type": "application/json"],
            body: #"{"error":{"code":"book_not_accessible","message":"Start this book from your library to ask questions about it.","requestId":"req-1"}}"#,
            retryable: false
        ),
        Failure(
            name: "429 question_limit with Retry-After (220cc8ae route.ts:35-38)", status: 429,
            headers: ["Content-Type": "application/json", "Retry-After": "43200"],
            body: #"{"error":{"code":"question_limit","message":"You've asked all 5 of today's questions. You can ask more tomorrow.","requestId":"req-1"}}"#,
            retryable: false
        ),
    ]

    private static func stub(_ path: String, _ failure: Failure) {
        guard let body = failure.body else { return } // no stub: the transport fails (offline)
        AskStubURLProtocol.stub(path: path, .init(status: failure.status, headers: failure.headers, chunks: AskStub.chunks(body)))
    }

    @Test("inputText equals the typed question; Try again sends it once; none where it cannot succeed", arguments: failures)
    func questionKeptAndRetriedOnce(failure: Failure) async throws {
        let (bookId, path) = AskStub.freshBook()
        Self.stub(path, failure)
        let repository = LiveAIRepository(client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil)
        let model = AskTheBookModel(bookId: bookId, repository: repository, consent: TestConsent.granted("account-v1-a"))
        model.inputText = "What does Clear mean by identity?"

        await model.sendQuestion()

        #expect(model.inputText == "What does Clear mean by identity?")
        #expect(model.failedQuestion == "What does Clear mean by identity?")
        #expect(model.messages.isEmpty)
        #expect(model.phase.isRetryable == failure.retryable)
        #expect(!"\(model.phase)".contains("Error error"), "no raw localizedDescription")
        let attempts = AskStubURLProtocol.bodies(path: path).count
        #expect(attempts == 1)

        // Try again: the server now answers.
        AskStubURLProtocol.stub(path: path, .init(
            status: 200, headers: DeployedAsk.sseHeaders, chunks: AskStub.chunks(DeployedAsk.answerBody(["Recovered."]))
        ))
        await model.retry()

        let bodies = AskStubURLProtocol.bodies(path: path)
        if failure.retryable {
            #expect(bodies.count == 2, "one tap is one more POST")
            let lastBody = try #require(bodies.last)
            let resent = try #require(try JSONSerialization.jsonObject(with: lastBody) as? [String: Any])
            #expect(resent["question"] as? String == "What does Clear mean by identity?")
            #expect(model.messages.map(\.answer) == ["Recovered."])
            #expect(model.inputText.isEmpty, "success clears the input")
        } else {
            #expect(bodies.count == 1, "no Try again where it cannot succeed")
            #expect(model.inputText == "What does Clear mean by identity?")
        }
    }

    @Test("a 404 book_not_found says Ask isn't available for this book")
    func bookNotFoundCopy() async {
        let repository = ScriptedAIRepository([.fail([], AppError.notFound)])
        let model = AskTheBookModel(bookId: "b-404", repository: repository, consent: TestConsent.granted(for: repository))
        model.inputText = "Q"

        await model.sendQuestion()

        #expect(model.phase == .refused("Ask isn't available for this book yet."))
    }

    @Test("text typed during the request is not overwritten; Try again still sends the failed question")
    func newerTextIsNotOverwritten() async throws {
        let repository = GatedAIRepository()
        let model = AskTheBookModel(bookId: "b-keep", repository: repository, consent: TestConsent.granted(for: repository))
        model.inputText = "Original question"
        model.submit()
        #expect(await eventually { repository.callCount == 1 })

        model.inputText = "A different draft"
        repository.finish(throwing: AppError.offline)
        #expect(await eventually { model.phase == .offline })

        #expect(model.inputText == "A different draft")
        #expect(model.failedQuestion == "Original question")
        model.retryTapped()
        #expect(await eventually { repository.callCount == 2 })
        model.retryTapped() // a second tap while the first is in flight sends nothing
        repository.send(.token("Done."))
        repository.send(.done)
        repository.finish()
        #expect(await eventually { model.phase == .idle })
        #expect(repository.callCount == 2)
        #expect(model.messages.map(\.question) == ["Original question"])
        #expect(model.inputText == "A different draft")
    }
}

/// Red-team L (CR2-networking-auth-core-09, Ask half): the daily limit shows the
/// server's message and the next 00:00 UTC (the route's day key, route.ts:90) in
/// the user's time zone, offers no Try again and shows no remaining count.
@MainActor
@Suite("AskDailyLimitTests")
struct AskDailyLimitTests {

    /// 2026-10-01T20:30:00Z.
    nonisolated static let now = Date(timeIntervalSince1970: 1_790_886_600)
    /// 2026-10-02T00:00:00Z.
    nonisolated static let nextMidnightUTC = Date(timeIntervalSince1970: 1_790_899_200)

    private static func normalized(_ text: String?) -> String? {
        text?.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    @Test(
        "question_limit shows the server message and the next 00:00 UTC as local time",
        arguments: [
            ("America/Los_Angeles", "5:00 PM"),  // UTC-7 in October: 16:00-17:00 local, never "midnight"
            ("Asia/Tokyo", "9:00 AM"),
            ("UTC", "12:00 AM"),
        ]
    )
    func dailyLimitShowsServerMessageAndUTCReset(timeZoneID: String, expected: String) async throws {
        let (bookId, path) = AskStub.freshBook()
        AskStubURLProtocol.stub(path: path, .init(
            status: 429,
            headers: ["Content-Type": "application/json"],
            chunks: [DeployedAsk.envelope("question_limit", DeployedAsk.questionLimitMessage)]
        ))
        let repository = LiveAIRepository(client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil)
        let timeZone = try #require(TimeZone(identifier: timeZoneID))
        let model = AskTheBookModel(
            bookId: bookId,
            repository: repository,
            consent: TestConsent.granted("account-v1-a"),
            now: { Self.now },
            timeZone: timeZone,
            locale: Locale(identifier: "en_US")
        )
        model.inputText = "One more?"

        await model.sendQuestion()

        #expect(model.phase == .dailyLimit(message: DeployedAsk.questionLimitMessage, resetsAt: Self.nextMidnightUTC))
        #expect(Self.normalized(model.dailyLimitResetTime) == expected)
        #expect(!model.phase.isRetryable, "no Try again")
        #expect(!model.canSend, "no send that cannot succeed before the reset")
        #expect(model.inputText == "One more?")
    }

    @Test("the sheet's daily-limit copy never says midnight and shows no count")
    func sheetCopy() throws {
        let sheet = try AskSourceFile.read("Views/AskTheBookSheet.swift")
        #expect(!sheet.lowercased().contains("midnight"))
        #expect(!sheet.contains("remaining today"))
        #expect(!sheet.contains("remainingQuota"))
        #expect(sheet.contains("Questions reset at \\(time)."))
    }

    @Test("sending is possible again once the reset time has passed")
    func resetReopensSending() async {
        let clock = OSAllocatedTestClock(Self.now)
        let repository = ScriptedAIRepository([.fail([], FakeAIRepository.dailyLimitError), .answer(["Fresh."])])
        let model = AskTheBookModel(
            bookId: "b-reset",
            repository: repository,
            consent: TestConsent.granted(for: repository),
            now: { clock.now }
        )
        model.inputText = "Q"
        await model.sendQuestion()
        #expect(!model.canSend)

        clock.now = Self.nextMidnightUTC
        #expect(model.canSend)
        await model.sendQuestion()
        #expect(model.messages.map(\.answer) == ["Fresh."])
    }
}

/// A settable clock for the daily-limit tests.
final class OSAllocatedTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ start: Date) { value = start }

    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
