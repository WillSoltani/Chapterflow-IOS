import Foundation

// MARK: - Reading-session Live Activity surface
//
// A Live Activity is a CLAIM on the lock screen. Everything in this file exists
// to keep that claim honest: it may state only what a real reading session has
// really measured, it must stop existing when the session, the account scope or
// the belief in its own freshness stops, and it must never be published into by
// a session other than the one that made it.
//
// The types here are deliberately free of ActivityKit. ActivityKit's attribute
// types are compiled by the app target and the widget extension target (they are
// the RENDERED shape), and this package cannot see them. What this package owns
// is the POLICY — when a claim may be made, updated and withdrawn — which is the
// part that has to be provable in a unit test with a fake clock.

/// What a reading-session claim states about the session that made it.
///
/// Everything here is fixed for the life of one Activity: ActivityKit attributes
/// cannot change after a request, so a value that can change belongs in
/// ``ReadingActivityProgress`` instead.
public struct ReadingActivityClaim: Sendable, Equatable {
    /// The identity of the reading session this claim speaks for. Carried on
    /// every later call so a presenter can refuse work from a session that is
    /// no longer the one it is showing (the WP-EXT-02 identity lesson).
    public let sessionIdentity: String
    public let bookId: String
    public let bookTitle: String
    public let bookEmoji: String
    public let bookColor: String
    public let chapterNumber: Int
    public let chapterTitle: String
    /// Streak truth at the moment of the claim, owned by `EngagementFeature`.
    public let streakAtRisk: Bool
    /// The instant after which this claim can no longer be believed. The system
    /// renders the Activity as stale from here, and the hook ends it the next
    /// time the process runs.
    public let staleDate: Date

    public init(
        sessionIdentity: String,
        bookId: String,
        bookTitle: String,
        bookEmoji: String,
        bookColor: String,
        chapterNumber: Int,
        chapterTitle: String,
        streakAtRisk: Bool,
        staleDate: Date
    ) {
        self.sessionIdentity = sessionIdentity
        self.bookId = bookId
        self.bookTitle = bookTitle
        self.bookEmoji = bookEmoji
        self.bookColor = bookColor
        self.chapterNumber = chapterNumber
        self.chapterTitle = chapterTitle
        self.streakAtRisk = streakAtRisk
        self.staleDate = staleDate
    }
}

/// The changing half of a claim: measured reading, not wall clock.
public struct ReadingActivityProgress: Sendable, Equatable {
    public let sessionIdentity: String
    /// Seconds of reading the ONE owner (``ReadingSessionController``) measured.
    /// Never a second measurement and never elapsed wall clock — an idle reader
    /// is not a reading reader, and the lock screen must not say otherwise.
    public let elapsedSeconds: Int
    /// Fraction of the chapter read, 0…1, as the reader itself reports it.
    public let chapterProgress: Double
    public let streakAtRisk: Bool
    public let staleDate: Date

    public init(
        sessionIdentity: String,
        elapsedSeconds: Int,
        chapterProgress: Double,
        streakAtRisk: Bool,
        staleDate: Date
    ) {
        self.sessionIdentity = sessionIdentity
        self.elapsedSeconds = elapsedSeconds
        self.chapterProgress = max(0, min(1, chapterProgress))
        self.streakAtRisk = streakAtRisk
        self.staleDate = staleDate
    }
}

/// Why a claim was withdrawn. Recorded rather than inferred, because the three
/// reasons are three different promises being kept.
public enum ReadingActivityEndReason: String, Sendable, Equatable {
    /// The reading session it spoke for is over.
    case sessionEnded
    /// The account scope it belonged to is over — sign-out or account deletion.
    /// A deleted account's book title may not stay drawn on a lock screen.
    case scopeEnded
    /// Nothing confirmed the session inside the staleness bound. Unknown is not
    /// stale-forever: what cannot be confirmed is withdrawn.
    case stale
}

/// The book a claim would name, resolved from this account's own published
/// state. `nil` means the app cannot say what is being read — and a claim that
/// cannot name its book is not made at all.
public struct ReadingActivityBookIdentity: Sendable, Equatable {
    public let title: String
    public let emoji: String
    public let color: String

    public init(title: String, emoji: String, color: String) {
        self.title = title
        self.emoji = emoji
        self.color = color
    }
}

// MARK: - Presenter seam

/// The lock-screen surface itself, implemented by the app target on ActivityKit.
///
/// Every method carries the session identity so the implementation can refuse a
/// call from a session it is not showing. A hook that outlives its session must
/// not be able to publish into the next one, and neither end of the seam is
/// allowed to assume the other got that right.
@MainActor
public protocol ReadingActivityPresenting: AnyObject {
    /// The shipped consent posture: iOS Settings → ChapterFlow → Live
    /// Activities, read live. No new consent notion is introduced here.
    var areActivitiesPermitted: Bool { get }
    func present(_ claim: ReadingActivityClaim)
    func update(_ progress: ReadingActivityProgress)
    func end(sessionIdentity: String, reason: ReadingActivityEndReason)
}

// MARK: - Surface composition

/// Where a reader finds the lock-screen surface, the book identity it may name,
/// and the streak truth it may state.
///
/// A process has exactly one lock screen, so ActivityKit is a process-global
/// service and this is the one owner of it — the same shape as
/// `SharedStateWriter.shared`, which owns the process's one App Group. The app
/// target installs the production surface once at launch; tests build their own
/// instance and hand it to the reader directly, so nothing here is shared
/// mutable state between tests.
@MainActor
public final class ReadingActivitySurface {

    /// The process-wide surface. Empty until the app target installs into it,
    /// which is why a unit test that installs nothing sees no Activity.
    public static let shared = ReadingActivitySurface()

    /// The lock-screen surface, or `nil` when nothing is installed.
    public private(set) var presenter: (any ReadingActivityPresenting)?

    /// Resolves the book a claim would name. Answering `nil` withdraws the
    /// claim rather than naming the wrong book.
    public private(set) var bookIdentity: @Sendable (String) -> ReadingActivityBookIdentity?

    /// Streak truth, owned by `EngagementFeature` and read live.
    public private(set) var streakAtRisk: @Sendable () -> Bool

    public init(
        presenter: (any ReadingActivityPresenting)? = nil,
        bookIdentity: @escaping @Sendable (String) -> ReadingActivityBookIdentity? = { _ in nil },
        streakAtRisk: @escaping @Sendable () -> Bool = { false }
    ) {
        self.presenter = presenter
        self.bookIdentity = bookIdentity
        self.streakAtRisk = streakAtRisk
    }

    /// Installs the production surface. Called once, from the app target.
    public func install(
        presenter: any ReadingActivityPresenting,
        bookIdentity: @escaping @Sendable (String) -> ReadingActivityBookIdentity?,
        streakAtRisk: @escaping @Sendable () -> Bool
    ) {
        self.presenter = presenter
        self.bookIdentity = bookIdentity
        self.streakAtRisk = streakAtRisk
    }
}
