import Testing
import Foundation
@testable import QuizFeature
import Models
import CoreKit

// COOLDOWN (CL-035): the retry gate and the remaining time come from ONE time
// source, so a screen that reads them at its timeline's date sees the gate open
// at exactly the eligible instant, with no model mutation in between.

/// A clock a test moves by hand.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    func read() -> Date { lock.withLock { current } }
    func set(_ date: Date) { lock.withLock { current = date } }
}

private let cooldownQuestion = QuizQuestion(
    questionId: "q-1",
    prompt: "Prompt",
    choices: [QuizChoice(choiceId: "q-1-a", text: "A"), QuizChoice(choiceId: "q-1-b", text: "B")]
)

private let cooldownSession = QuizClientSession(
    sessionId: nil,
    attemptNumber: 1,
    nextAttemptNumber: 1,
    status: .ready,
    questions: [cooldownQuestion],
    passingScorePercent: 80,
    bookId: "b-test",
    chapterNumber: 1,
    tone: nil
)

private func failedGrade(cooldownSeconds: Int) -> QuizAttemptResult {
    QuizAttemptResult(
        passed: false,
        scorePercent: 0,
        correctCount: 0,
        totalQuestions: 1,
        cooldownSeconds: cooldownSeconds,
        nextEligibleAttemptAt: nil,
        unlockedNextChapter: false,
        questionResults: [
            QuizQuestionResult(questionId: "q-1", selectedChoiceId: "q-1-b", correctChoiceId: "q-1-a", isCorrect: false),
        ]
    )
}

@MainActor
@Suite("Quiz cooldown time source")
struct QuizCooldownTests {

    /// A fixed instant far from the real clock, so an implementation that reads
    /// `Date()` instead of the injected source cannot pass by accident.
    private static let gradedAt = Date(timeIntervalSinceReferenceDate: 100_000)

    @MainActor
    private func failedModel(cooldownSeconds: Int, clock: ManualClock) async -> QuizModel {
        let repository = FakeQuizRepository(
            quiz: QuizResponse(quiz: cooldownSession, progress: BookProgress(
                currentChapterNumber: 1,
                unlockedThroughChapterNumber: 1,
                completedChapters: [],
                bestScoreByChapter: [:],
                preferredVariant: nil,
                progressRev: 1
            )),
            submitResult: failedGrade(cooldownSeconds: cooldownSeconds)
        )
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository, now: clock.read)
        await model.load()
        model.selectAnswer("q-1-b", for: "q-1")
        await model.submit()
        return model
    }

    @Test("the retry gate opens at the eligible instant on the injected clock")
    @MainActor
    func retryGateOpensAtTheEligibleInstantOnTheInjectedClock() async throws {
        let clock = ManualClock(Self.gradedAt)
        let model = await failedModel(cooldownSeconds: 42, clock: clock)
        try #require(model.phase == .result)

        let eligible = Self.gradedAt.addingTimeInterval(42)
        #expect(model.retryEligibleAt == eligible, "anchored to the injected clock plus the server's cooldownSeconds")

        // The timeline-date API: closed one millisecond early, open at the instant.
        #expect(model.canRetry(at: eligible.addingTimeInterval(-0.001)) == false)
        #expect(model.canRetry(at: eligible))
        #expect(model.cooldownRemaining(at: Self.gradedAt.addingTimeInterval(30)) == 12)
        #expect(model.cooldownRemaining(at: eligible) == 0)

        // The clock-read API flips with the clock alone: nothing on the model moved.
        clock.set(eligible.addingTimeInterval(-1))
        #expect(model.canRetry == false)
        #expect(model.cooldownRemaining == 1)
        await model.retry()
        #expect(model.phase == .result, "a retry before the eligible instant is refused")

        clock.set(eligible)
        #expect(model.canRetry)
        #expect(model.cooldownRemaining == 0)
        await model.retry()
        #expect(model.phase == .active, "at the eligible instant the retry reloads the quiz")
    }

    @Test("a fail without a cooldown can be retried at once")
    @MainActor
    func noCooldownMeansRetryNow() async {
        let clock = ManualClock(Self.gradedAt)
        let model = await failedModel(cooldownSeconds: 0, clock: clock)
        #expect(model.retryEligibleAt == nil)
        #expect(model.canRetry(at: Self.gradedAt))
        #expect(model.cooldownRemaining(at: Self.gradedAt) == 0)
    }

    @Test("the timeline ticks each second and one tick lands just past the eligible instant")
    @MainActor
    func timelineTicksPastTheEligibleInstant() async throws {
        let clock = ManualClock(Self.gradedAt)
        let model = await failedModel(cooldownSeconds: 3, clock: clock)
        let eligible = try #require(model.retryEligibleAt)
        let now = Self.gradedAt.addingTimeInterval(0.5)
        let anchor = QuizResultView.cooldownTickAnchor(now: now, eligibleAt: eligible)
        #expect(anchor <= now && now.timeIntervalSince(anchor) < 1, "the timeline starts at its latest tick")
        let ticks = (0...3).map { anchor.addingTimeInterval(Double($0)) }
        // Every tick before the instant shows a closed gate and a countdown
        // that is different each second; the next one is past the instant.
        let shown = ticks.map { CooldownBanner.wholeSeconds(model.cooldownRemaining(at: $0)) }
        #expect(shown == [3, 2, 1, 0])
        #expect(ticks.map { model.canRetry(at: $0) } == [false, false, false, true])
        #expect(ticks[3] > eligible && ticks[3].timeIntervalSince(eligible) <= QuizResultView.cooldownTickLag + 1e-6)
        #expect(QuizResultView.cooldownTickAnchor(now: now, eligibleAt: nil) == now)
        #expect(QuizResultView.cooldownTickAnchor(now: now, eligibleAt: now - 5) == now)
    }

    @Test("the countdown never reads zero while the gate is still closed")
    func countdownRoundsUp() {
        #expect(CooldownBanner.wholeSeconds(0.2) == 1)
        #expect(CooldownBanner.wholeSeconds(59.01) == 60)
        #expect(CooldownBanner.wholeSeconds(0) == 0)
        #expect(CooldownBanner.wholeSeconds(-3) == 0)
    }

    @Test("Try Again speaks 'Try again' once open, and the time left before that")
    func retryLabelFollowsTheGate() {
        let open = String(localized: QuizResultView.retryAccessibilityLabel(canRetry: true, remaining: 0))
        #expect(open == "Try again")
        let closed = String(localized: QuizResultView.retryAccessibilityLabel(canRetry: false, remaining: 61))
        #expect(closed.hasPrefix("Retry available in"))
        #expect(closed != open)
        let later = String(localized: QuizResultView.retryAccessibilityLabel(canRetry: false, remaining: 5))
        #expect(later != closed, "the spoken label changes as the remaining time changes")
    }

    @Test("no doc claims the cooldown is anchored to server time")
    func docsNameTheDeviceClock() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/QuizFeature/Views/QuizResultView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        #expect(!source.contains("not the device clock"))
        #expect(!source.contains("(server time)"))
        #expect(source.contains("device clock"))
        #expect(source.contains("cooldownSeconds"))
    }
}
