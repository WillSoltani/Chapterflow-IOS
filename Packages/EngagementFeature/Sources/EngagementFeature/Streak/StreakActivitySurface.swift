import Foundation

// MARK: - Streak-at-risk Live Activity surface
//
// WP-LIVEACTIVITY-01. `StreakAtRiskActivityManager` shipped with the same
// problem as its reading-session sibling: fully built, never called. The
// countdown it renders is the strongest claim the app makes — "your streak dies
// at midnight" — so it is also the one that must be withdrawn the instant it
// stops being true.
//
// EngagementFeature owns streak truth, so the POLICY lives here and the
// ActivityKit surface is injected. Nothing in this file imports ActivityKit:
// the attribute types are compiled by the app and widget targets, which this
// package cannot see, and the part worth testing is the decision anyway.

/// What a streak-at-risk claim states.
public struct StreakActivityClaim: Sendable, Equatable {
    /// The streak the reader would lose. Server truth, never derived here.
    public let streakDays: Int
    /// Local midnight, after which the claim is simply false.
    public let deadline: Date

    public init(streakDays: Int, deadline: Date) {
        self.streakDays = streakDays
        self.deadline = deadline
    }
}

/// Why the countdown was withdrawn.
public enum StreakActivityEndReason: String, Sendable, Equatable {
    /// The reader read: the server confirmed a reading today, so the streak is
    /// safe and the warning is over. Never inferred from "not at risk" alone.
    case saved
    /// The deadline passed, or the countdown stopped being true without a
    /// confirmed reading. The neutral withdrawal: it claims nothing either way,
    /// and a finished timer is not a truth to keep displaying.
    case expired
    /// The account it belonged to is gone — signed out, or deleted.
    case scopeEnded
}

/// The lock-screen countdown, implemented by the app target on ActivityKit.
@MainActor
public protocol StreakActivityPresenting: AnyObject {
    /// The shipped consent posture: iOS Settings → ChapterFlow → Live
    /// Activities, read live.
    var areActivitiesPermitted: Bool { get }
    /// The claim the lock screen is showing right now, or `nil` when it shows
    /// none. There is one lock screen, so this is the ONE record of what it
    /// states: hooks read it rather than keeping copies that could disagree.
    var liveClaim: StreakActivityClaim? { get }
    func present(_ claim: StreakActivityClaim)
    func end(reason: StreakActivityEndReason)
}

/// Where a streak claim is published. One per process, like the lock screen it
/// speaks to; tests build their own instance rather than sharing this one.
@MainActor
public final class StreakActivitySurface {
    public static let shared = StreakActivitySurface()

    public private(set) var presenter: (any StreakActivityPresenting)?

    public init(presenter: (any StreakActivityPresenting)? = nil) {
        self.presenter = presenter
    }

    /// Installs the production surface. Called once, from the app target.
    public func install(presenter: any StreakActivityPresenting) {
        self.presenter = presenter
    }
}

// MARK: - Hook

/// Decides when the lock screen may warn that a streak is about to be lost.
///
/// A hook, not an owner: ``StreakModel`` remains the single owner of streak
/// state, and this type never fetches, never derives a streak and never writes
/// one. It is handed the truth the model already has and answers with a call on
/// the surface.
@MainActor
public final class StreakActivityHook {

    /// The streak truth a claim may state. `nil` means the app has no streak
    /// truth to state — signed out, erased, or never loaded — which withdraws
    /// any claim rather than leaving the last account's countdown running.
    public struct Truth: Sendable, Equatable {
        public let streakDays: Int
        public let isAtRisk: Bool
        public let deadline: Date
        /// Whether the server confirmed a reading on the reader's current day
        /// (V0-01). Defaults to `false`: "saved" is a claim, and a claim is
        /// never made without its confirmation.
        public let readToday: Bool

        public init(streakDays: Int, isAtRisk: Bool, deadline: Date, readToday: Bool = false) {
            self.streakDays = streakDays
            self.isAtRisk = isAtRisk
            self.deadline = deadline
            self.readToday = readToday
        }
    }

    private let surface: StreakActivitySurface

    /// The claim currently on the lock screen, as the presenter reports it.
    ///
    /// Read, never stored. Each scope's streak model has its own hook, but
    /// they share one lock screen: a hook that kept its own copy started the
    /// next account's scope believing the screen was empty while the previous
    /// account's countdown was still on it, and `present` was then swallowed
    /// (CR1-ungated-branch-review-02, invariant 11). Asking the presenter means
    /// the hook and the presenter cannot disagree.
    public var liveClaim: StreakActivityClaim? { surface.presenter?.liveClaim }

    public init(surface: StreakActivitySurface) {
        self.surface = surface
    }

    /// Reconciles the lock screen with the streak truth as of `instant`.
    ///
    /// Idempotent: called with the same truth twice it publishes once, because
    /// a countdown that is re-requested every refresh is two countdowns.
    public func observe(_ truth: Truth?, at instant: Date) {
        // No truth to state. Anything still counting down belongs to an account
        // that is no longer here (WP-ACCOUNT-02).
        guard let truth else { return withdraw(.scopeEnded) }

        if let live = liveClaim {
            if !truth.isAtRisk {
                // No longer at risk. Only a reading the server confirmed for
                // today, before this countdown ran out, is "saved" (V0-01).
                // After midnight, before 8 pm on a new day, or at a zero streak,
                // nothing is at risk and nobody has read: the countdown goes
                // neutrally, claiming nothing.
                let saved = truth.readToday && truth.streakDays > 0 && instant < live.deadline
                return withdraw(saved ? .saved : .expired)
            } else if instant >= live.deadline
                || live.deadline != truth.deadline
                || live.streakDays != truth.streakDays {
                // The deadline arrived, or this is a different day's streak. A
                // finished countdown states nothing true, and tomorrow's risk
                // is a new claim rather than an edit of yesterday's. The
                // withdrawal falls through so one call leaves the lock screen
                // agreeing with the truth it was given.
                withdraw(.expired)
            } else {
                return
            }
        }

        guard truth.isAtRisk, truth.streakDays > 0, instant < truth.deadline else { return }
        guard let presenter = surface.presenter, presenter.areActivitiesPermitted else { return }
        presenter.present(StreakActivityClaim(streakDays: truth.streakDays, deadline: truth.deadline))
    }

    /// Withdraws whatever countdown is on the lock screen, because the scope
    /// that stated it has ended. The session owner calls this on sign-out,
    /// account deletion and account replacement, before the next scope exists
    /// (invariant 10).
    public func withdrawForScopeEnd() {
        withdraw(.scopeEnded)
    }

    private func withdraw(_ reason: StreakActivityEndReason) {
        guard let presenter = surface.presenter, presenter.liveClaim != nil else { return }
        presenter.end(reason: reason)
    }
}
