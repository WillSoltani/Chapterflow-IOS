import Testing
import Foundation
@testable import EngagementFeature
import Models

// MARK: - MilestonePolicy tests

/// `MilestonePolicy` is the single, pure decision point for the celebration
/// layer (`DESIGN_LANGUAGE_SPEC.md` §Motion). These tests pin the taxonomy:
/// real milestones celebrate with confetti; everyday reward events are
/// suppressed so they cannot inflate into a full-screen celebration.
@Suite("MilestonePolicy")
struct MilestonePolicyTests {

    private static func badge() -> BadgeItem {
        BadgeItem(badgeId: "b1", name: "First", description: "d", category: "c",
                  isEarned: true, earnedAt: nil, icon: nil)
    }

    @Test("real milestones celebrate with confetti", arguments: [
        CelebrationEvent.loopComplete(chapterTitle: "Ch 1"),
        CelebrationEvent.tierUp(newTier: "analyst", previousTier: "reader"),
        CelebrationEvent.streakMilestone(streak: 7),
        CelebrationEvent.badgeEarned(badge: badge()),
        CelebrationEvent.journeyComplete(title: "Focus"),
        CelebrationEvent.eventComplete(eventTitle: "Winter", badge: nil),
    ])
    func milestonesCelebrate(_ event: CelebrationEvent) {
        let decision = MilestonePolicy.decision(for: event)
        #expect(decision.shouldCelebrate)
        #expect(decision.tier == .milestone)
        #expect(decision.wantsConfetti)
        #expect(MilestonePolicy.isMilestone(event))
    }

    @Test("everyday reward events are suppressed — no inflation", arguments: [
        CelebrationEvent.flowPointsGained(points: 50),
        CelebrationEvent.streakIncrement(newStreak: 5),
        CelebrationEvent.insightSpark(prompt: "Reflect."),
    ])
    func nonMilestonesSuppressed(_ event: CelebrationEvent) {
        let decision = MilestonePolicy.decision(for: event)
        #expect(!decision.shouldCelebrate)
        #expect(decision.tier == .none)
        #expect(!decision.wantsConfetti)
        #expect(!MilestonePolicy.isMilestone(event))
    }

    @Test("streak multiples celebrate but non-multiples do not")
    func streakMultiplesOnly() {
        #expect(MilestonePolicy.isMilestone(.streakMilestone(streak: 30)))
        #expect(!MilestonePolicy.isMilestone(.streakIncrement(newStreak: 6)))
    }

    @Test("suppressed decision has consistent fields")
    func suppressedShape() {
        let decision = MilestonePolicy.decision(for: .flowPointsGained(points: 1))
        #expect(decision == .init(shouldCelebrate: false, tier: .none, wantsConfetti: false))
    }

    @Test("CelebrationEvent.wantsConfetti delegates to the policy")
    func eventConfettiDelegates() {
        #expect(CelebrationEvent.streakMilestone(streak: 7).wantsConfetti)
        #expect(!CelebrationEvent.streakIncrement(newStreak: 7).wantsConfetti)
    }
}
