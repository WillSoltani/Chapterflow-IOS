import Foundation

// WP-CONTRACT-03 — the reading- and listening-time producers.
//
// Extracted from `Endpoint.swift` to keep that file inside the 600-line budget
// (the contract-comparison lane parses `Endpoint.swift` for the notebook, ask,
// and audio-plan producers, which therefore stay there).
//
// Both factories target the SAME deployed route: `POST /book/me/reading-sessions`
// is an additive increment sink with no session lifecycle. See
// ``ReadingSessionContract`` for the validated bounds and the backend evidence.

public extension Endpoints {

    /// `POST /book/me/reading-sessions` — records `deltaMs` of newly-elapsed
    /// active reading.
    ///
    /// The deployed route is an **increment sink**, not a session lifecycle: it
    /// requires an integer `deltaMs` in 1…3_600_000 and answers
    /// `{ readingDay, trackedMinutesToday }` with no session identity
    /// (`app/app/api/book/me/reading-sessions/route.ts:52,135`). `event` and
    /// `sessionId` are client correlation context the route ignores; the session
    /// identity is minted locally.
    ///
    /// - Parameter increment: the measured span. Its `occurredAt` selects the
    ///   server-side reading-DAY bucket, so a replayed post lands on the day it
    ///   was read rather than the day the outbox drained.
    /// - Throws: ``ReadingSessionContractError/deltaOutOfRange(_:)`` rather than
    ///   sending a request the deployed validator would reject with 400.
    static func postReadingSessionEvent(
        event: String,
        bookId: String,
        chapterId: String,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) throws -> Endpoint {
        let deltaMs = try ReadingSessionContract.validate(deltaMs: increment.deltaMs)
        let occurredAt = increment.occurredAt
        struct Body: Encodable {
            let event: String
            let bookId: String
            let chapterId: String
            let sessionId: String?
            let deltaMs: Int
            let occurredAt: Date?
        }
        return try Endpoint(
            method: .post,
            path: "/book/me/reading-sessions",
            body: Body(
                event: event,
                bookId: bookId,
                chapterId: chapterId,
                sessionId: sessionId,
                deltaMs: deltaMs,
                occurredAt: occurredAt
            )
        )
    }

    /// `POST /book/me/reading-sessions` — audio listening session event.
    ///
    /// Mirrors `postReadingSessionEvent` but carries a `source: "audio"` field
    /// so the backend can count listening time toward reading sessions/streak.
    ///
    /// `listeningSeconds` is the **incremental** listening time since the last
    /// posted event (`AudioPlayerModel.startHeartbeat` resets its window on each
    /// tick), so it converts directly into the `deltaMs` the deployed route
    /// requires. Lifecycle-only events carry no increment and are refused rather
    /// than sent as a guaranteed 400 or padded with invented time.
    ///
    /// - Throws: ``ReadingSessionContractError/deltaOutOfRange(_:)`` when the
    ///   increment is absent, non-finite, or rounds below one millisecond.
    static func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        listeningSeconds: Double?
    ) throws -> Endpoint {
        let deltaMs = try ReadingSessionContract.deltaMs(fromIncrementalSeconds: listeningSeconds)
        // The route defaults an absent `occurredAt` to server now (route.ts:56-60),
        // which is correct here: audio increments are posted as they happen.
        let occurredAt: Date? = nil
        struct Body: Encodable {
            let event: String
            let bookId: String
            let chapterNumber: Int
            let sessionId: String?
            let listeningSeconds: Double?
            let deltaMs: Int
            let occurredAt: Date?
            let source: String
        }
        return try Endpoint(
            method: .post,
            path: "/book/me/reading-sessions",
            body: Body(
                event: event,
                bookId: bookId,
                chapterNumber: chapterNumber,
                sessionId: sessionId,
                listeningSeconds: listeningSeconds,
                deltaMs: deltaMs,
                occurredAt: occurredAt,
                source: "audio"
            )
        )
    }
}
