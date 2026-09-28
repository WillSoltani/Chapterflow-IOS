import Foundation
import CoreKit
import Networking
import Persistence

// MARK: - The server's due-card TOTAL

extension Endpoints {
    /// `GET /book/me/reviews?mode=stats` → `{ stats: { totalCards, dueCards, avgRetrievability, bookIds } }`.
    ///
    /// Deployed `me/reviews/route.ts:27-31` + `_lib/fsrs-repo.ts:290-317`.
    /// `dueCards` is the TOTAL due count. The due-mode `count` is not: it is
    /// the length of one page, capped at the page size (`route.ts:68-95`).
    static func getReviewStats() -> Endpoint {
        Endpoint(
            method: .get,
            path: "/book/me/reviews",
            query: [URLQueryItem(name: "mode", value: "stats")],
            requiresAuth: true
        )
    }
}

/// The part of the stats body the App Group snapshot states.
struct ReviewStatsResponse: Decodable, Sendable {
    struct Stats: Decodable, Sendable {
        let dueCards: Int
    }

    let stats: Stats
}

// MARK: - The session permit, as the writer's seal

/// One session's permit ticket, handed to ``SharedStateWriter`` so the App
/// Group write commits under it at FLUSH time — or not at all.
///
/// Checking the permit when the publish is requested is not enough: the
/// writer debounces and chains its flushes, so a scope can end between the
/// request and the write (CR2-persistence-schema-and-data-actors-07).
/// `SessionWorkPermit.commit` runs the write while holding the same boundary
/// `quiesce()`/`invalidate()` wait on, so once either returns, no write of
/// this ticket is running or can start.
struct SessionPermitWriteSeal: SharedStateWriteSeal {
    let permit: SessionWorkPermit
    let ticket: UInt64

    func isOpen() -> Bool {
        (try? permit.validate(ticket)) != nil
    }

    func commitWrite(_ write: () -> Void) -> Bool {
        (try? permit.commit(ticket) { write() }) != nil
    }
}
