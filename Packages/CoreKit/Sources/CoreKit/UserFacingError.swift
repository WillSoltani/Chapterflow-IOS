import Foundation

/// A closed, privacy-safe error value suitable for rendering in product UI.
///
/// The value deliberately retains no underlying `Error`, localized description,
/// backend message/code, URL, request/response body, token, or product identifier.
/// Dynamic input is reduced to a reviewed category plus an optional correlation ID
/// that passes the same restrictive format used by API observations.
public struct UserFacingError: Error, Sendable, Equatable {
    public enum Category: Sendable, Equatable {
        case connection
        case authentication
        case permission
        case contentUnavailable
        case serviceUnavailable
        case unexpectedResponse
        case compatibility
        /// The server refused the request because the account's plan does not
        /// cover it (any 402). Not retryable.
        case upgradeRequired
        /// The server refused content this account has not unlocked yet
        /// (403 `chapter_locked` / `book_not_started`). Not retryable.
        case lockedContent
        /// A daily-cap 429. Not retryable until the server's day rolls over.
        case dailyLimitReached
        /// The server refused the request before acting on it with a 400 that
        /// is not a validation error (`already_owned`, `insufficient_points`, …).
        /// Not retryable: the same request gets the same answer (V2-12).
        case requestNotCompleted
        /// The check in front of a free book refused this device or network
        /// (429 `free_access_review_required`). Lasts from hours to weeks.
        case freeBookNotOpened
        /// A free book needs a verified email first
        /// (403 `email_verification_required`).
        case emailNotVerified
    }

    public enum Recovery: Sendable, Equatable {
        case retry
        case none
    }

    public enum SupportCode: String, Sendable {
        case connection = "CF-BD-CONNECTION-001"
        case authentication = "CF-BD-AUTH-001"
        case permission = "CF-BD-PERMISSION-001"
        case contentUnavailable = "CF-BD-CONTENT-001"
        case serviceUnavailable = "CF-BD-SERVICE-001"
        case unexpectedResponse = "CF-BD-RESPONSE-001"
        case compatibility = "CF-BD-COMPAT-001"
        case upgradeRequired = "CF-BD-UPGRADE-001"
        case lockedContent = "CF-BD-LOCKED-001"
        case dailyLimitReached = "CF-BD-LIMIT-001"
        case requestNotCompleted = "CF-BD-REQUEST-001"
        case freeBookNotOpened = "CF-BD-FREEBOOK-001"
        case emailNotVerified = "CF-BD-EMAIL-001"
    }

    public let category: Category
    public let recovery: Recovery
    public let supportCode: SupportCode
    public let requestId: String?

    public init(category: Category, recovery: Recovery = .retry, requestId: String? = nil) {
        self.category = category
        self.recovery = recovery
        self.supportCode = category.supportCode
        self.requestId = Self.safeRequestId(requestId)
    }

    /// Reduces a technical failure to a closed UI value and immediately discards
    /// all unreviewed details. Cancellation (`Error.isCancellation`: a
    /// `CancellationError` or `URLError.cancelled`) remains cancellation and returns `nil`.
    public static func mapping(_ error: any Error) -> UserFacingError? {
        if error.isCancellation { return nil }

        guard let appError = error as? AppError else {
            return UserFacingError(category: .serviceUnavailable)
        }

        switch appError {
        case .unauthenticated, .reauthRequired:
            return UserFacingError(category: .authentication)
        case .forbidden:
            return UserFacingError(category: .permission)
        case .server(_, _, let requestId, .paymentRequired?):
            return UserFacingError(category: .upgradeRequired, recovery: .none, requestId: requestId)
        case .server(_, _, let requestId, .forbidden?):
            return forbiddenRefusal(appError.forbiddenReason, requestId: requestId)
        case .rateLimited(_, _, .daily):
            return UserFacingError(category: .dailyLimitReached, recovery: .none)
        case .rateLimited(_, let envelope, .freeBookReview):
            return UserFacingError(category: .freeBookNotOpened, recovery: .none, requestId: envelope?.requestId)
        case .rateLimited(_, let envelope, .quizAttempts):
            // The quiz screen words this one itself; elsewhere it is a plain refusal.
            return UserFacingError(category: .requestNotCompleted, recovery: .none, requestId: envelope?.requestId)
        case .offline:
            return UserFacingError(category: .connection)
        case .notFound:
            return UserFacingError(category: .contentUnavailable)
        case .decoding:
            return UserFacingError(category: .unexpectedResponse)
        case .server(_, _, let requestId, .badRequest?):
            // A 400 refusal that is not a validation error (V2-12, OWNER_DECISIONS §I).
            return UserFacingError(category: .requestNotCompleted, recovery: .none, requestId: requestId)
        case .server(_, _, let requestId, _):
            return UserFacingError(category: .serviceUnavailable, requestId: requestId)
        case .verifierUnavailable, .rateLimited, .invalidInput:
            return UserFacingError(category: .serviceUnavailable)
        }
    }

    /// A typed 403 refusal, by its reason. Every reason is named (no `default`),
    /// none is retryable, and the request id is kept.
    private static func forbiddenRefusal(
        _ reason: AppError.ForbiddenReason?,
        requestId: String?
    ) -> UserFacingError {
        switch reason {
        case .chapterLocked?, .bookNotStarted?, .bookNotUnlocked?, .bookNotAccessible?:
            return UserFacingError(category: .lockedContent, recovery: .none, requestId: requestId)
        case .proRequired?:
            return UserFacingError(category: .upgradeRequired, recovery: .none, requestId: requestId)
        case .emailVerificationRequired?:
            return UserFacingError(category: .emailNotVerified, recovery: .none, requestId: requestId)
        case .accountDeleted?, nil:
            return UserFacingError(category: .permission, recovery: .none, requestId: requestId)
        }
    }

    public static let compatibility = UserFacingError(category: .compatibility)

    /// Whether the check in front of a free book refused this. No retry clears it
    /// in a moment and its copy names support, so a screen offers support in place
    /// of a retry.
    public var isFreeBookRefusal: Bool {
        category == .freeBookNotOpened || category == .emailNotVerified
    }

    /// Approved, fixed copy only. Callers never pass arbitrary backend text.
    public var title: String {
        switch category {
        case .connection:
            return "You're Offline"
        case .authentication:
            return "Sign-In Required"
        case .permission:
            return "Access Unavailable"
        case .contentUnavailable:
            return "Book Unavailable"
        case .serviceUnavailable:
            return "Temporarily Unavailable"
        case .unexpectedResponse:
            return "Reading Status Unavailable"
        case .compatibility:
            return "Reading Status Unavailable"
        case .upgradeRequired:
            return "Upgrade Required"
        case .lockedContent:
            return "Not Unlocked Yet"
        case .dailyLimitReached:
            return "Daily Limit Reached"
        case .requestNotCompleted:
            return "Request Not Completed"
        case .freeBookNotOpened:
            return "Free Book Not Opened"
        case .emailNotVerified:
            return "Email Not Verified"
        }
    }

    /// Approved, fixed copy only. Callers never pass arbitrary backend text.
    public var message: String {
        switch category {
        case .connection:
            return "Check your connection and try again."
        case .authentication:
            return "ChapterFlow couldn't verify your account. Try again after signing in."
        case .permission:
            return "ChapterFlow couldn't access this account-backed information."
        case .contentUnavailable:
            return "This book or its current content is no longer available."
        case .serviceUnavailable:
            return "ChapterFlow couldn't load this information right now. Try again in a moment."
        case .unexpectedResponse:
            return "ChapterFlow received an unexpected reading status and won't guess."
        case .compatibility:
            return "ChapterFlow can't safely determine whether this book has been started. Try again."
        case .upgradeRequired:
            return "Your current plan doesn't include this. Upgrade to continue."
        case .lockedContent:
            return "This part of the book isn't unlocked for your account yet."
        case .dailyLimitReached:
            return "You've reached today's limit for this."
        case .requestNotCompleted:
            return "ChapterFlow couldn't complete this request."
        case .freeBookNotOpened:
            return "We can't open this free book right now. Please try again later, or contact support if you share this device or network."
        case .emailNotVerified:
            return "We need a verified email address before we can open a free book. Please contact support for help."
        }
    }

    private static func safeRequestId(_ requestId: String?) -> String? {
        let prefix = "req-"
        guard let requestId, requestId.hasPrefix(prefix) else { return nil }

        let identifier = requestId.dropFirst(prefix.count)
        guard (16...48).contains(identifier.utf8.count) else { return nil }

        var hasNumber = false
        var hasNonHexLetter = false
        for byte in identifier.utf8 {
            if (48...57).contains(byte) {
                hasNumber = true
            } else if (103...122).contains(byte) {
                hasNonHexLetter = true
            } else if !(97...102).contains(byte) {
                return nil
            }
        }

        return hasNumber && hasNonHexLetter ? requestId : nil
    }
}

private extension UserFacingError.Category {
    var supportCode: UserFacingError.SupportCode {
        switch self {
        case .connection:         return .connection
        case .authentication:     return .authentication
        case .permission:         return .permission
        case .contentUnavailable: return .contentUnavailable
        case .serviceUnavailable: return .serviceUnavailable
        case .unexpectedResponse: return .unexpectedResponse
        case .compatibility:      return .compatibility
        case .upgradeRequired:    return .upgradeRequired
        case .lockedContent:      return .lockedContent
        case .dailyLimitReached:  return .dailyLimitReached
        case .requestNotCompleted: return .requestNotCompleted
        case .freeBookNotOpened:  return .freeBookNotOpened
        case .emailNotVerified:   return .emailNotVerified
        }
    }
}
