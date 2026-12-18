import CoreKit

// The social surfaces' server refusals, matched in ONE place per surface
// (W2-SOCIAL-SURFACES invariant 17). Each helper classifies by the `AppError`
// case and its `.code`, never by the arity of an associated-value pattern, and
// every switch over `AppError` ends in `default:`, so a case or an associated
// value added to `AppError` later still compiles here and still lands in the
// state it means. Each is proved by tests that feed real HTTP statuses and
// bodies through the live `ErrorMapper` (`LiveHTTPSurfaceTests`).

/// Why `GET /book/users/{userId}/profile` refused, in the two states the public
/// profile tells apart (CL-115, invariant 12). Anything else is not a refusal:
/// the screen keeps its retryable error.
///
/// Source: the W1-BE-PROFILE-PREFS route, backend base e2326db,
/// `app/app/api/book/users/[userId]/profile/route.ts` with its access rule in
/// `_lib/public-profile-core.ts` (`assertPublicProfileAccess`):
/// - 403 `blocked`: a block in either direction (`_lib/safety-core.ts`
///   `blockRefusalError`). Today `ErrorMapper` keeps that code as
///   `.server(code: "blocked", …)`.
/// - 403 account status (`_lib/account-guard.ts`, `account_deleted`):
///   `.server(code: "account_deleted", …, refusal: .forbidden)` since W2-AI-ASK.
///   Any `.server` the mapper marks as a 403 refusal (`AppError.ForbiddenReason`)
///   reads as forbidden, listed here or not.
/// - 404 `not_found`: a stranger, an ended pair, a deleted or deactivated
///   account, or no profile item, one identical body for all of them. The
///   deployed server (`ef6f6a7ee`) has no such route and also answers 404,
///   possibly without an envelope; `ErrorMapper` maps any 404 to `.notFound`.
/// - 400 `invalid_user_id`: an empty or over-long id; `.invalidInput` today.
enum PublicProfileRefusal: Equatable {
    /// "You can't view this profile".
    case forbidden
    /// "Profile not available".
    case unavailable

    /// The server codes, as the route sends them.
    static let blockedCode = "blocked"
    static let accountDeletedCode = "account_deleted"
    static let notFoundCode = "not_found"
    static let invalidUserIdCode = "invalid_user_id"

    /// The refusal `error` states, or `nil` when it is not one of the two.
    init?(_ error: any Error) {
        guard let appError = error as? AppError else { return nil }
        switch appError {
        case .forbidden:
            self = .forbidden
        case .notFound:
            self = .unavailable
        case .invalidInput:
            // The route's only 400 is `invalid_user_id`.
            self = .unavailable
        default:
            switch appError.code {
            case Self.blockedCode, Self.accountDeletedCode:
                self = .forbidden
            case Self.notFoundCode, Self.invalidUserIdCode:
                self = .unavailable
            default:
                guard appError.clientRefusal == .forbidden else { return nil }
                self = .forbidden
            }
        }
    }
}

/// How a failed reflection save is treated (CL-114, invariant 7): a final
/// refusal of the reflection itself, or a failure that leaves it pending.
///
/// Sources: the deployed route (backend-ref `ef6f6a7ee`,
/// `app/app/api/book/me/reflections/[bookId]/[chapterNumber]/route.ts`) and the
/// W1-BE-NOTEBOOK route (backend base e2326db, same path, with
/// `_lib/reflection-core.ts`):
/// - 400 `invalid_chapter`, `invalid_json`, `invalid_example_id` (`route.ts:37-57`,
///   `:96`): `.invalidInput` today.
/// - 400 `empty_reflection` (`:59-64`), and on W1 400 `reflection_too_long`:
///   `.server(code: …)`.
/// - 403 `chapter_locked` (`:82`) and the account-status 403 `account_deleted`
///   (`_lib/account-guard.ts`): since W2-AI-ASK, `.server(code: …, refusal:
///   .forbidden)`, like every `AppError.ForbiddenReason` (`book_not_started`,
///   `email_verification_required`).
/// - 404 `book_not_found` / `book_version_not_found` and 402
///   `book_limit_reached` (`_lib/ensure-book-started.ts`, `entitlement-repo.ts`):
///   `.notFound` / `.server(code: …)`.
/// - Everything else (offline, a transport failure, 429, 401, a 5xx or the 405 a
///   missing method answers, all `.server` with no HTTP status, an unreadable
///   2xx) is NOT final: the reflection stays pending and is retried on a later
///   load. A `.server` the mapper marks as a refusal (`AppError.clientRefusal`:
///   a non-`invalid*` 400, any 402, a typed 403) is final whatever its code, so
///   an unlisted refusal is never re-sent. An unknown code on a `.server` with
///   no refusal is retried, at most once per load; it is never shown as saved.
enum ReflectionSaveFailure: Equatable {
    /// The server refused the reflection for good: never re-queued.
    case rejected(ReflectionSaveRejection)
    /// Nothing was established: keep it pending.
    case retryable

    /// The final refusal codes, as the routes send them.
    static let finalCodes: Set<String> = [
        "invalid_chapter", "invalid_json", "invalid_example_id",
        "empty_reflection", "reflection_too_long",
        "chapter_locked", "account_deleted",
        "book_not_found", "book_version_not_found", "book_limit_reached",
    ]

    init(_ error: any Error) {
        guard let appError = error as? AppError else {
            // A raw transport error (`URLError`) or anything else: unknown.
            self = .retryable
            return
        }
        let rejection = ReflectionSaveRejection(
            code: appError.code,
            message: appError.errorDescription ?? appError.code
        )
        switch appError {
        case .invalidInput, .forbidden, .notFound:
            self = .rejected(rejection)
        default:
            let isFinal = appError.clientRefusal != nil || Self.finalCodes.contains(appError.code)
            self = isFinal ? .rejected(rejection) : .retryable
        }
    }
}
