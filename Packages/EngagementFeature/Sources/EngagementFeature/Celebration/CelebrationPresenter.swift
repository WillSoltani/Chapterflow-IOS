import DesignSystem
import Foundation
import Observation

// MARK: - CelebrationPresenter

/// The single source of truth for the reward/celebration layer.
///
/// Features enqueue events via ``enqueue(_:)``. The presenter serialises them
/// into one non-overlapping sequence shown through ``CelebrationView``.
///
/// ### Usage
/// ```swift
/// // At the call-site (e.g. after a quiz pass + server refresh):
/// presenter.enqueue(.loopComplete(chapterTitle: "Chapter 3"))
/// presenter.enqueue(.flowPointsGained(points: 50))
/// presenter.enqueue(.streakIncrement(newStreak: 5))
/// presenter.present()
/// ```
@MainActor
@Observable
public final class CelebrationPresenter {

    // MARK: Public state

    /// The event currently being shown, or `nil` when the sequence is idle.
    public private(set) var currentEvent: CelebrationEvent?

    /// `true` while a celebration sequence is actively running.
    public var isPresenting: Bool { currentEvent != nil }

    /// Monotonic counter incremented each time a *new* event is presented.
    ///
    /// This is the trigger for the milestone haptic in ``CelebrationView`` via
    /// the DesignSystem `Haptics.milestone` map (`.cfHaptic`). It changes only
    /// on presentation — never on dismissal — so tearing a celebration down can
    /// never fire a stray haptic.
    public private(set) var celebrationTick = 0

    // MARK: Private state

    private var queue: [CelebrationEvent] = []
    private var autoAdvanceTask: Task<Void, Never>?
    /// Speaks each celebration as it becomes current (CL-059).
    private let announcer: CFAnnouncer

    // MARK: Init

    public init(announcer: CFAnnouncer = .system) {
        self.announcer = announcer
    }

    // MARK: - Public API

    /// Add an event to the pending queue.
    ///
    /// Every event is gated through ``MilestonePolicy`` — the single decision
    /// point for the celebration layer. Non-milestone events (a daily streak
    /// increment, a flow-point gain, an insight-spark prompt) are dropped here
    /// so they can never inflate into a full-screen celebration
    /// (`DESIGN_LANGUAGE_SPEC.md` §Motion: "celebration inflation is a defect").
    ///
    /// Milestones are played in the order they are enqueued. Calling this while
    /// a sequence is already running simply appends to the tail.
    public func enqueue(_ event: CelebrationEvent) {
        guard MilestonePolicy.isMilestone(event) else { return }
        queue.append(event)
    }

    /// Enqueue multiple events at once. Non-milestone events are dropped; the
    /// surviving milestones keep their relative order.
    public func enqueue(_ events: [CelebrationEvent]) {
        queue.append(contentsOf: events.filter(MilestonePolicy.isMilestone))
    }

    /// Start presenting the queued events. If already presenting, this is a no-op
    /// (the queue will drain naturally). Call this after enqueuing all events for
    /// a single action so the sequence begins atomically.
    public func present() {
        guard currentEvent == nil else { return }
        advance()
    }

    /// Skip the current event and move to the next one immediately.
    public func advance() {
        cancelAutoAdvance()
        if queue.isEmpty {
            currentEvent = nil
        } else {
            let event = queue.removeFirst()
            currentEvent = event
            celebrationTick &+= 1
            let label = [event.headline, event.subheadline, "Tap anywhere to continue"]
                .compactMap { $0 }
                .joined(separator: ". ")
            scheduleAutoAdvance(after: event.autoAdvanceDuration)
            announcer.announce(label)
        }
    }

    /// Dismiss the whole sequence immediately, discarding any remaining events.
    public func dismissAll() {
        cancelAutoAdvance()
        queue.removeAll()
        currentEvent = nil
    }

    // MARK: - Private helpers

    private func scheduleAutoAdvance(after seconds: TimeInterval) {
        autoAdvanceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.advance()
        }
    }

    private func cancelAutoAdvance() {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
    }
}
