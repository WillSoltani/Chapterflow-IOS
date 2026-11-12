import Foundation

// MARK: - Safety endpoints
//
// ⛔️ HARD BACKEND DEPENDENCY — NONE OF THESE ROUTES EXIST.
//
// Every endpoint below is a client-contract definition only. Verified against the
// read-only backend reference at `ef6f6a7ee`: `app/app/api/book/me/` contains no
// `blocks` directory, and there is no `book/moderation/reports` route — the only
// moderation routes present are `book/admin/moderation` and
// `admin/metrics/moderation`, neither of which accepts a user report. Backend
// team must add:
//   POST   /book/me/blocks              — block a user
//   DELETE /book/me/blocks/{userId}     — unblock a user
//   GET    /book/me/blocks              — list blocked users
//   POST   /book/moderation/reports     — submit a moderation report
//
// Consequence in production until they ship: every `safetyBlock` and
// `safetyReport` outbox row 404s, is retried to
// `SyncStore.defaultTerminalRetryCeiling`, and quarantines. The client stays
// honest about it — the block holds locally, `SafetyDeliveryBanner` says
// "Block couldn't be sent" / "Report couldn't be sent", and `Try Again` re-arms
// the row — but the `.confirmed` branch ("Our safety team has it and will review
// it") is unreachable by any production path, and no report reaches moderation.
// The App Store UGC obligation that a report reach a human is NOT met by the
// client alone; it is met when these routes are deployed.
//
// PUSH FILTERING is the part the client cannot compensate for at all. A block is
// enforced on this device (the pairs list filters, the detail screen withdraws
// every partner-directed control), but notification fan-out is decided by the
// server. `POST /book/me/pairs/{partnerId}/nudge` arrives as a `partnerNudge`
// push, and a server that has never heard about the block keeps delivering them.
// Nor can the client drop them on arrival: the APNs payload carries `type`,
// `bookId`, `chapterNumber`, `targetId` and `deepLink` and NOTHING that
// identifies the sender — and by the time the extension sees it the phone has
// already buzzed, which is the harm. So once `POST /book/me/blocks` exists the
// backend must also refuse directed actions between a blocked pair and exclude
// blocked recipients from push fan-out. Routed as a backend package; see
// `docs/API-CONTRACT-MISMATCH-AND-RECONCILIATION-PLAN.md` §"user safety has no
// backend at all (WP-SAFE-02)".
//
// Expected request / response shapes are documented on each factory below.
// `FakeSocialRepository` simulates them in-memory for tests and previews.

extension Endpoints {

    // MARK: - Block / unblock

    /// `POST /book/me/blocks` — block `userId`.
    ///
    /// Request body: `{ "userId": "<string>" }`
    /// Response (200): `{ "success": true }`
    public static func blockUser(userId: String) throws -> Endpoint {
        struct Body: Encodable { let userId: String }
        return try Endpoint(method: .post, path: "/book/me/blocks", body: Body(userId: userId))
    }

    /// `DELETE /book/me/blocks/{userId}` — unblock a previously blocked user.
    ///
    /// No request body.
    /// Response (200): `{ "success": true }`
    public static func unblockUser(userId: String) -> Endpoint {
        Endpoint(method: .delete, path: "/book/me/blocks/\(userId.pathSegment)")
    }

    /// `GET /book/me/blocks` — fetch the current user's blocked-user list.
    ///
    /// Response (200): `{ "blockedUsers": [{ "userId": "<string>", "blockedAt": "<iso8601>" }] }`
    public static func getBlockedUsers() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/blocks")
    }

    // MARK: - Moderation reports

    /// `POST /book/moderation/reports` — submit a moderation report.
    ///
    /// At least one of `targetUserId` / `contentId` must be provided.
    ///
    /// Request body:
    /// ```json
    /// {
    ///   "targetUserId": "<string|null>",
    ///   "contentId": "<string|null>",
    ///   "contentType": "<string|null>",
    ///   "reason": "<string>",
    ///   "details": "<string|null>"
    /// }
    /// ```
    /// Response (201): `{ "reportId": "<string>", "status": "received" }`
    /// On 429: standard `{ "error": { "code": "rate_limited", ... } }` envelope.
    public static func submitReport(
        targetUserId: String?,
        contentId: String?,
        contentType: String?,
        reason: String,
        details: String?
    ) throws -> Endpoint {
        struct Body: Encodable {
            let targetUserId: String?
            let contentId: String?
            let contentType: String?
            let reason: String
            let details: String?
        }
        return try Endpoint(
            method: .post,
            path: "/book/moderation/reports",
            body: Body(
                targetUserId: targetUserId,
                contentId: contentId,
                contentType: contentType,
                reason: reason,
                details: details
            )
        )
    }
}
