import Foundation

// MARK: - Account lifecycle endpoints
//
// Pinned to the DEPLOYED routes, read at backend revision `ef6f6a7ee`:
//   app/app/api/book/me/account/delete/route.ts
//   app/app/api/book/me/account/deactivate/route.ts
//   app/app/api/book/me/export/route.ts

public extension Endpoints {

    /// `GET /book/me/export` — request a full JSON export of the user's data.
    /// Returns the raw export payload; callers use `APIClientProtocol.sendData`.
    ///
    /// The deployed route requires a sign-in within the last 10 minutes
    /// (`requireRecentAuth`, else `401 reauth_required`) and caps the export at
    /// 5 requests per user per day (`429`).
    static func getExport() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/export", requiresAuth: true)
    }

    /// `POST /book/me/account/deactivate` — reversible: the account is marked
    /// `deactivated`, an active Stripe subscription is set to cancel at period
    /// end, and Cognito sessions are revoked. Signing in again reactivates it.
    ///
    /// The route reads no request body and requires no step-up; `{}` on the wire.
    /// Answers `{ success: true, redirectTo: "/auth/logout" }`.
    static func deactivateAccount() throws -> Endpoint {
        return try Endpoint(method: .post, path: "/book/me/account/deactivate", body: EmptyRequestBody())
    }

    /// `POST /book/me/account/delete` — the account is marked `deleted` and the
    /// user can never reactivate it themselves (only an operator can reverse it),
    /// an active Stripe subscription is cancelled immediately, Cognito sessions
    /// are revoked globally, and a linked Apple identity is revoked server-side.
    ///
    /// The route refuses to act without BOTH:
    ///  - a sign-in within the last 10 minutes (`requireRecentAuth`, 10 minutes)
    ///    — otherwise `401 reauth_required` with `details.reauth = true`; and
    ///  - a body whose `confirm` is exactly `"DELETE"` — otherwise
    ///    `400 confirmation_required`.
    ///
    /// Answers `{ success: true, redirectTo: "/auth/logout" }`. A client that
    /// omits the confirmation cannot delete an account, only fail.
    static func deleteAccount() throws -> Endpoint {
        return try Endpoint(method: .post, path: "/book/me/account/delete", body: AccountDeleteConfirmationBody())
    }
}
