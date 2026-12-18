import DesignSystem
import Testing
@testable import EngagementFeature

// CL-059, target C: each celebration the presenter makes current is announced
// once, with the card's own spoken label, when it becomes current. The
// auto-advance timing and `MilestonePolicy` are unchanged: a suppressed event
// is never shown, so it is never announced.

@MainActor
private final class CelebrationSpy {
    var posted: [CFAnnouncement] = []
    var announcer: CFAnnouncer { CFAnnouncer { [weak self] in self?.posted.append($0) } }
}

/// `CelebrationCardView.accessibilityLabel`, as the card builds it.
private func cardLabel(_ event: CelebrationEvent) -> String {
    var parts = [event.headline]
    if let sub = event.subheadline { parts.append(sub) }
    parts.append("Tap anywhere to continue")
    return parts.joined(separator: ". ")
}

@MainActor
@Suite("CL-059 — celebrations are announced once each")
struct CelebrationAnnouncementTests {

    @Test("two milestones give exactly two announcements, each with its card's label, as each becomes current")
    func eachCelebrationIsAnnouncedOnce() {
        let spy = CelebrationSpy()
        let presenter = CelebrationPresenter(announcer: spy.announcer)
        let first = CelebrationEvent.loopComplete(chapterTitle: "The Compound Effect")
        let second = CelebrationEvent.journeyComplete(title: "Habits That Stick")

        presenter.enqueue([first, .flowPointsGained(points: 50), second])
        #expect(spy.posted.isEmpty, "nothing is current before present()")

        presenter.present()
        #expect(presenter.currentEvent == first)
        #expect(spy.posted == [CFAnnouncement(cardLabel(first))])

        presenter.present()
        #expect(spy.posted.count == 1, "present() while presenting is a no-op and must not announce again")

        presenter.advance()
        #expect(presenter.currentEvent == second)
        #expect(spy.posted == [CFAnnouncement(cardLabel(first)), CFAnnouncement(cardLabel(second))])

        presenter.advance()
        #expect(presenter.currentEvent == nil)
        #expect(spy.posted.count == 2, "ending the sequence announces nothing")
        presenter.dismissAll()
        #expect(spy.posted.count == 2)
    }

    @Test("a suppressed (non-milestone) event is never shown, so never announced")
    func aSuppressedEventIsNotAnnounced() {
        let spy = CelebrationSpy()
        let presenter = CelebrationPresenter(announcer: spy.announcer)
        presenter.enqueue(.streakIncrement(newStreak: 5))
        presenter.enqueue(.flowPointsGained(points: 10))
        presenter.present()
        #expect(presenter.currentEvent == nil)
        #expect(spy.posted.isEmpty)
    }
}
