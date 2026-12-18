import Foundation
import Testing
import CoreKit
@testable import Networking
@testable import AIFeature

// W8-IOS-SERVER-PARITY (V8-01, V8-02): two Ask answers the campaign backend
// (`~/cf-wt/backend-integration` @ `220cc8ae`, read only) sends, through the real
// `APIClient` and `ErrorMapper`:
// - 403 `book_not_accessible`, "Start this book from your library to ask questions about
//   it.": `app/app/api/book/books/[bookId]/ask/route.ts:113-125`, unless the plan is PRO or
//   the book id is in `unlockedBookIds` (`_lib/initial-chapter-content-core.ts:42-44`).
//   Production `e8ed5bbd6` sends the same at `:99-111`.
// - 429 `question_limit` with `Retry-After` = whole seconds to the next UTC midnight:
//   `ask/route.ts:35-38` (`questionLimitResponse`; `secondsUntilNextUtcMidnight` `:28-31`),
//   sent from `:134` and `:299` (V2-23 `5128295b4`). Production sends no header.

enum AskServerParity {
    static let notAccessibleMessage = "Start this book from your library to ask questions about it."
    static let questionLimitMessage = "You've asked all 5 of today's questions. You can ask more tomorrow."

    static func stubNotAccessible(_ path: String) {
        AskStubURLProtocol.stub(path: path, .init(
            status: 403,
            headers: ["Content-Type": "application/json"],
            chunks: [DeployedAsk.envelope("book_not_accessible", notAccessibleMessage)]
        ))
    }

    static func liveRepository() -> LiveAIRepository {
        LiveAIRepository(client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil)
    }
}

/// Red-team A (V8-01): the refusal says what to do next, with the route the host
/// offers at the moment the 403 arrives.
@MainActor
@Suite("AskServerParityTests")
struct AskServerParityTests {

    /// 2026-10-01T20:30:00Z.
    nonisolated static let now = Date(timeIntervalSince1970: 1_790_886_600)
    /// 2026-10-02T00:00:00Z.
    nonisolated static let nextMidnightUTC = Date(timeIntervalSince1970: 1_790_899_200)

    @Test("403 book_not_accessible: not retryable, question kept, one POST, the route read when the 403 arrives")
    func bookNotAccessibleOffersTheWayForward() async throws {
        let (bookId, path) = AskStub.freshBook()
        AskServerParity.stubNotAccessible(path)
        let model = AskTheBookModel(
            bookId: bookId,
            repository: AskServerParity.liveRepository(),
            consent: TestConsent.granted("account-v1-a")
        )
        // The host's state when the sheet opened says "unlock"; by the time the 403
        // arrives it says "start". The route the sheet offers is the one at the 403.
        var hostKind = AskAccessRoute.Kind.unlock
        var reads = 0
        var handOffs: [AskAccessRoute.Kind] = []
        model.accessRoute = {
            reads += 1
            let kind = hostKind
            return AskAccessRoute(kind: kind) { handOffs.append(kind) }
        }
        hostKind = .start
        model.inputText = "What is a habit loop?"

        await model.sendQuestion()

        #expect(model.phase == .notAccessible(route: .start))
        #expect(!model.phase.isRetryable, "no Try again: the server answers the same until the book is started")
        #expect(reads == 1, "the route is read once, when the 403 arrives")
        #expect(model.inputText == "What is a habit loop?", "the question is kept")
        #expect(model.failedQuestion == "What is a habit loop?")
        #expect(model.messages.isEmpty)
        #expect(AskStubURLProtocol.bodies(path: path).count == 1)

        await model.retry()
        #expect(AskStubURLProtocol.bodies(path: path).count == 1, "retry sends nothing")

        #expect(handOffs.isEmpty, "nothing is handed off until the reader taps")
        model.followAccessRoute()
        #expect(handOffs == [.start])
    }

    @Test("a host with no route (the reader) gets the not-accessible state with no way forward")
    func readerHostShowsTheCopyWithNoButton() async throws {
        let (bookId, path) = AskStub.freshBook()
        AskServerParity.stubNotAccessible(path)
        let model = AskTheBookModel(
            bookId: bookId,
            repository: AskServerParity.liveRepository(),
            consent: TestConsent.granted("account-v1-a")
        )
        model.inputText = "Q"

        await model.sendQuestion()

        #expect(model.phase == .notAccessible(route: nil))
        #expect(!model.phase.isRetryable)
        model.followAccessRoute() // nothing to follow: no crash, no request
        #expect(AskStubURLProtocol.bodies(path: path).count == 1)
    }

    @Test("an unknown 403 code stays a plain refusal, never the not-accessible state")
    func unknownForbiddenStaysARefusal() async throws {
        let (bookId, path) = AskStub.freshBook()
        AskStubURLProtocol.stub(path: path, .init(
            status: 403,
            headers: ["Content-Type": "application/json"],
            chunks: [DeployedAsk.envelope("some_future_code", "Not today.")]
        ))
        let model = AskTheBookModel(
            bookId: bookId,
            repository: AskServerParity.liveRepository(),
            consent: TestConsent.granted("account-v1-a")
        )
        var reads = 0
        model.accessRoute = {
            reads += 1
            return AskAccessRoute(kind: .start) {}
        }
        model.inputText = "Q"

        await model.sendQuestion()

        if case .refused = model.phase {} else { Issue.record("expected a refusal, got \(model.phase)") }
        #expect(reads == 0, "only book_not_accessible reads the route")
    }

    /// Red-team D, model side (V8-02).
    @Test("429 question_limit WITH Retry-After is the daily limit with the next-UTC-midnight reset, no Try again")
    func questionLimitWithRetryAfterIsTheDailyLimit() async throws {
        let (bookId, path) = AskStub.freshBook()
        AskStubURLProtocol.stub(path: path, .init(
            status: 429,
            // 2026-10-01T20:30:00Z to 2026-10-02T00:00:00Z.
            headers: ["Content-Type": "application/json", "Retry-After": "12600"],
            chunks: [DeployedAsk.envelope("question_limit", AskServerParity.questionLimitMessage)]
        ))
        let model = AskTheBookModel(
            bookId: bookId,
            repository: AskServerParity.liveRepository(),
            consent: TestConsent.granted("account-v1-a"),
            now: { Self.now },
            timeZone: try #require(TimeZone(identifier: "UTC")),
            locale: Locale(identifier: "en_US")
        )
        model.inputText = "One more?"

        await model.sendQuestion()

        #expect(model.phase == .dailyLimit(message: AskServerParity.questionLimitMessage, resetsAt: Self.nextMidnightUTC))
        #expect(!model.phase.isRetryable, "no Try again")
        #expect(!model.canSend, "no send that cannot succeed before the reset")
        #expect(model.dailyLimitResetTime != nil, "the existing reset line")
        #expect(model.inputText == "One more?")
        await model.retry()
        #expect(AskStubURLProtocol.bodies(path: path).count == 1)
    }

    @Test("a burst 429 (rate_limited with Retry-After) keeps Try again")
    func burstWithRetryAfterKeepsTryAgain() async throws {
        let (bookId, path) = AskStub.freshBook()
        AskStubURLProtocol.stub(path: path, .init(
            status: 429,
            headers: ["Content-Type": "application/json", "Retry-After": "30"],
            chunks: [DeployedAsk.envelope("rate_limited", "Too many requests.")]
        ))
        let model = AskTheBookModel(
            bookId: bookId,
            repository: AskServerParity.liveRepository(),
            consent: TestConsent.granted("account-v1-a"),
            now: { Self.now }
        )
        model.inputText = "Q"

        await model.sendQuestion()

        #expect(model.phase == .rateLimited(resetsAt: Self.now.addingTimeInterval(30)))
        #expect(model.phase.isRetryable)
    }
}
