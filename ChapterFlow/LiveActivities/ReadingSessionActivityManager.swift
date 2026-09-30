@preconcurrency import ActivityKit
import EngagementFeature
import Foundation
import ReaderFeature

// MARK: - ReadingSessionActivityManager
//
// App-target only: the ActivityKit half of WP-LIVEACTIVITY-01.
//
// This type decides NOTHING. `ReaderFeature`'s `ReadingActivityHook` owns when a
// claim may be made, refreshed and withdrawn — that policy is unit-tested with a
// fake clock, which ActivityKit itself can never be — and this is the surface it
// publishes to. Everything here is the ActivityKit call plus one guard: a call
// that names a session this surface is not showing is dropped, because a hook
// that outlives its session must not be able to publish into the next one
// (the WP-EXT-02 round-4 lesson).
//
// `@MainActor` is required because ActivityAttributes conformances are
// main-actor-isolated in ActivityKit's Swift 6 API surface.

@MainActor
final class ReadingSessionActivityManager: ReadingActivityPresenting {

    // MARK: - Singleton

    /// A process has one lock screen, so this surface has one owner — the same
    /// shape as `SharedStateWriter.shared`, which owns the process's one App
    /// Group. The composition seam is `ReadingActivitySurface`, which is what
    /// features depend on; nothing outside this file references this instance
    /// except the installer.
    static let shared = ReadingSessionActivityManager()
    private init() {}

    // MARK: - State

    private var currentActivity: Activity<ReadingSessionAttributes>?
    /// The session whose claim is on screen. Every call must name it.
    private var currentIdentity: String?

    // MARK: - Consent

    /// The shipped consent posture: iOS Settings → ChapterFlow → Live
    /// Activities, read live on every request. Not cached, because the reader
    /// can switch it off while a session is open, and not a new preference of
    /// our own.
    var areActivitiesPermitted: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    // MARK: - ReadingActivityPresenting

    func present(_ claim: ReadingActivityClaim) {
        guard areActivitiesPermitted else { return }
        // The hook already guarantees one claim at a time. This is the surface
        // refusing to be the place a second Activity comes from anyway: the
        // previous code path ended the old Activity from an unstructured task
        // that could — and did — run AFTER the new request, dismissing the
        // Activity it had just made.
        endCurrentActivity(dismissal: .immediate)

        let attributes = ReadingSessionAttributes(
            bookTitle: claim.bookTitle,
            bookEmoji: claim.bookEmoji,
            bookColor: claim.bookColor,
            chapterNumber: claim.chapterNumber,
            chapterTitle: claim.chapterTitle,
            sessionKind: .reading
        )
        let content = ActivityContent(
            state: ReadingSessionStatus(
                elapsedSeconds: 0,
                chapterProgress: 0,
                isPlaying: false,
                streakAtRisk: claim.streakAtRisk
            ),
            // The hook's own deadline, not a four-hour guess: after it, the
            // system renders this Activity as stale even while the app is
            // suspended and cannot end anything itself.
            staleDate: claim.staleDate,
            relevanceScore: 100
        )
        do {
            currentActivity = try Activity<ReadingSessionAttributes>.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            currentIdentity = claim.sessionIdentity
        } catch {
            // Live Activities are unavailable in some simulators and whenever
            // the system refuses the request. A refused request owns nothing,
            // so the identity is cleared with it — a surface that kept one
            // would silently swallow the next session's calls.
            currentActivity = nil
            currentIdentity = nil
        }
    }

    func update(_ progress: ReadingActivityProgress) {
        guard let activity = currentActivity,
              currentIdentity == progress.sessionIdentity else { return }
        let content = ActivityContent(
            state: ReadingSessionStatus(
                elapsedSeconds: progress.elapsedSeconds,
                chapterProgress: progress.chapterProgress,
                isPlaying: false,
                streakAtRisk: progress.streakAtRisk
            ),
            staleDate: progress.staleDate,
            relevanceScore: 100
        )
        Task { await activity.update(content) }
    }

    func end(sessionIdentity: String, reason: ReadingActivityEndReason) {
        guard currentIdentity == sessionIdentity else { return }
        // A session the reader finished may fade. A session whose ACCOUNT is
        // gone, or one nothing can confirm any more, may not linger for even a
        // few seconds: it is a deleted or unverifiable account's book title on
        // a lock screen (WP-ACCOUNT-02).
        switch reason {
        case .sessionEnded:
            endCurrentActivity(dismissal: .after(Date().addingTimeInterval(5)))
        case .scopeEnded, .stale:
            endCurrentActivity(dismissal: .immediate)
        }
    }

    // MARK: - Reconciliation

    /// Ends every reading-session Activity in this process, whether or not this
    /// instance made it.
    ///
    /// Called at launch. An Activity that outlived the process that requested it
    /// is a claim nothing alive can confirm — the app was force-quit, jetsammed
    /// or crashed mid-session — and an unconfirmable claim is withdrawn rather
    /// than left stating a session, and a book title, that may belong to an
    /// account that has since been signed out or deleted.
    func endEverything() {
        currentActivity = nil
        currentIdentity = nil
        let orphans = Activity<ReadingSessionAttributes>.activities
        guard !orphans.isEmpty else { return }
        Task {
            for orphan in orphans {
                await orphan.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    // MARK: - Internals

    private func endCurrentActivity(dismissal: ActivityUIDismissalPolicy) {
        guard let activity = currentActivity else { return }
        currentActivity = nil
        currentIdentity = nil
        let final = ActivityContent(state: activity.content.state, staleDate: Date())
        Task { await activity.end(final, dismissalPolicy: dismissal) }
    }
}

// MARK: - StreakAtRiskActivityManager

/// The ActivityKit half of the streak countdown. `EngagementFeature`'s
/// `StreakActivityHook` owns the policy; this publishes it.
@MainActor
final class StreakAtRiskActivityManager: StreakActivityPresenting {

    static let shared = StreakAtRiskActivityManager()
    private init() {}

    private var currentActivity: Activity<StreakAtRiskAttributes>?

    /// What ``currentActivity`` states; `nil` exactly when there is none. The
    /// hook reads this rather than keeping its own copy (invariant 11).
    private(set) var liveClaim: StreakActivityClaim?

    var areActivitiesPermitted: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    // MARK: - StreakActivityPresenting

    func present(_ claim: StreakActivityClaim) {
        guard areActivitiesPermitted else { return }
        // One streak countdown at a time, and a new claim REPLACES the live
        // one: end it, then request. This used to return here while one was
        // live, so the next account's claim was swallowed while its hook
        // believed it was on the lock screen (CR1-ungated-branch-review-02).
        if let replaced = currentActivity {
            currentActivity = nil
            liveClaim = nil
            Task { await replaced.end(nil, dismissalPolicy: .immediate) }
        }

        let attributes = StreakAtRiskAttributes(streakDays: claim.streakDays)
        let content = ActivityContent(
            state: StreakAtRiskStatus(midnightDeadline: claim.deadline),
            staleDate: claim.deadline,
            relevanceScore: 50
        )
        do {
            currentActivity = try Activity<StreakAtRiskAttributes>.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            liveClaim = claim
        } catch {
            currentActivity = nil
            liveClaim = nil
        }
    }

    func end(reason: StreakActivityEndReason) {
        guard let activity = currentActivity else { return }
        currentActivity = nil
        liveClaim = nil
        switch reason {
        case .saved:
            // The reader read. Say so for a moment before it goes: that is the
            // one piece of good news this surface ever gets to deliver.
            var saved = activity.content.state
            saved.isStreakSaved = true
            let content = ActivityContent(state: saved, staleDate: Date())
            Task {
                await activity.end(
                    content, dismissalPolicy: .after(Date().addingTimeInterval(3))
                )
            }
        case .expired, .scopeEnded:
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    // MARK: - Reconciliation

    /// Ends every streak countdown in this process. See
    /// ``ReadingSessionActivityManager/endEverything()`` — a countdown that
    /// outlived its process is counting down for nobody.
    func endEverything() {
        currentActivity = nil
        liveClaim = nil
        let orphans = Activity<StreakAtRiskAttributes>.activities
        guard !orphans.isEmpty else { return }
        Task {
            for orphan in orphans {
                await orphan.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
