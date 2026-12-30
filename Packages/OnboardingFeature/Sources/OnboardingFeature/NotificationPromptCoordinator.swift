import Foundation
import Observation

// MARK: - Pre-prompt decision

/// What the user answered to ChapterFlow's *own* reminder ask.
public enum NotificationPrePromptDecision: String, Sendable, Equatable, Codable {
    /// The pre-prompt has not been answered on this run.
    case unanswered
    /// The user said yes to ChapterFlow. The system dialog may now be spent.
    case accepted
    /// The user said no to ChapterFlow. The system dialog must not be spent.
    case declined
}

// MARK: - NotificationPromptCoordinator

/// Owns the one decision that cannot be taken back: whether to spend iOS's
/// notification-authorization dialog.
///
/// ### Why a coordinator rather than a call site
///
/// `UNUserNotificationCenter.requestAuthorization` is a **one-shot resource**.
/// The first call shows the system alert; every later call on the same install
/// returns the recorded answer silently, with no way to ask again from inside
/// the app. A user who taps "Don't Allow" there has closed the door for the
/// life of the install — Settings is the only way back.
///
/// So the product ask ("keep your streak with a daily reminder?") is put in
/// front of it, at streak setup, where the user has just chosen a goal and a
/// time and the request has an obvious reason. The system dialog is then spent
/// only on a user who has already said yes. That is the whole point of the
/// pre-prompt, and it only holds if one object owns the rule:
///
/// - the dialog is **never** requested without an accepted pre-prompt
///   (``requestSystemAuthorizationIfPermitted()`` returns `nil` instead);
/// - a decline therefore **cannot** reach the system dialog, no matter what the
///   caller does next — this is asserted directly, because "the view does not
///   call it on that branch" is a property of a view that any later edit can
///   quietly change;
/// - the dialog is spent **at most once** per coordinator, so a double tap or a
///   retried completion cannot burn a second (silent, useless) request.
///
/// A decline is not permanent. The user may accept afterwards on the same run —
/// otherwise "Not now" would leave a dead control behind it, which is its own
/// dishonesty. What a decline guarantees is narrower and exactly what the
/// acceptance criterion asks for: *declining did not itself spend the dialog*.
///
/// `@MainActor` because the flow that owns it is; the injected request closure
/// is the only part that leaves the actor. `@Observable` because the last screen
/// draws from this state and stays up when finishing fails.
@MainActor
@Observable
public final class NotificationPromptCoordinator {

    /// The user's answer to ChapterFlow's own ask.
    public private(set) var decision: NotificationPrePromptDecision = .unanswered

    /// How many times the **system** dialog has been requested through this
    /// coordinator. The pre-prompt's whole contract is written against this
    /// number, so it is published rather than inferred.
    public private(set) var systemPromptRequestCount = 0

    /// The verdict iOS returned, or `nil` while the dialog is unspent.
    public private(set) var systemAuthorizationGranted: Bool?

    @ObservationIgnored private let requestSystemAuthorization: @Sendable () async -> Bool

    public init(requestSystemAuthorization: @escaping @Sendable () async -> Bool) {
        self.requestSystemAuthorization = requestSystemAuthorization
    }

    /// `true` when an accepted pre-prompt still owes its system dialog.
    public var owesSystemPrompt: Bool {
        decision == .accepted && systemPromptRequestCount == 0
    }

    /// `true` while the one-shot system dialog has not been spent.
    public var systemPromptRemainsUnspent: Bool {
        systemPromptRequestCount == 0
    }

    /// Records that the user accepted ChapterFlow's ask.
    ///
    /// Recording is deliberately separate from spending: the flow shows one more
    /// screen between the two, and a user who kills the app in between must not
    /// come back to an install whose system dialog was already burned on a
    /// decision they never completed.
    public func accept() {
        decision = .accepted
    }

    /// Records that the user declined ChapterFlow's ask.
    ///
    /// Spends nothing. This is the branch the acceptance criterion is about.
    public func decline() {
        decision = .declined
    }

    /// Spends the system dialog, but only when an accepted pre-prompt has
    /// earned it and it has not been spent already.
    ///
    /// - Returns: the authorization verdict, or `nil` when the dialog was not
    ///   (and must not be) shown. `nil` is not "denied": the caller must keep
    ///   the answer unknown rather than recording a refusal the user never gave.
    public func requestSystemAuthorizationIfPermitted() async -> Bool? {
        guard decision == .accepted, systemPromptRequestCount == 0 else { return nil }
        systemPromptRequestCount += 1
        let granted = await requestSystemAuthorization()
        systemAuthorizationGranted = granted
        return granted
    }
}
