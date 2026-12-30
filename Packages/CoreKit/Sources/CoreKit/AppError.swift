import Foundation

/// The canonical error type for the entire app.
///
/// Every layer maps its failures into `AppError` so that UI code has a single,
/// exhaustive set of cases to render (via a shared `ErrorView`/`Toast`).
/// `Networking` maps the API error envelope
/// (`{"error":{"code","message","requestId"}}`) into `.server` (or a more
/// specific case based on HTTP status), and decoding failures into `.decoding`.
///
/// Three cases carry additive, defaulted data (W2-AI-ASK, TYPED4XX/DAILYCAP), so
/// every existing construction compiles unchanged and keeps its meaning:
/// - `.server`'s `refusal` says the server refused the request before acting on
///   it (a 400 whose code is not `invalid*`, any 402, or a 403 whose code is a
///   ``ForbiddenReason``). Such a value is not retryable. It is `nil` for every
///   other `.server` value, including one constructed without it.
/// - `.rateLimited`'s `envelope` keeps the server's code, message and request id,
///   and `scope` says how long the 429 lasts; only a `.burst` is retryable.
/// - `.invalidInput`'s `envelope` keeps the server's code and request id.
public enum AppError: Error, LocalizedError {
    /// No valid session/token is present; the user must sign in.
    case unauthenticated
    /// The session exists but requires a fresh re-authentication (e.g. a
    /// security-sensitive action, or a refresh token that can no longer renew).
    case reauthRequired
    /// A required app-integrity / attestation verifier is unavailable.
    case verifierUnavailable
    /// The server rate-limited the request. `retryAfter` is the suggested wait
    /// in seconds, when the server provides a `Retry-After` header. `envelope`
    /// is the server's error body when it sent one; `scope` says which limit it
    /// is. Only a `.burst` clears within moments; no retry can clear the others.
    case rateLimited(retryAfter: TimeInterval?, envelope: ServerEnvelope? = nil, scope: RateLimitScope = .burst)
    /// The authenticated user is not allowed to perform this action (HTTP 403).
    case forbidden
    /// The device has no usable network connection.
    case offline
    /// The request was rejected as malformed/invalid; the associated value is a
    /// user-facing explanation. `envelope` is the server's error body when the
    /// value came from a 400 `invalid_*` response.
    case invalidInput(String, envelope: ServerEnvelope? = nil)
    /// The requested resource does not exist (HTTP 404).
    case notFound
    /// A structured server error decoded from the error envelope. `refusal` is
    /// non-nil when the server refused the request before acting on it.
    case server(code: String, message: String, requestId: String?, refusal: ClientRefusal? = nil)
    /// A response body could not be decoded into the expected model.
    case decoding(Error)

    public var errorDescription: String? {
        switch self {
        case .unauthenticated:
            return "You're signed out. Please sign in to continue."
        case .reauthRequired:
            return "For your security, please sign in again to continue."
        case .verifierUnavailable:
            return "We couldn't verify this device right now. Please try again in a moment."
        case .rateLimited(_, let envelope, .daily):
            // The server's own words ("… Try again tomorrow."), never "going a little fast".
            if let message = envelope?.message, !message.isEmpty { return message }
            return "You've reached today's limit for this. Please try again later."
        case .rateLimited(_, _, .quizAttempts):
            return "You've tried this quiz several times in the last hour. Please try again in about an hour."
        case .rateLimited(_, _, .freeBookReview):
            // The server's own words speak of a browser.
            return UserFacingError(category: .freeBookNotOpened).message
        case .rateLimited(let retryAfter, _, .burst):
            if let seconds = retryAfter, seconds > 0 {
                return "You're going a little fast. Try again in \(Int(seconds.rounded(.up))) seconds."
            }
            return "You're going a little fast. Please try again in a moment."
        case .forbidden:
            return "You don't have access to this."
        case .offline:
            return "You're offline. Check your connection and try again."
        case .invalidInput(let message, _):
            return message
        case .notFound:
            return "We couldn't find what you were looking for."
        case .server(_, let message, _, let refusal):
            // Prefer the server's human message when present; fall back otherwise.
            guard message.isEmpty else { return message }
            return refusal == nil
                ? "Something went wrong on our end. Please try again."
                : "This request couldn't be completed."
        case .decoding:
            return "We received something unexpected. Please try again."
        }
    }

    /// A short, machine-friendly identifier for the case, handy for logging and
    /// analytics without leaking the (possibly PII-laden) message.
    public var code: String {
        switch self {
        case .unauthenticated: return "unauthenticated"
        case .reauthRequired: return "reauth_required"
        case .verifierUnavailable: return "verifier_unavailable"
        case .rateLimited: return "rate_limited"
        case .forbidden: return "forbidden"
        case .offline: return "offline"
        case .invalidInput: return "invalid_input"
        case .notFound: return "not_found"
        case .server(let code, _, _, _): return code.isEmpty ? "server" : code
        case .decoding: return "decoding"
        }
    }

    /// Whether this error indicates the user should be routed back to sign-in.
    public var isAuthenticationFailure: Bool {
        switch self {
        case .unauthenticated, .reauthRequired: return true
        default: return false
        }
    }

    /// Whether retrying the same request could plausibly succeed later.
    ///
    /// A server refusal (``ClientRefusal``) and every 429 but a burst are not
    /// retryable: the server would answer the same request the same way.
    public var isRetryable: Bool {
        switch self {
        case .offline, .verifierUnavailable: return true
        case .rateLimited(_, _, let scope): return scope == .burst
        case .server(_, _, _, let refusal): return refusal == nil
        default: return false
        }
    }
}

// MARK: - Additive payloads (W2-AI-ASK)

extension AppError {
    /// The server's error envelope (`{"error":{"code","message","requestId"}}`,
    /// `lib/api/error-envelope.ts:43-66`), kept on cases whose typed shape would
    /// otherwise drop it.
    public struct ServerEnvelope: Sendable, Equatable {
        public let code: String
        public let message: String
        public let requestId: String?

        public init(code: String, message: String, requestId: String?) {
            self.code = code
            self.message = message
            self.requestId = requestId
        }
    }

    /// Which limit a 429 reports, and so how long it lasts.
    public enum RateLimitScope: Sendable, Equatable {
        /// Retryable; `Retry-After` is honoured when present (today's behaviour).
        case burst
        /// A per-day quota (`question_limit`, `rate_limited` from the daily helper,
        /// `submission_limit`, `nudge_limit`). Not retryable until the server's day
        /// rolls over.
        case daily
        /// Too many tries of one chapter quiz within a sliding hour
        /// (`attempt_rate_limited`). Lasts up to an hour; the server names only
        /// that upper bound, never the exact end.
        case quizAttempts
        /// The check in front of a free book refused this device or network
        /// (`free_access_review_required`). Lasts from hours to weeks; the server
        /// does not say how long.
        case freeBookReview
    }

    /// The HTTP status of a request the server refused before acting on it.
    public enum ClientRefusal: Int, Sendable, Equatable {
        /// 400 whose code is not `invalid*` (e.g. `already_owned`, `insufficient_points`).
        case badRequest = 400
        /// 402, any code (`paywall_book_limit`, `book_limit_reached`): upgrade required.
        case paymentRequired = 402
        /// 403 whose code is a ``ForbiddenReason``.
        case forbidden = 403
    }

    /// The 403 codes the client tells apart (TYPED4XX). `ErrorEnvelope` maps each
    /// to `.server(code:message:requestId:refusal: .forbidden)`; every other 403 is
    /// `.forbidden`, exactly as before.
    ///
    /// `book_not_unlocked` and `pro_required` joined in W6-STORE-INTEGRITY (V5-19).
    /// The server guarantees both codes only from the W8 backend deploy, so the
    /// readers of the plan route's and the download GETs' refusals
    /// (`DownloadRefusal`, `DownloadManager+Orchestration.swift`,
    /// `AudioPlayerPhase.forFailure`) read the typed reason AND still read a bare
    /// `.forbidden` as before; those bare arms go only after that deploy.
    public enum ForbiddenReason: String, Sendable, Equatable, CaseIterable {
        /// `_lib/content-service.ts:235, :268`.
        case chapterLocked = "chapter_locked"
        /// `_lib/content-service.ts:228-232, :261-265`.
        case bookNotStarted = "book_not_started"
        /// `_lib/abuse.ts:233-238`.
        case emailVerificationRequired = "email_verification_required"
        /// `_lib/account-guard.ts:104-108, :120-124`.
        case accountDeleted = "account_deleted"
        /// The download GETs' read-only mode (`?prefetch=1`, chapter and quiz):
        /// a Free account that has not unlocked the book
        /// (`_lib/ensure-book-started-core.ts:117` at backend `f6c776d`).
        case bookNotUnlocked = "book_not_unlocked"
        /// The audio plan route: an account whose server-side plan is not Pro
        /// (`books/[bookId]/chapters/[chapterNumber]/audio/route.ts:385-388` at
        /// backend `f6c776d`).
        case proRequired = "pro_required"
        /// The Ask route: an account whose plan is not PRO, on a book it has not
        /// unlocked (`books/[bookId]/ask/route.ts:113-125` and
        /// `_lib/initial-chapter-content-core.ts:42-44` at backend `220cc8ae`;
        /// `ask/route.ts:99-111` in production `e8ed5bbd6`). The Ask sheet shows its
        /// not-accessible state for it (W8-IOS-SERVER-PARITY, V8-01).
        case bookNotAccessible = "book_not_accessible"
    }

    /// The server's error envelope, when this value carries one. The
    /// client-originated ``localAuthUnavailable`` value carries none.
    public var serverEnvelope: ServerEnvelope? {
        switch self {
        case .server(let code, let message, let requestId, _):
            guard !isLocalAuthUnavailable else { return nil }
            return ServerEnvelope(code: code, message: message, requestId: requestId)
        case .rateLimited(_, let envelope, _), .invalidInput(_, let envelope):
            return envelope
        default:
            return nil
        }
    }

    /// The refusal status, when the server refused the request before acting on it.
    public var clientRefusal: ClientRefusal? {
        if case .server(_, _, _, let refusal) = self { return refusal }
        return nil
    }

    /// `true` for a 402: the account's plan does not cover this request.
    public var isUpgradeRequired: Bool { clientRefusal == .paymentRequired }

    /// The typed 403 reason, when the server sent one this client tells apart.
    public var forbiddenReason: ForbiddenReason? {
        guard case .server(let code, _, _, .forbidden?) = self else { return nil }
        return ForbiddenReason(rawValue: code)
    }

    /// Which limit a 429 reports; `nil` for every other error.
    public var rateLimitScope: RateLimitScope? {
        if case .rateLimited(_, _, let scope) = self { return scope }
        return nil
    }

    /// `true` for a daily-cap 429.
    public var isDailyLimit: Bool {
        rateLimitScope == .daily
    }
}

// MARK: - Token acquisition the device could not complete (W4-SESSION-NETWORK DEGRADED)

extension AppError {
    /// The code of ``localAuthUnavailable`` (CL-010, Invariant 12).
    public static let localAuthUnavailableCode = "local_auth_unavailable"

    /// The sign-in saved on this device could not produce a token (a degraded or
    /// unreadable local mirror, or any other non-`AppError` failure of token
    /// acquisition). No request was sent, so the server said nothing.
    ///
    /// It is an additive `.server` value rather than a new case: the app has
    /// exhaustive `AppError` switches in feature packages, and every one of them
    /// already treats an unrefused `.server` as "not refused, may retry later".
    /// It is not an authentication failure: nothing signs out, refreshes or
    /// resets on it, and its description never says "You're signed out". The
    /// outbox pauses on it without spending an attempt.
    public static var localAuthUnavailable: AppError {
        .server(
            code: localAuthUnavailableCode,
            message: "ChapterFlow can't use the sign-in saved on this device right now. Please try again.",
            requestId: nil
        )
    }

    /// `true` only for ``localAuthUnavailable`` (a server envelope always carries a request id).
    public var isLocalAuthUnavailable: Bool {
        if case .server(Self.localAuthUnavailableCode, _, nil, nil) = self { return true }
        return false
    }

    /// The code of a deployed 503 `throttled` (`_lib/http.ts:284-297`): an AWS
    /// throttle during the request. Retryable; whether a write was applied is unknown.
    public static let serviceBusyCode = "throttled"

    /// `true` for a 503 `throttled`: the service is busy. Reads retry after its
    /// `Retry-After`; writes are never replayed by the client, and the parsed,
    /// clamped wait reaches whoever retries them through ``ServiceBusyRetryAfter``.
    public var isServiceBusy: Bool {
        if case .server(Self.serviceBusyCode, _, _, nil) = self { return true }
        return false
    }
}

// `AppError` is safe to pass across concurrency domains. The only non-`Sendable`
// payload is the `Error` carried by `.decoding`, which in practice is an
// immutable value (`DecodingError`) captured at the failure site and never
// mutated thereafter.
// concurrency-invariant: every stored payload is a value type or an immutable
// captured `Error`; `AppError` is never mutated after construction, so sharing
// a value across isolation domains cannot race.
extension AppError: @unchecked Sendable {}
