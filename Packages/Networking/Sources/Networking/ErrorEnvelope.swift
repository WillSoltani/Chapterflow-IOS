import Foundation
import CoreKit

/// The error envelope shape the API returns on any non-2xx response:
/// `{ "error": { "code", "message", "requestId", "details"? } }`.
struct APIErrorEnvelope: Decodable {
    struct Body: Decodable {
        let code: String
        let message: String
        let requestId: String?
        let details: Details?

        private enum CodingKeys: String, CodingKey {
            case code, message, requestId, details
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            code = (try? container.decodeIfPresent(String.self, forKey: .code)) ?? ""
            message = (try? container.decodeIfPresent(String.self, forKey: .message)) ?? ""
            requestId = try? container.decodeIfPresent(String.self, forKey: .requestId)
            // `details` is free-form on the wire; decode the one field we care
            // about defensively so a non-object payload never fails the decode.
            details = try? container.decodeIfPresent(Details.self, forKey: .details)
        }
    }

    /// The subset of `details` the client acts on.
    struct Details: Decodable {
        let reauth: Bool?
    }

    let error: Body
}

/// Maps an HTTP error response (status + decoded envelope + headers) to the
/// canonical `AppError`. This is the single source of truth for turning server
/// error codes into typed client errors.
enum ErrorMapper {
    /// The one code every blocked-relationship refusal uses (`BLOCK_REFUSAL_CODE`).
    static let blockedRefusalCode = "blocked"

    /// The server's own wording (`BLOCK_REFUSAL_MESSAGE`), used when a `blocked`
    /// refusal arrives with an empty message. Deliberately symmetric: it does not
    /// say which side placed the block.
    static let blockedRefusalMessage = "This action isn't available between these accounts."

    /// The 429 codes that are daily caps (DAILYCAP, Invariant 27):
    /// - `question_limit`: the Ask route. Production (`e8ed5bbd6`,
    ///   `books/[bookId]/ask/route.ts:120, :285`) sends no `Retry-After`; the campaign
    ///   backend (`220cc8ae`, `ask/route.ts:35-38`, V2-23) sends `Retry-After` = seconds
    ///   to the next UTC midnight. It is daily either way (W8-IOS-SERVER-PARITY, V8-02).
    /// - `rate_limited`: the daily helper `_lib/http.ts:428-434` and
    ///   `me/reflections/[bookId]/[chapterNumber]/feedback/route.ts:130` (the burst
    ///   `rate_limited` of `app/auth/refresh/route.ts:131-134` sends `Retry-After: 30`);
    /// - `submission_limit`: `me/books/[bookId]/chapters/[chapterNumber]/scenarios/route.ts:219-224`;
    /// - `nudge_limit`: `me/pairs/[partnerId]/nudge/route.ts:32`.
    ///
    /// Every code but `question_limit` keeps the header rule: with a `Retry-After`
    /// header it is a burst. The `Retry-After` value is passed through either way.
    static let dailyCapCodes: Set<String> = ["question_limit", "rate_limited", "submission_limit", "nudge_limit"]

    /// Which limit a 429 reports:
    /// - `attempt_rate_limited`: `_lib/quiz-submit-service.ts:417-424`, five tries of
    ///   one chapter quiz within a sliding hour;
    /// - `free_access_review_required`: `_lib/abuse.ts:240-246`, the check in front of
    ///   a free book, which looks back 24 hours or 30 days;
    /// - ``dailyCapCodes``: `question_limit` is daily whatever the header says; every
    ///   other daily-cap code is daily only without a `Retry-After` header (V8-02);
    /// - any other code (`attempt_cooldown`, at most three minutes) or no envelope:
    ///   a burst.
    private static func rateLimitScope(code: String, hasRetryAfterHeader: Bool) -> AppError.RateLimitScope {
        switch code {
        case "attempt_rate_limited": return .quizAttempts
        case "free_access_review_required": return .freeBookReview
        case "question_limit": return .daily
        default: return dailyCapCodes.contains(code) && !hasRetryAfterHeader ? .daily : .burst
        }
    }

    /// Maps a non-2xx response, reading `Retry-After` (value and presence) from it.
    static func map(response: HTTPURLResponse, data: Data) -> AppError {
        map(
            status: response.statusCode,
            data: data,
            retryAfter: APIClient.retryAfter(from: response),
            hasRetryAfterHeader: response.value(forHTTPHeaderField: "Retry-After") != nil
        )
    }

    /// - Parameters:
    ///   - status: the HTTP status code (guaranteed non-2xx by the caller).
    ///   - data: the raw response body; decoded as an `APIErrorEnvelope` when possible.
    ///   - retryAfter: the parsed `Retry-After` header value in seconds, if any.
    ///   - hasRetryAfterHeader: whether the response carried a `Retry-After` header
    ///     at all (a malformed one parses to `nil` but still marks a burst). `nil`
    ///     means "unknown" and is read as `retryAfter != nil`.
    static func map(
        status: Int,
        data: Data,
        retryAfter: TimeInterval?,
        hasRetryAfterHeader: Bool? = nil
    ) -> AppError {
        let envelope = try? JSONCoding.decoder.decode(APIErrorEnvelope.self, from: data)
        let code = envelope?.error.code ?? ""
        let message = envelope?.error.message ?? ""
        let requestId = envelope?.error.requestId
        let reauth = envelope?.error.details?.reauth ?? false
        let serverEnvelope = envelope.map {
            AppError.ServerEnvelope(code: $0.error.code, message: $0.error.message, requestId: $0.error.requestId)
        }

        switch status {
        case 401:
            // A valid-but-stale token asks for a fresh login; a missing/invalid
            // token just routes to sign-in.
            if reauth || code == "reauth_required" {
                return .reauthRequired
            }
            return .unauthenticated
        case 403 where code == blockedRefusalCode:
            // A blocked-relationship refusal (be-moderation-01 `_lib/safety-core.ts:44-56`).
            // It keeps its code, so a surface can tell it from a retryable failure,
            // and reads as the server's symmetric copy, never as "no access".
            return .server(
                code: blockedRefusalCode,
                message: message.isEmpty ? blockedRefusalMessage : message,
                requestId: requestId
            )
        case 403 where AppError.ForbiddenReason(rawValue: code) != nil:
            // Every `AppError.ForbiddenReason`: `chapter_locked`, `book_not_started`,
            // `email_verification_required`, `account_deleted`, `book_not_unlocked`
            // (the download GETs), `pro_required` (the audio plan route) and
            // `book_not_accessible` (the Ask route, V8-01): told apart, never
            // retryable (TYPED4XX, V5-19, V8-01).
            return .server(code: code, message: message, requestId: requestId, refusal: .forbidden)
        case 403:
            // Every 403 whose code is not a reason: `forbidden_origin` (the web CSRF
            // guard), `forbidden`, a code this client does not know, or no envelope.
            return .forbidden
        case 404:
            return .notFound
        case 429:
            let scope = rateLimitScope(code: code, hasRetryAfterHeader: hasRetryAfterHeader ?? (retryAfter != nil))
            return .rateLimited(retryAfter: retryAfter, envelope: serverEnvelope, scope: scope)
        case 503 where code == "verifier_unavailable":
            return .verifierUnavailable
        case 503 where code == AppError.serviceBusyCode:
            // `_lib/http.ts:284-297`: an AWS throttle mid-request, `Retry-After: 1`.
            // Retryable and never a refusal (a write may have applied). The GET
            // retry reads `Retry-After` from the response itself (THROTTLE).
            return .server(
                code: code,
                message: message.isEmpty ? "ChapterFlow is busy right now. Please try again in a moment." : message,
                requestId: requestId
            )
        case 400 where code.hasPrefix("invalid"):
            // `invalid_*` validation errors — surface the server's message.
            return .invalidInput(message.isEmpty ? "The request was invalid." : message, envelope: serverEnvelope)
        case 400:
            // Every other 400 (`already_owned`, `insufficient_points`, …): refused, never retryable.
            return .server(code: code, message: message, requestId: requestId, refusal: .badRequest)
        case 402:
            // Any 402 (`paywall_book_limit`, `book_limit_reached`): upgrade required.
            return .server(code: code, message: message, requestId: requestId, refusal: .paymentRequired)
        default:
            return .server(code: code, message: message, requestId: requestId)
        }
    }
}
