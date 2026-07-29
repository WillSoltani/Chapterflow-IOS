import Foundation
import Networking

// MARK: - Reading-time endpoint

extension Endpoints {

    /// `POST /book/me/reading-sessions` — report newly accrued active reading time.
    ///
    /// **Verified against the deployed route** (`app/app/api/book/me/reading-sessions/route.ts`
    /// in the backend checkout deployed at `ef6f6a7ee`). The handler reads exactly
    /// three keys:
    ///
    /// - `bookId` — required string, `maxLength: 120`;
    /// - `deltaMs` — required integer, `min: 1`, `max: 3_600_000`
    ///   (``ReadingTimeLimits``). `requireInteger` answers `400 invalid_input`
    ///   when it is missing or not a finite number, so a body without it can
    ///   never be recorded;
    /// - `occurredAt` — optional ISO-8601 string; the server substitutes its own
    ///   clock when absent. Sent explicitly so a report that was held while
    ///   offline still lands in the day it was read.
    ///
    /// The route has **no session concept**: there is no `event`, `chapterId` or
    /// `sessionId` in the request, and its response (`{ readingDay,
    /// trackedMinutesToday }`) never carries a session id. Reading time is
    /// accumulated from the deltas it is sent.
    ///
    /// Declared in this package rather than in `Networking` because
    /// `Endpoints.postReadingSessionEvent` still encodes the start/heartbeat/end
    /// shape the deployed route rejects, and it is still consumed by the audio
    /// and offline-replay paths, which are outside this work package. That
    /// remaining drift is recorded in
    /// `docs/API-CONTRACT-MISMATCH-AND-RECONCILIATION-PLAN.md`.
    static func postReadingTime(
        bookId: String,
        deltaMs: Int,
        occurredAt: Date
    ) throws -> Endpoint {
        struct Body: Encodable {
            let bookId: String
            let deltaMs: Int
            let occurredAt: Date
        }
        return try Endpoint(
            method: .post,
            path: "/book/me/reading-sessions",
            body: Body(bookId: bookId, deltaMs: deltaMs, occurredAt: occurredAt)
        )
    }
}
