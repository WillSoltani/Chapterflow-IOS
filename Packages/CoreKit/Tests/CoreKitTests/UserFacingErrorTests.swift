import Foundation
import Testing
@testable import CoreKit

@Suite("UserFacingError privacy boundary")
struct UserFacingErrorTests {
    @Test("AppError cases map to closed reviewed categories")
    func mapsClosedCategories() throws {
        #expect(try mapped(.offline).category == .connection)
        #expect(try mapped(.unauthenticated).category == .authentication)
        #expect(try mapped(.reauthRequired).category == .authentication)
        #expect(try mapped(.forbidden).category == .permission)
        #expect(try mapped(.notFound).category == .contentUnavailable)
        #expect(try mapped(.decoding(TestFailure())).category == .unexpectedResponse)
        #expect(try mapped(.verifierUnavailable).category == .serviceUnavailable)
        #expect(try mapped(.rateLimited(retryAfter: 42)).category == .serviceUnavailable)
        #expect(try mapped(.invalidInput("private input")).category == .serviceUnavailable)
        #expect(try mapped(.server(code: "private", message: "private", requestId: nil)).category == .serviceUnavailable)
    }

    @Test("cancellation remains cancellation and is not renderable")
    func cancellationIsNotMapped() {
        #expect(UserFacingError.mapping(CancellationError()) == nil)
    }

    @Test("a cancelled URL task is cancellation too, never 'Temporarily Unavailable'")
    func urlCancellationIsNotMapped() {
        #expect(UserFacingError.mapping(URLError(.cancelled)) == nil)
        #expect(UserFacingError.mapping(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)) == nil)
        #expect(UserFacingError.mapping(URLError(.timedOut))?.category == .serviceUnavailable)
    }

    // MARK: TYPED4XX / DAILYCAP (W2-AI-ASK, red-team N)

    @Test("402 maps to an upgrade category and 403 chapter_locked to a locked-content category")
    func refusalsMapToTheirOwnCategories() throws {
        let upgrade = try mapped(.server(code: "paywall_book_limit", message: "m", requestId: nil, refusal: .paymentRequired))
        #expect(upgrade.category == .upgradeRequired)
        #expect(upgrade.category != .serviceUnavailable)
        #expect(upgrade.title != "Temporarily Unavailable")
        #expect(upgrade.recovery == .none)

        let anyCode402 = try mapped(.server(code: "", message: "", requestId: nil, refusal: .paymentRequired))
        #expect(anyCode402.category == .upgradeRequired)

        for code in ["chapter_locked", "book_not_started"] {
            let locked = try mapped(.server(code: code, message: "m", requestId: nil, refusal: .forbidden))
            #expect(locked.category == .lockedContent, "\(code)")
            #expect(locked.category != .permission)
            #expect(locked.message != "ChapterFlow couldn't access this account-backed information.")
            #expect(locked.recovery == .none)
        }
    }

    @Test("a typed account_deleted keeps the permission category but offers no retry")
    func accountDeletedKeepsPermission() throws {
        let rendered = try mapped(.server(code: "account_deleted", message: "m", requestId: nil, refusal: .forbidden))
        #expect(rendered.category == .permission)
        #expect(rendered.recovery == .none)
    }

    // No screen in the app verifies the email of a signed-in reader, so the copy
    // names support instead of asking for a step the reader cannot take here.
    @Test("a typed email_verification_required names the email and support, with no retry")
    func emailVerificationNamesTheEmail() throws {
        let requestId = "req-observe1234567890"
        let rendered = try mapped(.server(
            code: "email_verification_required", message: "m", requestId: requestId, refusal: .forbidden
        ))
        #expect(rendered.title == "Email Not Verified")
        #expect(rendered.message == "We need a verified email address before we can open a free book. "
            + "Please contact support for help.")
        #expect(rendered.recovery == .none)
        #expect(rendered.requestId == requestId)
    }

    // W6-STORE-INTEGRITY (V5-19, red-team E): the two reasons the download GETs and the plan
    // route send are told apart in the one reason switch, with no new copy.
    @Test("a typed book_not_unlocked is locked content and a typed pro_required is upgrade-required")
    func typedBookNotUnlockedIsLockedAndProRequiredIsUpgrade() throws {
        let requestId = "req-observe1234567890"
        let locked = try mapped(.server(
            code: "book_not_unlocked", message: "m", requestId: requestId, refusal: .forbidden
        ))
        #expect(locked.category == .lockedContent)
        #expect(locked.category != .permission)
        #expect(locked.recovery == .none)
        #expect(locked.requestId == requestId)
        #expect(locked.message == UserFacingError(category: .lockedContent).message, "no new string")

        let pro = try mapped(.server(
            code: "pro_required", message: "m", requestId: requestId, refusal: .forbidden
        ))
        #expect(pro.category == .upgradeRequired)
        #expect(pro.category != .permission)
        #expect(pro.recovery == .none)
        #expect(pro.requestId == requestId)
        #expect(pro.message == UserFacingError(category: .upgradeRequired).message, "no new string")

        // A bare 403 is unchanged: the permission category.
        #expect(try mapped(.forbidden).category == .permission)
    }

    // W8-IOS-SERVER-PARITY (V8-01): the Ask route's 403 `book_not_accessible`
    // (`books/[bookId]/ask/route.ts:113-125` at backend `220cc8ae`, `:99-111` in production
    // `e8ed5bbd6`) is sent unless the plan is PRO or the book is unlocked
    // (`_lib/initial-chapter-content-core.ts:42-44`): locked content, never "no access".
    @Test("a typed book_not_accessible is locked content with no retry and no new string")
    func typedBookNotAccessibleIsLockedContent() throws {
        let requestId = "req-observe1234567890"
        let rendered = try mapped(.server(
            code: "book_not_accessible",
            message: "Start this book from your library to ask questions about it.",
            requestId: requestId,
            refusal: .forbidden
        ))
        #expect(rendered.category == .lockedContent)
        #expect(rendered.category != .permission)
        #expect(rendered.recovery == .none)
        #expect(rendered.requestId == requestId)
        #expect(rendered.message == UserFacingError(category: .lockedContent).message, "no new string")
    }

    @Test("only the two refusals of the free-book check count as one")
    func freeBookRefusals() throws {
        #expect(try mapped(.rateLimited(retryAfter: nil, scope: .freeBookReview)).isFreeBookRefusal)
        #expect(try mapped(.server(
            code: "email_verification_required", message: "m", requestId: nil, refusal: .forbidden
        )).isFreeBookRefusal)

        #expect(try !mapped(.rateLimited(retryAfter: nil, scope: .quizAttempts)).isFreeBookRefusal)
        #expect(try !mapped(.server(
            code: "chapter_locked", message: "m", requestId: nil, refusal: .forbidden
        )).isFreeBookRefusal)
        #expect(try !mapped(.offline).isFreeBookRefusal)
    }

    @Test("a daily cap has its own fixed copy and no retry; a burst 429 is unchanged")
    func dailyCapCategory() throws {
        let envelope = AppError.ServerEnvelope(code: "question_limit", message: "Daily question limit reached (5/day)", requestId: nil)
        let daily = try mapped(.rateLimited(retryAfter: nil, envelope: envelope, scope: .daily))
        #expect(daily.category == .dailyLimitReached)
        #expect(daily.recovery == .none)
        #expect(!daily.message.contains("Daily question limit"), "fixed copy only, never backend text")

        let burst = try mapped(.rateLimited(retryAfter: nil, envelope: envelope, scope: .burst))
        #expect(burst.category == .serviceUnavailable)
        #expect(burst.recovery == .retry)

        let quiz = try mapped(.rateLimited(retryAfter: nil, envelope: envelope, scope: .quizAttempts))
        #expect(quiz.category == .requestNotCompleted, "never an outage that ends in a moment")
        #expect(quiz.recovery == .none)
    }

    @Test("values constructed without a refusal keep their pre-W2 categories")
    func unrefusedValuesUnchanged() throws {
        #expect(try mapped(.server(code: "paywall_book_limit", message: "m", requestId: nil)).category == .serviceUnavailable)
        // V2-12 (OWNER_DECISIONS §I) flipped this one line: a 400 refusal now has the reviewed
        // "Request not completed" category with no retry (RequestNotCompletedCategoryTests).
        let badRequest = try mapped(.server(code: "already_owned", message: "m", requestId: nil, refusal: .badRequest))
        #expect(badRequest.category == .requestNotCompleted)
        #expect(badRequest.recovery == .none)
        #expect(try mapped(.forbidden).category == .permission)
    }

    @Test("every new category has non-empty fixed copy and a distinct support code")
    func newCategoriesHaveFixedCopy() {
        let categories: [UserFacingError.Category] = [
            .upgradeRequired, .lockedContent, .dailyLimitReached, .freeBookNotOpened, .emailNotVerified,
        ]
        let expectedCodes = [
            "CF-BD-UPGRADE-001", "CF-BD-LOCKED-001", "CF-BD-LIMIT-001", "CF-BD-FREEBOOK-001", "CF-BD-EMAIL-001",
        ]
        for (category, code) in zip(categories, expectedCodes) {
            let error = UserFacingError(category: category, recovery: .none)
            #expect(!error.title.isEmpty)
            #expect(!error.message.isEmpty)
            #expect(error.title != "Temporarily Unavailable")
            #expect(error.supportCode.rawValue == code)
        }
    }

    @Test("server and arbitrary errors retain no technical or private text")
    func technicalDetailsAreDiscarded() throws {
        let secretMessage = "token=private-token book=private-book https://example.test/path?user=private"
        let server = try #require(UserFacingError.mapping(AppError.server(
            code: "PRIVATE_SERVER_CODE",
            message: secretMessage,
            requestId: "alice@example.com/private-request"
        )))
        let arbitrary = try #require(UserFacingError.mapping(NSError(
            domain: secretMessage,
            code: 99,
            userInfo: [NSLocalizedDescriptionKey: secretMessage]
        )))

        for rendered in [String(reflecting: server), String(reflecting: arbitrary)] {
            #expect(!rendered.contains("private-token"))
            #expect(!rendered.contains("private-book"))
            #expect(!rendered.contains("example.test"))
            #expect(!rendered.contains("PRIVATE_SERVER_CODE"))
            #expect(!rendered.contains("alice@example.com"))
        }
        #expect(server.requestId == nil)
    }

    @Test("only an allowlisted correlation ID survives")
    func requestIdIsSanitized() throws {
        let safe = "req-observe1234567890"
        let mappedSafe = try #require(UserFacingError.mapping(
            AppError.server(code: "ignored", message: "ignored", requestId: safe)
        ))
        #expect(mappedSafe.requestId == safe)

        let unsafe = [
            "req-shortcode",
            "550e8400-e29b-41d4-a716-446655440000",
            "req-550e8400e29b41d4a716446655440000",
            "req-private/book-id-1234",
        ]
        for requestId in unsafe {
            let error = UserFacingError(category: .serviceUnavailable, requestId: requestId)
            #expect(error.requestId == nil)
            #expect(!String(reflecting: error).contains(requestId))
        }
    }

    @Test("copy and support codes are fixed by category")
    func fixedCopyAndCodes() {
        let compatibility = UserFacingError.compatibility
        #expect(compatibility.title == "Reading Status Unavailable")
        #expect(compatibility.supportCode.rawValue == "CF-BD-COMPAT-001")
        #expect(!compatibility.message.isEmpty)
        #expect(compatibility.recovery == .retry)
    }

    private func mapped(_ error: AppError) throws -> UserFacingError {
        try #require(UserFacingError.mapping(error))
    }
}

private struct TestFailure: Error {}
