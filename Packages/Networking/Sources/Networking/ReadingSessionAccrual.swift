import Foundation

// MARK: - Deployed contract

/// The `POST /book/me/reading-sessions` contract as the backend actually
/// deploys it at the pinned revision `ef6f6a7ee`.
///
/// The route is **not** a session lifecycle. It accepts a single additive
/// increment and answers with the day's running total:
///
/// ```text
/// body    { bookId: String, deltaMs: Int(1…3_600_000), occurredAt?: ISO-8601 }
/// success { readingDay: { totalActiveMs }, trackedMinutesToday }
/// ```
///
/// Evidence — `app/app/api/book/me/reading-sessions/route.ts`:
/// - line 52: `requireInteger(body.deltaMs, "deltaMs", { min: 1, max: 60 * 60 * 1000 })`
///   (`requireInteger` throws `400 invalid_input` when the key is absent);
/// - lines 56-60: `occurredAt` selects the reading-DAY bucket, defaulting to server now;
/// - lines 135-138: the success body carries `readingDay` + `trackedMinutesToday`
///   and **no** `sessionId`, so a server-issued session identity does not exist.
public enum ReadingSessionContract {
    /// Smallest increment the deployed validator accepts.
    public static let minDeltaMs = 1
    /// Largest increment the deployed validator accepts (`60 * 60 * 1000`).
    public static let maxDeltaMs = 60 * 60 * 1000

    /// Longest wall-clock gap between two activity observations that still counts
    /// as continuous reading. A longer gap is a backgrounded app, a locked screen,
    /// or a walked-away reader — it contributes **zero**, never an invented span.
    public static let maxCountedGapSeconds: TimeInterval = 90

    /// Ceiling on locally banked (not yet accepted) reading time: 24 h. Bounds the
    /// accumulator so a pathological clock cannot overflow or bank absurd totals.
    public static let maxBankedMs = 24 * 60 * 60 * 1000

    /// Validates a millisecond increment against the deployed range.
    /// - Throws: ``ReadingSessionContractError/deltaOutOfRange(_:)`` rather than
    ///   letting the client send a request the server is guaranteed to reject.
    @discardableResult
    public static func validate(deltaMs: Int) throws -> Int {
        guard deltaMs >= minDeltaMs, deltaMs <= maxDeltaMs else {
            throw ReadingSessionContractError.deltaOutOfRange(deltaMs)
        }
        return deltaMs
    }

    /// Converts an **incremental** listening/reading duration into an accepted
    /// `deltaMs`. Values above the ceiling are clamped (the increment is real,
    /// only its wire representation is bounded); a nil, non-finite, or
    /// sub-millisecond increment has nothing truthful to report and throws.
    public static func deltaMs(fromIncrementalSeconds seconds: Double?) throws -> Int {
        guard let seconds, seconds.isFinite else {
            throw ReadingSessionContractError.deltaOutOfRange(0)
        }
        let rounded = (seconds * 1000).rounded()
        guard rounded >= Double(minDeltaMs) else {
            throw ReadingSessionContractError.deltaOutOfRange(Int(max(rounded, 0)))
        }
        return min(Int(rounded), maxDeltaMs)
    }
}

/// Refusal to build a reading/listening-session request the deployed validator
/// would reject. Surfacing this locally keeps a guaranteed-400 request off the
/// wire instead of logging a swallowed server error.
public enum ReadingSessionContractError: Error, Equatable, Sendable {
    case deltaOutOfRange(Int)
}

/// One measured span offered to `POST /book/me/reading-sessions`.
///
/// `occurredAt` is when the span ENDED. It selects the server-side reading-DAY
/// bucket (`route.ts:56-60`), so an increment posted late — after a failed
/// attempt, an offline stretch, or an outbox drain the next morning — is still
/// credited to the day it was read. `nil` lets the route default to server now.
public struct ReadingSessionIncrement: Sendable, Equatable {
    public let deltaMs: Int
    public let occurredAt: Date?

    public init(deltaMs: Int, occurredAt: Date? = nil) {
        self.deltaMs = deltaMs
        self.occurredAt = occurredAt
    }
}

/// The deployed success body of `POST /book/me/reading-sessions`.
///
/// Every field is optional: the route omits `readingDay` totals when the user
/// has "Save Reading History" switched off (route.ts:70-80), and an absent
/// total must not be read as "zero minutes read".
public struct ReadingSessionAcceptedResponse: Decodable, Sendable, Equatable {
    public struct ReadingDay: Decodable, Sendable, Equatable {
        public let totalActiveMs: Int?

        public init(totalActiveMs: Int?) {
            self.totalActiveMs = totalActiveMs
        }
    }

    public let readingDay: ReadingDay?
    public let trackedMinutesToday: Int?

    public init(readingDay: ReadingDay?, trackedMinutesToday: Int?) {
        self.readingDay = readingDay
        self.trackedMinutesToday = trackedMinutesToday
    }
}

// MARK: - Accrual

/// Client-side accounting for the reading time the product reports back to the
/// user. This is the number behind "minutes read today", so its arithmetic is
/// deliberately conservative in the user's favour only where the data is real.
///
/// Invariants:
/// 1. **Measured, not assumed.** Time accrues only between two observations
///    separated by at most ``ReadingSessionContract/maxCountedGapSeconds``.
///    A background gap, a suspended app, or a locked screen accrues nothing.
/// 2. **Confirmed before cleared.** ``beginPost(at:)`` moves banked time into an
///    in-flight post; the bank is only relieved of it when the server has
///    accepted it (``confirmPost(_:)``). Time survives offline periods and
///    failed posts.
/// 3. **Never double-counted.** While a post is in flight, ``beginPost(at:)``
///    returns *that same* post — identical token and identical `deltaMs` — so a
///    retry re-sends one interval under one idempotency identity instead of
///    minting a second increment. ``confirmPost(_:)`` is idempotent: confirming
///    the same token twice clears nothing extra.
/// 4. **Bounded.** A single post never exceeds the deployed 1 h ceiling; any
///    remainder stays banked for the next post rather than being clipped away.
///
/// The type is a plain value; the owner (a `@MainActor` reader model) provides
/// isolation, which keeps the arithmetic exhaustively unit-testable.
public struct ReadingSessionAccrual: Sendable, Equatable {

    /// One increment offered to the server, with a stable identity for retries.
    public struct PendingPost: Sendable, Equatable {
        /// Monotonic per-accrual identity. Stable across retries of this interval.
        public let token: UInt64
        /// The measured increment, already inside the deployed 1…3_600_000 range.
        public let deltaMs: Int
        /// When the interval ENDED — decides the server-side reading-day bucket,
        /// so a post replayed after midnight still lands on the day it was read.
        public let occurredAt: Date

        public init(token: UInt64, deltaMs: Int, occurredAt: Date) {
            self.token = token
            self.deltaMs = deltaMs
            self.occurredAt = occurredAt
        }

        /// The wire-facing span, minus the local retry identity.
        public var increment: ReadingSessionIncrement {
            ReadingSessionIncrement(deltaMs: deltaMs, occurredAt: occurredAt)
        }
    }

    /// Measured time not yet accepted by the server, excluding the in-flight post.
    public private(set) var bankedMs: Int = 0
    /// The post awaiting server confirmation, if any.
    public private(set) var inFlight: PendingPost?

    /// Timestamp of the last observation. `nil` means the clock is parked
    /// (suspended/idle) and the next observation starts a fresh interval.
    private var anchor: Date?
    private var nextToken: UInt64 = 1

    /// Creates an accrual. Pass `startedAt` to begin measuring immediately.
    public init(startedAt: Date? = nil) {
        anchor = startedAt
    }

    /// Total measured time not yet accepted, including any in-flight post.
    public var unconfirmedMs: Int { bankedMs + (inFlight?.deltaMs ?? 0) }

    /// Records that the reader is active at `now`, banking the interval since the
    /// previous observation when that interval is short enough to be real.
    public mutating func observeActivity(at now: Date) {
        fold(upTo: now)
        anchor = now
    }

    /// Banks whatever is real up to `now` and parks the clock. Use when reading
    /// stops being observable — backgrounding, idle timeout, teardown — so the
    /// gap that follows can never be mistaken for reading.
    public mutating func park(at now: Date) {
        fold(upTo: now)
        anchor = nil
    }

    /// Restarts measurement at `now` without banking the parked gap.
    public mutating func resume(at now: Date) {
        anchor = now
    }

    /// Offers the next increment to send.
    ///
    /// Returns the existing in-flight post unchanged when one is outstanding, so
    /// a retry carries the same interval and the same token. Returns `nil` when
    /// there is nothing truthful to report.
    public mutating func beginPost(at now: Date) -> PendingPost? {
        if anchor != nil { observeActivity(at: now) }
        if let inFlight { return inFlight }
        guard bankedMs >= ReadingSessionContract.minDeltaMs else { return nil }
        let deltaMs = min(bankedMs, ReadingSessionContract.maxDeltaMs)
        bankedMs -= deltaMs
        let post = PendingPost(token: nextToken, deltaMs: deltaMs, occurredAt: now)
        nextToken &+= 1
        inFlight = post
        return post
    }

    /// Clears an increment the server accepted. Idempotent — a repeated
    /// confirmation of the same token, or of a token that is no longer in
    /// flight, changes nothing.
    public mutating func confirmPost(_ token: UInt64) {
        guard inFlight?.token == token else { return }
        inFlight = nil
    }

    /// Abandons an increment the server permanently rejected, without re-banking
    /// it. Use only for terminal rejections; a transient failure must leave the
    /// post in flight so the next ``beginPost(at:)`` retries it verbatim.
    public mutating func discardPost(_ token: UInt64) {
        guard inFlight?.token == token else { return }
        inFlight = nil
    }

    // MARK: - Private

    private mutating func fold(upTo now: Date) {
        guard let anchor else { return }
        let elapsed = now.timeIntervalSince(anchor)
        // Non-positive: a backwards clock step. Zero contribution, and the caller
        // re-anchors so the new clock becomes the reference.
        guard elapsed > 0 else { return }
        // Longer than a plausible continuous-reading gap: the app was suspended or
        // the reader was away. Contributing here would invent minutes.
        guard elapsed <= ReadingSessionContract.maxCountedGapSeconds else { return }
        let milliseconds = Int((elapsed * 1000).rounded())
        guard milliseconds > 0 else { return }
        bankedMs = min(bankedMs + milliseconds, ReadingSessionContract.maxBankedMs)
    }
}
