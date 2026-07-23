import Testing
import Foundation
@testable import EngagementFeature
import Models

// MARK: - CelebrationPresenter tests

@Suite("CelebrationPresenter")
@MainActor
struct CelebrationPresenterTests {

    @Test("starts idle — no current event, not presenting")
    func initialState() {
        let sut = CelebrationPresenter()
        #expect(sut.currentEvent == nil)
        #expect(!sut.isPresenting)
    }

    // RED PROOF (WP-ENGAGE-01, DESIGN_LANGUAGE_SPEC §Motion): a non-milestone
    // event (a daily streak increment) must NOT trigger a full-screen
    // celebration — "celebration inflation is a defect". Fails before the
    // MilestonePolicy gate is added to the presenter.
    @Test("non-milestone event does not trigger a celebration (no inflation)")
    func nonMilestoneEventDoesNotCelebrate() {
        let sut = CelebrationPresenter()
        sut.enqueue(.streakIncrement(newStreak: 3))
        sut.present()
        #expect(sut.currentEvent == nil)
        #expect(!sut.isPresenting)
    }

    @Test("flow-points gain is not a celebration milestone")
    func flowPointsGainDoesNotCelebrate() {
        let sut = CelebrationPresenter()
        sut.enqueue(.flowPointsGained(points: 50))
        sut.present()
        #expect(sut.currentEvent == nil)
    }

    @Test("a real milestone still celebrates")
    func realMilestoneCelebrates() {
        let sut = CelebrationPresenter()
        sut.enqueue(.streakMilestone(streak: 7))
        sut.present()
        #expect(sut.currentEvent == .streakMilestone(streak: 7))
        #expect(sut.isPresenting)
    }

    @Test("a mixed sequence drops non-milestones and keeps milestones in order")
    func mixedSequenceDropsNonMilestones() {
        let sut = CelebrationPresenter()
        sut.enqueue([
            .streakMilestone(streak: 7),
            .flowPointsGained(points: 10),
            .journeyComplete(title: "Focus"),
            .streakIncrement(newStreak: 8),
        ])
        sut.present()
        #expect(sut.currentEvent == .streakMilestone(streak: 7))
        sut.advance()
        #expect(sut.currentEvent == .journeyComplete(title: "Focus"))
        sut.advance()
        #expect(sut.currentEvent == nil)
    }

    @Test("enqueue then present shows first event")
    func enqueueThenPresent() {
        let sut = CelebrationPresenter()
        sut.enqueue(.streakMilestone(streak: 7))
        sut.present()
        #expect(sut.currentEvent == .streakMilestone(streak: 7))
        #expect(sut.isPresenting)
    }

    @Test("present on already-presenting is a no-op — does not skip current event")
    func presentWhilePresenting() {
        let sut = CelebrationPresenter()
        sut.enqueue(.streakMilestone(streak: 7))
        sut.enqueue(.journeyComplete(title: "Focus"))
        sut.present()
        // call present again — must NOT advance
        sut.present()
        #expect(sut.currentEvent == .streakMilestone(streak: 7))
    }

    @Test("advance moves to the next queued event")
    func advanceMovesToNextEvent() {
        let sut = CelebrationPresenter()
        sut.enqueue(.loopComplete(chapterTitle: "Ch 1"))
        sut.enqueue(.tierUp(newTier: "analyst", previousTier: "reader"))
        sut.present()

        sut.advance()
        #expect(sut.currentEvent == .tierUp(newTier: "analyst", previousTier: "reader"))
    }

    @Test("advance on last event clears presenter")
    func advanceOnLastEventClearsPresenter() {
        let sut = CelebrationPresenter()
        sut.enqueue(.streakMilestone(streak: 7))
        sut.present()

        sut.advance()
        #expect(sut.currentEvent == nil)
        #expect(!sut.isPresenting)
    }

    @Test("dismissAll clears queue and current event immediately")
    func dismissAll() {
        let sut = CelebrationPresenter()
        sut.enqueue(.tierUp(newTier: "Luminary", previousTier: "Analyst"))
        sut.enqueue(.badgeEarned(badge: BadgeItem(
            badgeId: "b1", name: "First Badge",
            description: "desc", category: "x",
            isEarned: true, earnedAt: nil, icon: nil
        )))
        sut.present()

        sut.dismissAll()
        #expect(sut.currentEvent == nil)
        #expect(!sut.isPresenting)
    }

    @Test("enqueue array convenience keeps milestones in order")
    func enqueueArray() {
        let sut = CelebrationPresenter()
        let events: [CelebrationEvent] = [
            .loopComplete(chapterTitle: "X"),
            .streakMilestone(streak: 14),
            .badgeEarned(badge: BadgeItem(badgeId: "b", name: "B", description: "d",
                                          category: "c", isEarned: true, earnedAt: nil, icon: nil)),
        ]
        sut.enqueue(events)
        sut.present()

        #expect(sut.currentEvent == .loopComplete(chapterTitle: "X"))
        sut.advance()
        #expect(sut.currentEvent == .streakMilestone(streak: 14))
        sut.advance()
        #expect(sut.currentEvent == .badgeEarned(badge: BadgeItem(badgeId: "b", name: "B",
                    description: "d", category: "c", isEarned: true, earnedAt: nil, icon: nil)))
        sut.advance()
        #expect(sut.currentEvent == nil)
    }

    @Test("enqueueing while presenting appends to the running sequence")
    func enqueueWhilePresenting() {
        let sut = CelebrationPresenter()
        sut.enqueue(.loopComplete(chapterTitle: "Chapter A"))
        sut.present()

        // Append a second milestone while already presenting the first
        sut.enqueue(.journeyComplete(title: "Deep Work"))
        sut.advance()
        #expect(sut.currentEvent == .journeyComplete(title: "Deep Work"))
    }

    @Test("present on empty queue is a no-op")
    func presentEmptyQueue() {
        let sut = CelebrationPresenter()
        sut.present()
        #expect(sut.currentEvent == nil)
        #expect(!sut.isPresenting)
    }

    @Test("present then advance past the last event returns to idle")
    func autoAdvanceFires() async throws {
        let sut = CelebrationPresenter()
        // Verify the full present → advance → idle path without racing a timer:
        // advancing past the last (milestone) event leaves the presenter idle.
        sut.enqueue(.streakMilestone(streak: 30))
        sut.present()
        #expect(sut.isPresenting)
        sut.advance() // simulate auto-advance completing
        #expect(!sut.isPresenting)
    }

    @Test("celebrationTick advances on each new milestone but not on dismissal")
    func celebrationTickTracksPresentations() {
        let sut = CelebrationPresenter()
        #expect(sut.celebrationTick == 0)
        sut.enqueue(.streakMilestone(streak: 7))
        sut.enqueue(.tierUp(newTier: "analyst", previousTier: "reader"))
        sut.present()
        #expect(sut.celebrationTick == 1)
        sut.advance()
        #expect(sut.celebrationTick == 2)
        sut.advance() // queue drains → idle; tick must NOT move on dismissal
        #expect(sut.currentEvent == nil)
        #expect(sut.celebrationTick == 2)
    }
}

// MARK: - CelebrationEvent helpers tests

@Suite("CelebrationEvent helpers")
struct CelebrationEventHelpersTests {

    @Test("loopComplete headline uses chapter title")
    func loopCompleteHeadline() {
        let event = CelebrationEvent.loopComplete(chapterTitle: "Atomic Habits")
        #expect(event.headline == "\u{201C}Atomic Habits\u{201D} complete")
    }

    @Test("flowPointsGained headline includes point count")
    func flowPointsHeadline() {
        let event = CelebrationEvent.flowPointsGained(points: 150)
        #expect(event.headline == "+150 Flow Points")
    }

    @Test("streakMilestone wants confetti")
    func streakMilestoneWantsConfetti() {
        #expect(CelebrationEvent.streakMilestone(streak: 30).wantsConfetti)
    }

    @Test("flowPointsGained does not want confetti")
    func flowPointsNoConfetti() {
        #expect(!CelebrationEvent.flowPointsGained(points: 10).wantsConfetti)
    }

    @Test("insightSpark subheadline echoes the prompt")
    func insightSparkSubheadline() {
        let prompt = "How does deliberate practice apply to learning piano?"
        let event = CelebrationEvent.insightSpark(prompt: prompt)
        #expect(event.subheadline == prompt)
    }

    @Test("tierUp headline capitalises tier name")
    func tierUpHeadline() {
        let event = CelebrationEvent.tierUp(newTier: "luminary", previousTier: "analyst")
        #expect(event.headline == "Reached Luminary")
    }

    @Test("tierUp subheadline references previous tier when present")
    func tierUpSubheadlineWithPrev() {
        let event = CelebrationEvent.tierUp(newTier: "luminary", previousTier: "analyst")
        #expect(event.subheadline == "You've gone beyond Analyst.")
    }

    @Test("tierUp subheadline uses fallback when previous tier is nil")
    func tierUpSubheadlineNoPrev() {
        let event = CelebrationEvent.tierUp(newTier: "reader", previousTier: nil)
        #expect(event.subheadline == "A new level of mastery unlocked.")
    }

    @Test("all events have a non-empty systemImage")
    func allEventsHaveSystemImage() {
        let events: [CelebrationEvent] = [
            .loopComplete(chapterTitle: "X"),
            .flowPointsGained(points: 10),
            .streakIncrement(newStreak: 5),
            .streakMilestone(streak: 7),
            .tierUp(newTier: "Analyst", previousTier: nil),
            .badgeEarned(badge: BadgeItem(badgeId: "x", name: "X", description: "d", category: "c",
                                   isEarned: true, earnedAt: nil, icon: nil)),
            .insightSpark(prompt: "Think."),
        ]
        for event in events {
            #expect(!event.systemImage.isEmpty, "systemImage must not be empty for \(event)")
        }
    }

    @Test("all events have a positive autoAdvanceDuration")
    func allEventsHavePositiveDuration() {
        let events: [CelebrationEvent] = [
            .loopComplete(chapterTitle: "X"),
            .flowPointsGained(points: 10),
            .streakIncrement(newStreak: 5),
            .streakMilestone(streak: 7),
            .tierUp(newTier: "Analyst", previousTier: nil),
            .badgeEarned(badge: BadgeItem(badgeId: "x", name: "X", description: "d", category: "c",
                                   isEarned: true, earnedAt: nil, icon: nil)),
            .insightSpark(prompt: "Think."),
        ]
        for event in events {
            #expect(event.autoAdvanceDuration > 0, "duration must be > 0 for \(event)")
        }
    }
}
