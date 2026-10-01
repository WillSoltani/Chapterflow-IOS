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
/// - 403 account status (`_lib/account-guard.ts`, `account_deleted`): `.forbidden`.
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
                return nil
            }
        }
    }
}
