import Foundation

/// Reads the current ``SharedAppStateSnapshot`` from the App Group `UserDefaults` suite.
///
/// Extensions (widgets, Live Activities, watch) call ``load()`` to obtain the last
/// snapshot written by the main app. Reading is always synchronous and non-throwing:
/// any missing, corrupt, or unrecognised field degrades to a safe default rather than
/// crashing. An empty / never-written App Group returns an all-defaults snapshot.
///
/// ```swift
/// // Inside a WidgetKit timeline provider:
/// let snapshot = SharedStateReader().load()
/// Text("\(snapshot.streakDays) day streak")
/// ```
public struct SharedStateReader: @unchecked Sendable { // UserDefaults is thread-safe

    private let defaults: UserDefaults

    /// Creates a reader backed by the given `UserDefaults` suite name.
    ///
    /// - Parameter suiteName: Override for tests; uses the App Group suite by default.
    public init(suiteName: String? = nil) {
        self.defaults = UserDefaults(suiteName: suiteName ?? AppGroup.identifier) ?? .standard
    }

    // MARK: - Public API

    /// Loads and returns the latest snapshot from the App Group.
    ///
    /// Every field is read leniently — a missing or invalid value degrades to a
    /// sane default. This method never throws, never force-unwraps, never crashes.
    public func load() -> SharedAppStateSnapshot {
        let streakDays = max(0, defaults.integer(forKey: SharedStateKeys.streakDays))
        let longestStreak = max(0, defaults.integer(forKey: SharedStateKeys.longestStreak))
        let streakShieldsHeld = max(0, defaults.integer(forKey: SharedStateKeys.streakShieldsHeld))
        let streakAtRisk = defaults.bool(forKey: SharedStateKeys.streakAtRisk)
        let dueReviewCount = max(0, defaults.integer(forKey: SharedStateKeys.dueReviewCount))
        let rawGoal = defaults.object(forKey: SharedStateKeys.dailyGoalMinutes) as? Int
        let dailyGoalMinutes = rawGoal.map {
            DailyGoalStore.tiers.contains($0) ? $0 : DailyGoalStore.defaultGoalMinutes
        } ?? DailyGoalStore.defaultGoalMinutes
        let goalProgressMinutes = max(0, defaults.integer(forKey: SharedStateKeys.goalProgressMinutes))
        let rawTimestamp = defaults.object(forKey: SharedStateKeys.lastUpdated) as? Double
        let lastUpdated = rawTimestamp.map { Date(timeIntervalSince1970: $0) } ?? .distantPast

        // Read the card as it was STORED, before any clamping: the stamp the
        // writer committed covers the stored values, so recomputing it from
        // corrected ones would fail an intact card.
        var snapshot = SharedAppStateSnapshot(
            streakDays: streakDays,
            longestStreak: longestStreak,
            streakShieldsHeld: streakShieldsHeld,
            streakAtRisk: streakAtRisk,
            continueBookId: defaults.string(forKey: SharedStateKeys.continueBookId),
            continueBookTitle: defaults.string(forKey: SharedStateKeys.continueBookTitle),
            continueBookCoverEmoji: defaults.string(forKey: SharedStateKeys.continueBookCoverEmoji),
            continueBookCoverColor: defaults.string(forKey: SharedStateKeys.continueBookCoverColor),
            continueBookArtworkFingerprint: defaults.string(
                forKey: SharedStateKeys.continueBookArtworkFingerprint
            ),
            continueChapterNumber: defaults.object(
                forKey: SharedStateKeys.continueChapterNumber
            ) as? Int,
            continueProgress: defaults.object(forKey: SharedStateKeys.continueProgress) as? Double,
            dueReviewCount: dueReviewCount,
            dailyGoalMinutes: dailyGoalMinutes,
            goalProgressMinutes: goalProgressMinutes,
            lastUpdated: lastUpdated
        )

        // A stamp that disagrees with the fields around it means those fields
        // do not belong to one another — a write this reader arrived in the
        // middle of, or one a suspended process never finished. The values are
        // individually well-formed and jointly a lie, so the card goes rather
        // than the widget rendering a title over the previous book's cover.
        //
        // No stamp at all is a snapshot written before this key existed. It is
        // read as it always was; the widget treats an unstamped card as having
        // no artwork, so the worst it can show is the generated cover.
        if let stored = defaults.string(forKey: SharedStateKeys.continueIdentityStamp),
           stored != snapshot.continueIdentityStamp {
            snapshot.dropContinueIdentity()
        }
        snapshot.continueProgress = snapshot.continueProgress.map { max(0, min(1, $0)) }
        return snapshot
    }
}
