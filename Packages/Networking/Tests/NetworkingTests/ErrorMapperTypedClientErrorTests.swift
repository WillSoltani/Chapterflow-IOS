import CoreKit
import Foundation
import Testing
@testable import Networking

/// A deployed 4xx envelope, with where the server sends it.
struct DeployedClientError: Sendable, CustomTestStringConvertible {
    let status: Int
    let code: String
    let message: String
    /// The deployed route file and lines (backend `~/cf-wt/backend-ref` @ `ef6f6a7ee`).
    let provenance: String

    var testDescription: String { "\(status) \(code) (\(provenance))" }

    static let requestId = "req-typed4xx000000001"

    var body: Data {
        let json: [String: Any] = ["error": ["code": code, "message": message, "requestId": Self.requestId]]
        // swiftlint:disable:next force_try
        return try! JSONSerialization.data(withJSONObject: json)
    }

    var envelope: AppError.ServerEnvelope {
        AppError.ServerEnvelope(code: code, message: message, requestId: Self.requestId)
    }

    func mapped() -> AppError {
        ErrorMapper.map(status: status, data: body, retryAfter: nil)
    }
}

/// Every deployed 402 (TYPED4XX, Invariant 26).
let deployed402s: [DeployedClientError] = [
    // app/app/api/book/_lib/ensure-book-started.ts:198-214 (`details {unlockedBooksCount, freeBookSlots, price, benefits}`)
    DeployedClientError(
        status: 402,
        code: "paywall_book_limit",
        message: "You have reached your free book limit. Upgrade to Pro to continue.",
        provenance: "_lib/ensure-book-started.ts:200-203"
    ),
    // app/app/api/book/_lib/entitlement-repo.ts:315
    DeployedClientError(
        status: 402,
        code: "book_limit_reached",
        message: "Book limit reached. Upgrade required.",
        provenance: "_lib/entitlement-repo.ts:315"
    ),
]

/// The deployed 403s that are told apart (TYPED4XX), one fixture per `AppError.ForbiddenReason`.
/// `book_not_unlocked` and `pro_required` joined them in W6-STORE-INTEGRITY (V5-19); their
/// provenance is backend `f6c776d`.
let deployedTyped403s: [DeployedClientError] = [
    // app/app/api/book/_lib/content-service.ts:234-236 (also :267-269; me/reflections/[bookId]/[chapterNumber]/route.ts:82)
    DeployedClientError(
        status: 403,
        code: "chapter_locked",
        message: "This chapter is locked.",
        provenance: "_lib/content-service.ts:235, :268"
    ),
    // app/app/api/book/_lib/content-service.ts:227-232 (also :260-265)
    DeployedClientError(
        status: 403,
        code: "book_not_started",
        message: "We couldn't prepare this book yet. Try opening it again.",
        provenance: "_lib/content-service.ts:228-232, :261-265"
    ),
    // app/app/api/book/_lib/abuse.ts:233-239
    DeployedClientError(
        status: 403,
        code: "email_verification_required",
        message: "Please verify your email before claiming free access on this browser.",
        provenance: "_lib/abuse.ts:234-238"
    ),
    // app/app/api/book/_lib/account-guard.ts:104-108 and :120-124
    DeployedClientError(
        status: 403,
        code: "account_deleted",
        message: "This account has been deleted and is no longer accessible.",
        provenance: "_lib/account-guard.ts:104-108, :120-124"
    ),
    // app/app/api/book/_lib/ensure-book-started-core.ts:117 at backend f6c776d: the download GETs'
    // read-only mode (`?prefetch=1`, chapter and quiz) refuses a Free account that has not
    // unlocked the book (also `_contracts/native-contract-registry.ts:746`).
    DeployedClientError(
        status: 403,
        code: "book_not_unlocked",
        message: "Unlock this book before downloading its chapters.",
        provenance: "_lib/ensure-book-started-core.ts:117 (f6c776d)"
    ),
    // app/app/api/book/books/[bookId]/chapters/[chapterNumber]/audio/route.ts:385-388 at backend
    // f6c776d: the plan route refuses any account whose server-side plan is not Pro.
    DeployedClientError(
        status: 403,
        code: "pro_required",
        message: "Audio mode requires a Pro subscription",
        provenance: "audio/route.ts:385-388 (f6c776d)"
    ),
    // app/app/api/book/books/[bookId]/ask/route.ts:113-125 at backend 220cc8ae (:99-111 in production
    // e8ed5bbd6): the Ask route refuses a book unless the plan is PRO or the book id is in
    // `unlockedBookIds` (`_lib/initial-chapter-content-core.ts:42-44`). W8-IOS-SERVER-PARITY (V8-01).
    DeployedClientError(
        status: 403,
        code: "book_not_accessible",
        message: "Start this book from your library to ask questions about it.",
        provenance: "ask/route.ts:119-124 (220cc8ae)"
    ),
]

/// Deployed 400s whose code is not `invalid*` (TYPED4XX).
let deployedRefused400s: [DeployedClientError] = [
    // app/app/api/book/_lib/flow-points-repo.ts:1548 (also :1628)
    DeployedClientError(
        status: 400,
        code: "insufficient_points",
        message: "Insufficient Insight Points balance.",
        provenance: "_lib/flow-points-repo.ts:1548"
    ),
    // app/app/api/book/me/shop/route.ts:182
    DeployedClientError(
        status: 400,
        code: "already_owned",
        message: "You already own this item.",
        provenance: "me/shop/route.ts:182"
    ),
    // app/app/api/book/me/journeys/[journeyId]/start/route.ts:31
    DeployedClientError(
        status: 400,
        code: "max_journeys",
        message: "You can have at most 3 active journeys",
        provenance: "me/journeys/[journeyId]/start/route.ts:31"
    ),
    // app/app/api/book/me/reflections/[bookId]/[chapterNumber]/feedback/route.ts:61
    DeployedClientError(
        status: 400,
        code: "short_reflection",
        message: "Reflection must be at least 20 characters",
        provenance: "me/reflections/[bookId]/[chapterNumber]/feedback/route.ts:61"
    ),
    // app/app/api/book/me/reflections/[bookId]/[chapterNumber]/feedback/route.ts:64
    DeployedClientError(
        status: 400,
        code: "long_reflection",
        message: "Reflection must be under 2000 characters",
        provenance: "me/reflections/[bookId]/[chapterNumber]/feedback/route.ts:64"
    ),
]

@Suite("ErrorMapper — typed 400/402/403 (TYPED4XX)")
struct ErrorMapperTypedClientErrorTests {

    @Test("a 402 keeps its code and message and is never a retryable generic failure", arguments: deployed402s)
    func paymentRequiredIsNotRetryable(_ fixture: DeployedClientError) {
        let error = fixture.mapped()
        #expect(!error.isRetryable)
        #expect(error.code == fixture.code)
        #expect(error.errorDescription == fixture.message)
        #expect(error.isUpgradeRequired)
        #expect(error.clientRefusal == .paymentRequired)
        #expect(error.serverEnvelope == fixture.envelope)
        // A consumer that pattern-matches the code (StartReadingConfirmationTests) still receives it.
        guard case .server(let code, _, _, _) = error else {
            Issue.record("a 402 must stay a .server value, got \(error)")
            return
        }
        #expect(code == fixture.code)
    }

    @Test("an undeployed 402 code is still upgrade-required and not retryable")
    func anyCode402IsUpgradeRequired() {
        let fixture = DeployedClientError(status: 402, code: "some_future_plan_gate", message: "", provenance: "not deployed")
        let error = fixture.mapped()
        #expect(error.isUpgradeRequired)
        #expect(!error.isRetryable)
        #expect(error.code == "some_future_plan_gate")
        #expect(!(error.errorDescription ?? "").isEmpty)
    }

    @Test("a typed 403 keeps its code and message and is not retryable", arguments: deployedTyped403s)
    func typedForbiddenIsToldApart(_ fixture: DeployedClientError) {
        let error = fixture.mapped()
        #expect(!error.isRetryable)
        #expect(error.code == fixture.code)
        #expect(error.errorDescription == fixture.message)
        #expect(error.clientRefusal == .forbidden)
        #expect(error.forbiddenReason?.rawValue == fixture.code)
        #expect(error.serverEnvelope == fixture.envelope)
        #expect(!error.isUpgradeRequired)
    }

    @Test("each typed 403 reason is distinct")
    func typedForbiddenReasonsAreDistinct() {
        let reasons = deployedTyped403s.compactMap { $0.mapped().forbiddenReason }
        #expect(reasons.count == deployedTyped403s.count)
        #expect(Set(reasons.map(\.rawValue)).count == reasons.count)
        #expect(Set(reasons) == Set(AppError.ForbiddenReason.allCases), "the fixtures cover every reason the client tells apart")
    }

    @Test("a mapped 402 never renders as 'Temporarily Unavailable' and offers no retry", arguments: deployed402s)
    func paymentRequiredUserFacing(_ fixture: DeployedClientError) throws {
        let rendered = try #require(UserFacingError.mapping(fixture.mapped()))
        #expect(rendered.category != .serviceUnavailable)
        #expect(rendered.title != "Temporarily Unavailable")
        #expect(rendered.recovery == .none)
        #expect(rendered.category == .upgradeRequired)
        #expect(rendered.requestId == DeployedClientError.requestId)
    }

    @Test("a mapped chapter_locked / book_not_started never renders as account-backed permission copy",
          arguments: deployedTyped403s.prefix(2))
    func lockedContentUserFacing(_ fixture: DeployedClientError) throws {
        let rendered = try #require(UserFacingError.mapping(fixture.mapped()))
        #expect(rendered.category != .permission)
        #expect(rendered.category != .serviceUnavailable)
        #expect(rendered.message != "ChapterFlow couldn't access this account-backed information.")
        #expect(rendered.recovery == .none)
        #expect(rendered.category == .lockedContent)
    }

    @Test("a mapped daily cap never renders as a retryable 'Temporarily Unavailable'", arguments: deployedDailyCaps)
    func dailyCapUserFacing(_ cap: DeployedRateLimit) throws {
        let rendered = try #require(UserFacingError.mapping(ErrorMapper.map(status: 429, data: cap.body, retryAfter: nil)))
        #expect(rendered.category != .serviceUnavailable)
        #expect(rendered.recovery == .none)
        #expect(rendered.category == .dailyLimitReached)
        #expect(!rendered.message.contains("going a little fast"))
    }

    @Test("a non-invalid 400 keeps its code and message and is not retryable", arguments: deployedRefused400s)
    func refused400IsNotRetryable(_ fixture: DeployedClientError) {
        let error = fixture.mapped()
        #expect(!error.isRetryable)
        #expect(error.code == fixture.code)
        #expect(error.errorDescription == fixture.message)
        #expect(error.clientRefusal == .badRequest)
        #expect(error.serverEnvelope == fixture.envelope)
    }

    @Test("a 400 with no envelope is not retryable either")
    func envelopeless400IsNotRetryable() {
        let error = ErrorMapper.map(status: 400, data: Data("not json".utf8), retryAfter: nil)
        #expect(!error.isRetryable)
    }

    // app/app/api/book/books/[bookId]/ask/route.ts:46-49
    @Test("400 invalid_question stays .invalidInput(message)")
    func invalidQuestionStaysInvalidInput() {
        let fixture = DeployedClientError(
            status: 400,
            code: "invalid_question",
            message: "Question must be 1-500 characters",
            provenance: "ask/route.ts:46-49"
        )
        let error = fixture.mapped()
        #expect(error == .invalidInput(fixture.message))
        #expect(!error.isRetryable)
        #expect(error.code == "invalid_input")
        #expect(error.serverEnvelope == fixture.envelope, "the 400 envelope stays readable")
        #expect(error.clientRefusal == nil)
    }

    @Test("403 forbidden_origin, forbidden and unknown codes stay exactly .forbidden")
    func untypedForbiddenStaysForbidden() {
        let untyped = [
            // app/app/api/book/_lib/http.ts:68, :121 (cookie requests only)
            DeployedClientError(status: 403, code: "forbidden_origin", message: "Cross-origin request refused.", provenance: "_lib/http.ts:68"),
            DeployedClientError(status: 403, code: "forbidden", message: "Forbidden", provenance: "generic"),
            DeployedClientError(status: 403, code: "some_future_code", message: "Nope.", provenance: "not deployed"),
            DeployedClientError(status: 403, code: "CHAPTER_LOCKED", message: "Shouting.", provenance: "near miss"),
            DeployedClientError(status: 403, code: "PRO_REQUIRED", message: "Shouting.", provenance: "near miss"),
            DeployedClientError(status: 403, code: "book_not_unlocked ", message: "Padded.", provenance: "near miss"),
        ]
        for fixture in untyped {
            let error = fixture.mapped()
            #expect(error == .forbidden, "\(fixture.testDescription) mapped to \(error)")
            #expect(error.forbiddenReason == nil)
            #expect(error.code == "forbidden")
            #expect(error.errorDescription == "You don't have access to this.")
        }
    }

    /// app/app/api/book/books/[bookId]/chapters/[chapterNumber]/audio/route.ts:385-388 (backend `f6c776d`).
    /// W6-STORE-INTEGRITY (V5-19) inverts the old `proRequiredStaysForbidden` pin (an authorized
    /// inversion): the plan route's refusal now reaches the download run
    /// (`DownloadManager+Orchestration.swift`) and the player (`AudioPlayerPhase.forFailure`) as the
    /// typed reason itself. Both still read a bare `.forbidden` as the Pro gate until the W8 deploy.
    @Test("pro_required is a typed 403 refusal, never a bare .forbidden")
    func proRequiredIsATypedRefusal() {
        let fixture = DeployedClientError(
            status: 403,
            code: "pro_required",
            message: "Audio mode requires a Pro subscription",
            provenance: "audio/route.ts:385-388 (f6c776d)"
        )
        let error = fixture.mapped()
        #expect(error != .forbidden)
        #expect(error == .server(
            code: "pro_required",
            message: fixture.message,
            requestId: DeployedClientError.requestId,
            refusal: .forbidden
        ))
        #expect(error.forbiddenReason?.rawValue == "pro_required")
        #expect(error.clientRefusal == .forbidden)
        #expect(!error.isRetryable)
        #expect(!error.isUpgradeRequired, "a 403 is not a 402")
    }

    @Test("5xx and other unmapped statuses stay retryable .server values")
    func serverClassStaysRetryable() {
        let fixtures = [
            // app/app/api/book/books/[bookId]/ask/route.ts:107-110
            DeployedClientError(status: 503, code: "ai_unavailable", message: "AI features are not available", provenance: "ask/route.ts:107-110"),
            // app/app/api/book/books/[bookId]/ask/route.ts:408-409
            DeployedClientError(status: 500, code: "internal_error", message: "An unexpected error occurred", provenance: "ask/route.ts:408-409"),
            DeployedClientError(status: 409, code: "conflict", message: "Conflict", provenance: "generic"),
        ]
        for fixture in fixtures {
            let error = fixture.mapped()
            #expect(error.isRetryable, "\(fixture.testDescription)")
            #expect(error.clientRefusal == nil)
            #expect(error == .server(code: fixture.code, message: fixture.message, requestId: DeployedClientError.requestId))
        }
    }
}
