import CoreKit
import Foundation
import Testing
@testable import Networking

// Two 429s that last far longer than "a moment", as the server sends them (neither
// exit sends a `Retry-After` header):
// - `attempt_rate_limited`: five tries of one chapter quiz inside a sliding hour
//   (`_lib/quiz-submit-service.ts:417-424`, `details.retryAfterSeconds: 3600`);
// - `free_access_review_required`: the free-book check, over 24 hours or 30 days
//   (`_lib/abuse.ts:240-246`).

private let quizAttemptLimit = DeployedRateLimit(
    code: "attempt_rate_limited",
    message: "Too many quiz attempts. Please wait before trying again.",
    provenance: "_lib/quiz-submit-service.ts:417-424"
)

private let freeAccessReview = DeployedRateLimit(
    code: "free_access_review_required",
    message: "We detected unusual free-access activity from this browser. "
        + "Please try again later or contact support if this is a shared device.",
    provenance: "_lib/abuse.ts:240-246"
)

@Suite("ErrorMapper: 429s that last an hour or longer")
struct ErrorMapperLongWaitTests {

    @Test("a long wait is not retryable and never reads as a burst, with or without a Retry-After value",
          arguments: [quizAttemptLimit, freeAccessReview], [nil, 3600] as [TimeInterval?])
    func longWaitIsNotABurst(_ limit: DeployedRateLimit, _ retryAfter: TimeInterval?) {
        let error = ErrorMapper.map(status: 429, data: limit.body, retryAfter: retryAfter)

        #expect(error == .rateLimited(retryAfter: retryAfter), "a 429 stays .rateLimited")
        #expect(!error.isRetryable, "the server gives the same answer in a moment")
        #expect(!error.isDailyLimit, "neither one resets at the end of the server's day")
        #expect(error.serverEnvelope?.code == limit.code)
        let description = error.errorDescription ?? ""
        #expect(!description.contains("going a little fast"))
        #expect(!description.contains("in a moment"))
        #expect(!description.contains("browser"))
    }

    @Test("the quiz limit names the hour")
    func quizLimitCopy() {
        let error = ErrorMapper.map(status: 429, data: quizAttemptLimit.body, retryAfter: nil)
        #expect(error.errorDescription
            == "You've tried this quiz several times in the last hour. Please try again in about an hour.")
    }

    @Test("the free-book refusal is not an outage, offers no retry and names support")
    func freeBookRefusalUserFacing() throws {
        let error = ErrorMapper.map(status: 429, data: freeAccessReview.body, retryAfter: nil)
        let rendered = try #require(UserFacingError.mapping(error))

        #expect(rendered.title == "Free Book Not Opened")
        // The check can refuse on the network alone, and it can refuse a first free
        // book, so the words may claim neither this device nor an earlier book.
        #expect(rendered.message == "We can't open this free book right now. "
            + "Please try again later, or contact support if you share this device or network.")
        #expect(rendered.recovery == .none)
        #expect(error.errorDescription == rendered.message, "one wording on every surface")
    }
}
