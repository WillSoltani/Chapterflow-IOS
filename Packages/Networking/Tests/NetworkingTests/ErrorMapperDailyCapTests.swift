import CoreKit
import Foundation
import Testing
@testable import Networking

/// A deployed 429 envelope, with where the server sends it.
struct DeployedRateLimit: Sendable, CustomTestStringConvertible {
    let code: String
    let message: String
    /// The route file and lines at backend `ef6f6a7ee`, the revision these fixtures were read from.
    let provenance: String

    var testDescription: String { "429 \(code) (\(provenance))" }

    var body: Data {
        let json: [String: Any] = ["error": ["code": code, "message": message, "requestId": "req-dailycap0000000001"]]
        // swiftlint:disable:next force_try
        return try! JSONSerialization.data(withJSONObject: json)
    }
}

/// The four daily-cap 429 codes as an earlier deployment sent them (backend `ef6f6a7ee`;
/// DAILYCAP, Invariant 27). At that revision none of these exits sent a `Retry-After` header.
/// The Ask cap has moved since: production `e8ed5bbd6` words `question_limit` "You've asked all
/// N of today's questions. You can ask more tomorrow." (`ask/route.ts:120`, `:285`), still with
/// no header, and the campaign backend `220cc8ae` adds `Retry-After` to it
/// (``campaignQuestionLimit``). So the "no header" statement above, read at `ef6f6a7ee`, is kept
/// only for `rate_limited`, `submission_limit` and `nudge_limit` (``headerRuleDailyCaps``).
let deployedDailyCaps: [DeployedRateLimit] = [
    // At `ef6f6a7ee`: app/app/api/book/books/[bookId]/ask/route.ts:101-104 and :266-269
    // `bookErr(req, 429, "question_limit", `Daily question limit reached (${limit}/day)`)`, limit 5 Free / 20 Pro (:92-94).
    DeployedRateLimit(
        code: "question_limit",
        message: "Daily question limit reached (5/day)",
        provenance: "ask/route.ts:103, :268"
    ),
    // app/app/api/book/_lib/http.ts:428-434 (`enforceDailyUserLimit`, used by me/export/route.ts:110-117 with
    // resource "data exports"): `Daily limit reached for ${resource} (${limit}/day). Try again tomorrow.`
    DeployedRateLimit(
        code: "rate_limited",
        message: "Daily limit reached for data exports (5/day). Try again tomorrow.",
        provenance: "_lib/http.ts:428-434"
    ),
    // app/app/api/book/me/reflections/[bookId]/[chapterNumber]/feedback/route.ts:130
    DeployedRateLimit(
        code: "rate_limited",
        message: "Feedback already requested for this example today",
        provenance: "me/reflections/[bookId]/[chapterNumber]/feedback/route.ts:130"
    ),
    // app/app/api/book/me/books/[bookId]/chapters/[chapterNumber]/scenarios/route.ts:219-224
    // (SCENARIO_SUBMIT_DAILY_LIMIT = 20, :61).
    DeployedRateLimit(
        code: "submission_limit",
        message: "Daily scenario submission limit reached (20/day). Try again tomorrow.",
        provenance: "me/books/[bookId]/chapters/[chapterNumber]/scenarios/route.ts:219-224"
    ),
    // app/app/api/book/me/pairs/[partnerId]/nudge/route.ts:32
    DeployedRateLimit(
        code: "nudge_limit",
        message: "You can only nudge once per day",
        provenance: "me/pairs/[partnerId]/nudge/route.ts:32"
    ),
]

/// The daily-cap codes that keep the header rule: a `Retry-After` header marks a burst
/// (`rate_limited` is also the auth refresh's burst, `app/auth/refresh/route.ts:30, :69`,
/// `Retry-After: 30`). `question_limit` is the one code exempt from it (V8-02).
let headerRuleDailyCaps: [DeployedRateLimit] = deployedDailyCaps.filter { $0.code != "question_limit" }

/// The Ask daily cap on the campaign backend (`~/cf-wt/backend-integration` @ `220cc8ae`,
/// V2-23 `5128295b4`): `books/[bookId]/ask/route.ts:35-38` (`questionLimitResponse`, sent from
/// `:134` and `:299`) answers 429 `question_limit` with `Retry-After` = whole seconds to the next
/// UTC midnight (`secondsUntilNextUtcMidnight`, `:28-31`). Production (`e8ed5bbd6`, `:120`, `:285`)
/// sends the same code and message with no header.
let campaignQuestionLimit = DeployedRateLimit(
    code: "question_limit",
    message: "You've asked all 5 of today's questions. You can ask more tomorrow.",
    provenance: "ask/route.ts:35-38 (220cc8ae)"
)

/// Deployed 429s that are NOT daily caps: they keep today's burst behaviour.
let deployedBurstRateLimits: [DeployedRateLimit] = [
    // app/app/api/book/_lib/quiz-submit-service.ts:402-410 (`details.retryAfterSeconds`, no header)
    DeployedRateLimit(
        code: "attempt_cooldown",
        message: "Retake is temporarily locked after repeated failed attempts.",
        provenance: "_lib/quiz-submit-service.ts:405-407"
    ),
    // app/app/api/book/_lib/quiz-submit-service.ts:424-430
    DeployedRateLimit(
        code: "attempt_rate_limited",
        message: "Too many quiz attempts. Please wait before trying again.",
        provenance: "_lib/quiz-submit-service.ts:426-428"
    ),
    // app/app/api/book/_lib/abuse.ts:243-247
    DeployedRateLimit(
        code: "free_access_review_required",
        message: "We detected unusual free-access activity from this browser. Please try again later or contact support if this is a shared device.",
        provenance: "_lib/abuse.ts:243-247"
    ),
]

@Suite("ErrorMapper — daily-cap 429s (DAILYCAP)")
struct ErrorMapperDailyCapTests {

    @Test("a daily cap keeps the server message, is not retryable, and never says 'going a little fast'",
          arguments: deployedDailyCaps)
    func dailyCapIsNotABurst(_ cap: DeployedRateLimit) {
        let error = ErrorMapper.map(status: 429, data: cap.body, retryAfter: nil)

        guard case .rateLimited = error else {
            Issue.record("a 429 must stay .rateLimited, got \(error)")
            return
        }
        #expect(!error.isRetryable, "a daily cap cannot succeed on retry today")
        #expect(error.errorDescription == cap.message)
        #expect(!(error.errorDescription ?? "").contains("going a little fast"))
        #expect(error.isDailyLimit)
        #expect(error.serverEnvelope == AppError.ServerEnvelope(
            code: cap.code, message: cap.message, requestId: "req-dailycap0000000001"
        ))
        #expect(error.code == "rate_limited", "the case identifier is unchanged; the server code is in the envelope")
    }

    @Test("an empty daily-cap message falls back to limit copy, never 'going a little fast'")
    func emptyDailyCapMessage() {
        let body = Data(#"{"error":{"code":"question_limit","message":""}}"#.utf8)
        let error = ErrorMapper.map(status: 429, data: body, retryAfter: nil)
        #expect(error.isDailyLimit)
        #expect(!error.isRetryable)
        let description = error.errorDescription ?? ""
        #expect(!description.isEmpty)
        #expect(!description.contains("going a little fast"))
    }

    // W8-IOS-SERVER-PARITY (V8-02, authorized narrowing): `question_limit` left this argument
    // list; it is daily whatever the header says (`questionLimitIsDailyWhateverRetryAfterSays`).
    @Test("a daily-cap code with a Retry-After value keeps burst behaviour", arguments: headerRuleDailyCaps)
    func dailyCapCodeWithRetryAfterIsABurst(_ cap: DeployedRateLimit) {
        let error = ErrorMapper.map(status: 429, data: cap.body, retryAfter: 12)
        #expect(error == .rateLimited(retryAfter: 12))
        #expect(!error.isDailyLimit)
        #expect(error.isRetryable)
        #expect(error.serverEnvelope?.code == cap.code, "the burst 429 still keeps its envelope")
    }

    @Test("question_limit is the daily cap whatever Retry-After says, and the value is passed through")
    func questionLimitIsDailyWhateverRetryAfterSays() {
        for cap in [campaignQuestionLimit, deployedDailyCaps[0]] {
            for (retryAfter, hasHeader) in [(TimeInterval(43_200), true), (nil, true), (nil, false)] {
                let error = ErrorMapper.map(
                    status: 429, data: cap.body, retryAfter: retryAfter, hasRetryAfterHeader: hasHeader
                )
                #expect(error.isDailyLimit, "\(cap.provenance) retryAfter \(String(describing: retryAfter))")
                #expect(!error.isRetryable, "no Try again can clear a daily cap")
                #expect(error == .rateLimited(retryAfter: retryAfter), "the Retry-After value is still passed through")
                #expect(error.errorDescription == cap.message)
                #expect(error.serverEnvelope?.code == "question_limit")
            }
        }
    }

    @Test("a 429 with no envelope stays a retryable burst with today's copy")
    func noEnvelopeIsABurst() {
        for body in [Data(), Data("not json".utf8), Data(#"{"message":"no error key"}"#.utf8)] {
            let error = ErrorMapper.map(status: 429, data: body, retryAfter: nil)
            #expect(error == .rateLimited(retryAfter: nil))
            #expect(!error.isDailyLimit)
            #expect(error.serverEnvelope == nil)
            #expect(error.isRetryable)
            #expect(error.errorDescription == "You're going a little fast. Please try again in a moment.")
        }
    }

    @Test("a non-daily 429 code stays a retryable burst", arguments: deployedBurstRateLimits)
    func otherCodesStayBursts(_ burst: DeployedRateLimit) {
        let error = ErrorMapper.map(status: 429, data: burst.body, retryAfter: nil)
        #expect(error == .rateLimited(retryAfter: nil))
        #expect(!error.isDailyLimit)
        #expect(error.isRetryable)
        #expect(error.serverEnvelope?.code == burst.code, "the quiz timers keep their code for W3")
        #expect(error.serverEnvelope?.message == burst.message)
        #expect(error.errorDescription == "You're going a little fast. Please try again in a moment.")
    }
}

extension NetworkingTests {

    @Test("APIClient: a 429 question_limit (no Retry-After) is a non-retryable daily cap, one request")
    func dailyCapThroughAPIClient() async throws {
        StubURLProtocol.reset()
        let cap = deployedDailyCaps[0]
        StubURLProtocol.responder = { _ in .init(statusCode: 429, body: cap.body) }
        let (client, _) = TestFactory.client()

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected the daily cap")
        } catch let error as AppError {
            #expect(!error.isRetryable)
            #expect(error.isDailyLimit)
            #expect(error.errorDescription == cap.message)
            #expect(error.serverEnvelope?.code == "question_limit")
        }
        #expect(StubURLProtocol.requestCount == 1)
    }

    @Test("APIClient: a 429 question_limit WITH Retry-After (campaign backend, V2-23) is still the daily cap, one request")
    func questionLimitWithHeaderThroughAPIClient() async throws {
        StubURLProtocol.reset()
        let cap = campaignQuestionLimit
        StubURLProtocol.responder = { _ in .init(statusCode: 429, body: cap.body, headers: ["Retry-After": "43200"]) }
        let (client, _) = TestFactory.client()

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected the daily cap")
        } catch let error as AppError {
            #expect(error.isDailyLimit)
            #expect(!error.isRetryable)
            #expect(error == .rateLimited(retryAfter: 43_200), "the header value is passed through")
            #expect(error.errorDescription == cap.message)
        }
        #expect(StubURLProtocol.requestCount == 1)
    }

    @Test("APIClient: a no-envelope 429 with Retry-After: 7 stays a retryable burst honouring the header")
    func noEnvelopeRetryAfterStaysBurst() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 429, headers: ["Retry-After": "7"]) }
        let (client, _) = TestFactory.client()

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected a burst 429")
        } catch let error as AppError {
            #expect(error == .rateLimited(retryAfter: 7))
            #expect(error.isRetryable)
            #expect(error.errorDescription == "You're going a little fast. Try again in 7 seconds.")
        }
        #expect(StubURLProtocol.requestCount == 1)
    }

    @Test("APIClient: a rate_limited 429 with Retry-After: 30 (app/auth/refresh/route.ts:131-134) stays a burst")
    func rateLimitedWithRetryAfterStaysBurst() async throws {
        StubURLProtocol.reset()
        let body = DeployedRateLimit(
            code: "rate_limited",
            message: "Too many refresh attempts. Please retry shortly.",
            provenance: "app/auth/refresh/route.ts:132"
        ).body
        StubURLProtocol.responder = { _ in .init(statusCode: 429, body: body, headers: ["Retry-After": "30"]) }
        let (client, _) = TestFactory.client()

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected a burst 429")
        } catch let error as AppError {
            #expect(error == .rateLimited(retryAfter: 30))
            #expect(!error.isDailyLimit)
            #expect(error.isRetryable)
            #expect((error.errorDescription ?? "").contains("30 seconds"))
        }
        #expect(StubURLProtocol.requestCount == 1)
    }

    @Test("APIClient: a daily-cap code WITH a (malformed) Retry-After header keeps burst behaviour")
    func dailyCapCodeWithHeaderStaysBurst() async throws {
        StubURLProtocol.reset()
        let body = deployedDailyCaps[1].body
        StubURLProtocol.responder = { _ in .init(statusCode: 429, body: body, headers: ["Retry-After": "later"]) }
        let (client, _) = TestFactory.client()

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected a burst 429")
        } catch let error as AppError {
            #expect(error == .rateLimited(retryAfter: nil))
            #expect(!error.isDailyLimit, "a Retry-After header, even malformed, marks a burst")
            #expect(error.isRetryable)
        }
        #expect(StubURLProtocol.requestCount == 1)
    }
}
