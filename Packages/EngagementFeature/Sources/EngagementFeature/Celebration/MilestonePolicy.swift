import Foundation

// MARK: - CelebrationTier

/// How significant a ``CelebrationEvent`` is for the reward layer.
///
/// The design language (`DESIGN_LANGUAGE_SPEC.md` §Motion) reserves the
/// full-screen celebration + confetti for *real* milestones — streak
/// multiples, book/journey completion, tier promotion, badges, event
/// completion. Everything else (a single day's streak increment, a flow-point
/// gain, an insight-spark prompt) is `.none`: it never inflates into a
/// celebration.
public enum CelebrationTier: String, Sendable, Equatable, CaseIterable {
    /// A genuine milestone — warrants the full celebration overlay + confetti.
    case milestone
    /// Not celebration-worthy. Presenting one would be "celebration inflation",
    /// which the spec defines as a defect.
    case none
}

// MARK: - MilestonePolicy

/// The single, pure decision point for the celebration layer.
///
/// Every celebration trigger — ``CelebrationPresenter`` enqueue, the
/// ``CelebrationView`` confetti gate — routes through ``decision(for:)``. It is
/// a pure function of the event alone (no I/O, no state, no `@MainActor`), so it
/// is trivially unit-testable and deterministic.
///
/// `event -> (celebrate?, tier)`.
public enum MilestonePolicy {

    /// The verdict for a single event.
    public struct Decision: Sendable, Equatable {
        /// Whether this event may be presented as a celebration at all.
        public let shouldCelebrate: Bool
        /// The event's significance tier.
        public let tier: CelebrationTier
        /// Whether the celebration warrants confetti (still suppressed at the
        /// view layer when Reduce Motion is enabled — see ``CelebrationView``).
        public let wantsConfetti: Bool

        public init(shouldCelebrate: Bool, tier: CelebrationTier, wantsConfetti: Bool) {
            self.shouldCelebrate = shouldCelebrate
            self.tier = tier
            self.wantsConfetti = wantsConfetti
        }

        /// A non-celebration verdict.
        static let suppressed = Decision(shouldCelebrate: false, tier: .none, wantsConfetti: false)
    }

    /// The verdict for `event`.
    ///
    /// Real milestones (celebrate + confetti): a chapter's completed loop, a
    /// tier promotion, a streak multiple, a badge, a completed multi-book
    /// journey, a completed seasonal event.
    ///
    /// Suppressed (no celebration): a single day's streak increment, a
    /// flow-point gain, an insight-spark prompt. These are meaningful in their
    /// own surfaces but must not inflate into a full-screen celebration.
    public static func decision(for event: CelebrationEvent) -> Decision {
        switch event {
        case .loopComplete,
             .tierUp,
             .streakMilestone,
             .badgeEarned,
             .journeyComplete,
             .eventComplete:
            return Decision(shouldCelebrate: true, tier: .milestone, wantsConfetti: true)

        case .flowPointsGained,
             .streakIncrement,
             .insightSpark:
            return .suppressed
        }
    }

    /// Convenience: whether `event` is a real milestone worth celebrating.
    public static func isMilestone(_ event: CelebrationEvent) -> Bool {
        decision(for: event).shouldCelebrate
    }
}
