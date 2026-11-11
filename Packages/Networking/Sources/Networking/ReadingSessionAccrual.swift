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

// MARK: - The reader's own day (H6, OD-29)

/// The reader's IANA time zone, as the reading-day routes take it.
///
/// W2-BE-READING-DAY (backend `f6c776d`, `me/reading-sessions/route.ts:59-84`,
/// `me/dashboard/route.ts:43-47`, `me/streak/route.ts:33-37`) buckets reading minutes
/// in the zone the request names; an invalid zone is treated as absent, never a
/// 4xx. The deployed server (`ef6f6a7ee`) ignores it until the W8 deploy.
public enum ReadingDayZone {
    /// The zone the process treats as current, for tests (``current()``).
    @TaskLocal public static var override: TimeZone?

    /// The device's IANA identifier now, or `nil` when its zone has none.
    public static func current() -> String? {
        identifier(of: override ?? .current)
    }

    /// `zone`'s identifier when it is an IANA name (`Area/Location`, or `UTC` /
    /// `GMT`), else `nil`: an offset zone (`GMT+0530`) or an abbreviation (`EST`)
    /// is never sent, so the server falls back to the zone it stored.
    public static func identifier(of zone: TimeZone) -> String? {
        let id = zone.identifier
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/_+-"))
        let isRegion = id.contains("/") && !id.hasPrefix("/") && !id.hasSuffix("/")
        guard isRegion || id == "UTC" || id == "GMT",
              id.unicodeScalars.allSatisfy(allowed.contains),
              TimeZone(identifier: id) != nil else { return nil }
        return id
    }

    /// The `timezone` query item, or none when no IANA zone is known.
    static func queryItems(_ zone: String?) -> [URLQueryItem] {
        zone.map { [URLQueryItem(name: "timezone", value: $0)] } ?? []
    }
}

/// One measured span offered to `POST /book/me/reading-sessions`.
///
/// `occurredAt` is when the span ENDED. It selects the server-side reading-DAY
/// bucket (`route.ts:56-60`), so an increment posted late — after a failed
/// attempt, an offline stretch, or an outbox drain the next morning — is still
/// credited to the day it was read. `nil` lets the route default to server now.
///
/// `timezone` is the IANA zone the span was measured in (``ReadingDayZone``),
/// captured with `occurredAt` and replayed verbatim, so the server files it on
/// the reader's own day even when the outbox replays it after a trip. `nil` is
/// omitted on the wire. It never enters an idempotency key.
public struct ReadingSessionIncrement: Sendable, Equatable {
    public let deltaMs: Int
    public let occurredAt: Date?
    public let timezone: String?

    public init(deltaMs: Int, occurredAt: Date? = nil, timezone: String? = nil) {
        self.deltaMs = deltaMs
        self.occurredAt = occurredAt
        self.timezone = timezone
    }
}

/// The deployed success body of `POST /book/me/reading-sessions`.
///
/// The route ALWAYS answers with both keys. It initialises
/// `readingDay = { totalActiveMs: 0 }` (`route.ts:73`), replaces it with the
/// stored day only when the user has "Save Reading History" switched on
/// (`route.ts:75-82`), and returns `readingDay` plus
/// `trackedMinutesToday = floor(totalActiveMs / 60000)` on its single success
/// path (`route.ts:144-146`). With reading history off it therefore emits a
/// ZERO — it does not omit the total.
///
/// Two consequences, and neither is "the user read nothing":
/// - a returned `0` means the day was not RECORDED, so it must never overwrite
///   or contradict what the client measured;
/// - the fields are optional here as decode tolerance only — a response that
///   ever loses a key must not fail the whole request, since the increment it
///   acknowledges has already been applied server-side.
public struct ReadingSessionAcceptedResponse: Decodable, Sendable, Equatable {
    public struct ReadingDay: Decodable, Sendable, Equatable {
        public let totalActiveMs: Int?

        public init(totalActiveMs: Int?) {
            self.totalActiveMs = totalActiveMs
        }
    }

    public let readingDay: ReadingDay?
    /// The total for ``dayKey``, which an outbox replay can make an earlier
    /// date: never today's total (`reading-sessions/route.ts:174-176` at `f6c776d`).
    public let trackedMinutesToday: Int?
    /// The reader-day key this delivery was filed under, once W2-BE-READING-DAY
    /// is deployed; `nil` before (the deployed route sends none).
    public let dayKey: String?
    /// The canonical zone ``dayKey`` is in (`Intl`'s name, which can differ from
    /// the identifier sent); `nil` before the deploy.
    public let readingDayTimezone: String?

    public init(
        readingDay: ReadingDay?, trackedMinutesToday: Int?,
        dayKey: String? = nil, readingDayTimezone: String? = nil
    ) {
        self.readingDay = readingDay
        self.trackedMinutesToday = trackedMinutesToday
        self.dayKey = dayKey
        self.readingDayTimezone = readingDayTimezone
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
/// 3. **Single-flight, so never double-counted.** The deployed route is NOT
///    idempotent: it performs an unconditional `ADD totalActiveMs :delta`
///    (`app/app/api/book/_lib/book-metrics-repo.ts:111`) and reads no
///    `Idempotency-Key` header, so a client-side identity cannot make a second
///    transmission of the same interval safe — only *not transmitting it twice*
///    can. ``beginPost(at:)`` therefore hands out an interval to **one** sender
///    at a time: while a post is being transmitted it returns `nil`, and the
///    same interval becomes available again (same token, same `deltaMs`) only
///    after ``releasePost(_:)`` reports that transmission failed.
///    ``confirmPost(_:)`` is idempotent: confirming the same token twice clears
///    nothing extra.
/// 4. **Never answered for by a bank that is going away.** After
///    ``claimAllForHandOff(at:)`` has emptied this accrual on behalf of an
///    owner that is being torn down, ``releasePost(_:)`` stops re-banking the
///    interval it was still transmitting and hands it BACK to that sender,
///    which must record it durably. Re-banking it would return real measured
///    time to storage that is about to be freed.
/// 5. **Bounded.** A single post never exceeds the deployed 1 h ceiling; any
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
        /// The IANA zone the interval was measured in, captured with
        /// ``occurredAt`` (``ReadingDayZone/current()``); `nil` when the device's
        /// zone has no IANA name.
        public let timezone: String?

        public init(token: UInt64, deltaMs: Int, occurredAt: Date, timezone: String? = nil) {
            self.token = token
            self.deltaMs = deltaMs
            self.occurredAt = occurredAt
            self.timezone = timezone
        }

        /// The wire-facing span, minus the local retry identity.
        public var increment: ReadingSessionIncrement {
            ReadingSessionIncrement(deltaMs: deltaMs, occurredAt: occurredAt, timezone: timezone)
        }
    }

    /// Measured time not yet accepted by the server, excluding the in-flight post.
    public private(set) var bankedMs: Int = 0
    /// The post awaiting server confirmation, if any.
    public private(set) var inFlight: PendingPost?
    /// Whether ``inFlight`` is currently held by a sender. The single-flight
    /// latch: a second caller cannot be handed an interval that is already on
    /// the wire, because the deployed route would add it a second time.
    public private(set) var isTransmitting: Bool = false

    /// Timestamp of the last observation. `nil` means the clock is parked
    /// (suspended/idle) and the next observation starts a fresh interval.
    private var anchor: Date?
    private var nextToken: UInt64 = 1

    /// The token of the interval another sender was still transmitting when
    /// ``claimAllForHandOff(at:)`` ran, if any.
    ///
    /// A hand-off happens because the owner of this accrual is about to stop
    /// existing, and it takes every other interval with it. The bank that
    /// ``releasePost(_:)`` would normally hand a failed interval back to is
    /// therefore no longer reachable by anyone: nothing re-offers it, and the
    /// measured time silently disappears. While this is armed, a release gives
    /// the interval up to its sender instead.
    private var handedOffToken: UInt64?

    /// Creates an accrual. Pass `startedAt` to begin measuring immediately.
    public init(startedAt: Date? = nil) {
        anchor = startedAt
    }

    /// Total measured time not yet accepted, including any in-flight post.
    public var unconfirmedMs: Int { bankedMs + (inFlight?.deltaMs ?? 0) }

    /// Whether the clock is running. `false` after ``park(at:)`` and before the
    /// first observation — the caller must not re-anchor a parked accrual, or a
    /// paused reader/listener would silently start accruing again.
    public var isMeasuring: Bool { anchor != nil }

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

    /// Claims the next increment to send.
    ///
    /// Returns `nil` — never a second copy — when another sender is already
    /// transmitting an interval, because the deployed route adds every delivery
    /// it receives. Returns the SAME unconfirmed post (same token, same
    /// `deltaMs`) once ``releasePost(_:)`` has reported the previous attempt
    /// failed, so a retry re-sends one interval rather than minting another.
    /// Returns `nil` when there is nothing truthful to report.
    ///
    /// Every non-`nil` result MUST be answered with exactly one of
    /// ``confirmPost(_:)``, ``releasePost(_:)``, or ``discardPost(_:)``.
    public mutating func beginPost(at now: Date) -> PendingPost? {
        if anchor != nil { observeActivity(at: now) }
        guard !isTransmitting else { return nil }
        if let inFlight {
            isTransmitting = true
            return inFlight
        }
        guard bankedMs >= ReadingSessionContract.minDeltaMs else { return nil }
        let deltaMs = min(bankedMs, ReadingSessionContract.maxDeltaMs)
        bankedMs -= deltaMs
        let post = PendingPost(
            token: nextToken, deltaMs: deltaMs, occurredAt: now, timezone: ReadingDayZone.current()
        )
        nextToken &+= 1
        inFlight = post
        isTransmitting = true
        return post
    }

    /// Clears an increment the server accepted. Idempotent — a repeated
    /// confirmation of the same token, or of a token that is no longer in
    /// flight, changes nothing.
    public mutating func confirmPost(_ token: UInt64) {
        guard inFlight?.token == token else { return }
        inFlight = nil
        isTransmitting = false
        handedOffToken = nil
    }

    /// Reports that a transmission finished WITHOUT acceptance, releasing the
    /// single-flight latch so the same interval can be retried verbatim. The
    /// time stays unconfirmed: it is neither lost nor counted.
    ///
    /// Unless a hand-off has already run. ``claimAllForHandOff(at:)`` empties
    /// this accrual for an owner that is being torn down, so re-banking here
    /// would hand a real measured interval back to storage nothing will read
    /// again — the loss this type exists to prevent. In that case the accrual
    /// gives the interval UP: it is removed from here, returned to the caller,
    /// and offered to no one else. The caller becomes its single owner and must
    /// answer for it exactly once, by recording it durably or by handing it
    /// back with ``returnUnrecorded(_:)``.
    ///
    /// - Returns: the interval when ownership moved to the caller, `nil` when
    ///   this accrual kept it for a later retry (or the token is not in flight).
    public mutating func releasePost(_ token: UInt64) -> PendingPost? {
        guard let post = inFlight, post.token == token else { return nil }
        isTransmitting = false
        guard handedOffToken == token else { return nil }
        inFlight = nil
        handedOffToken = nil
        return post
    }

    /// Abandons an increment the server permanently rejected, without re-banking
    /// it. Use only for terminal rejections; a transient failure must call
    /// ``releasePost(_:)`` instead so the interval is retried verbatim.
    public mutating func discardPost(_ token: UInt64) {
        guard inFlight?.token == token else { return }
        inFlight = nil
        isTransmitting = false
        handedOffToken = nil
    }

    // MARK: - Terminal hand-off

    /// Claims EVERY interval this accrual can still hand out, transferring
    /// ownership of each to the caller **by value**.
    ///
    /// Use when the owner of this accrual is about to stop existing — a reader
    /// being popped, a scene leaving the foreground — and the time has to be
    /// answered for by something that outlives it. After this returns the
    /// accrual holds none of the claimed time and will never offer it again, so
    /// the caller is now the single sender: exactly the property the deployed
    /// route depends on, since it adds every delivery it receives
    /// (`app/app/api/book/_lib/book-metrics-repo.ts:111`).
    ///
    /// An interval another sender is still **transmitting** is not claimed:
    /// stealing it would put the same delta on the wire twice, and the deployed
    /// route adds every delivery it receives. That one interval stays with its
    /// sender — which now answers for it durably, because ``releasePost(_:)``
    /// gives it up rather than re-banking it (invariant 4).
    ///
    /// Everything else leaves, including ``bankedMs`` measured *behind* a post
    /// that is stuck on a slow link. The bank is disjoint from the wire — no
    /// sender holds it — so claiming it cannot double-transmit anything, while
    /// withholding it would strand a whole sitting's reading in an accrual that
    /// is about to be deallocated.
    ///
    /// Every returned post must be answered exactly once: recorded (accepted or
    /// durably queued) or handed back with ``returnUnrecorded(_:)``.
    public mutating func claimAllForHandOff(at now: Date) -> [PendingPost] {
        // Fold the stretch since the last observation exactly as a post would,
        // so the hand-off credits everything measurable up to this instant.
        if anchor != nil { observeActivity(at: now) }

        var claimed: [PendingPost] = []
        // An unconfirmed interval no sender is holding: ownership moves out of
        // this value with the post itself.
        if !isTransmitting, let idle = inFlight {
            inFlight = nil
            claimed.append(idle)
        }
        while bankedMs >= ReadingSessionContract.minDeltaMs {
            let deltaMs = min(bankedMs, ReadingSessionContract.maxDeltaMs)
            bankedMs -= deltaMs
            claimed.append(PendingPost(
                token: nextToken, deltaMs: deltaMs, occurredAt: now, timezone: ReadingDayZone.current()
            ))
            nextToken &+= 1
        }
        // Whatever is still on the wire can no longer be answered by re-banking:
        // this accrual is done handing out time, and its owner is going away.
        if isTransmitting { handedOffToken = inFlight?.token }
        return claimed
    }

    /// Returns a post claimed by ``claimAllForHandOff(at:)`` that NOTHING would
    /// take — neither the server nor durable storage — to the bank.
    ///
    /// The time is real and still unrecorded, so it is kept rather than
    /// reported as recorded. Call at most once per claimed post: the accrual
    /// cannot tell a second return of the same interval from a new one, and the
    /// route would add it twice.
    public mutating func returnUnrecorded(_ post: PendingPost) {
        bankedMs = min(bankedMs + post.deltaMs, ReadingSessionContract.maxBankedMs)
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
