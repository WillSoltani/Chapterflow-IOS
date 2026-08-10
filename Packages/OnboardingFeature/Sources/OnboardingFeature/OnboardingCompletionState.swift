import CoreKit
import DesignSystem

// MARK: - OnboardingCompletionState

/// What the flow is currently able to claim about finishing onboarding.
///
/// The states are deliberately distinct so the UI can never show a success
/// signal for a write the server has not acknowledged:
///
/// - ``idle`` — nothing in flight; nothing claimed.
/// - ``saving`` — the completion write is in flight. Repeated taps are ignored.
/// - ``queued`` — the user's answers are durably stored on this device and the
///   completion write is waiting for the network. Presented as *queued*, never
///   as *saved to your account*.
/// - ``failed`` — the write failed and the user is offered a retry. The flow
///   stays visible; nothing is granted.
public enum OnboardingCompletionState: Sendable, Equatable {
    case idle
    case saving
    case queued
    case failed(UserFacingError)

    /// `true` while a completion write is in flight.
    public var isSaving: Bool { self == .saving }

    /// The error to render, when the last completion attempt failed.
    public var failure: UserFacingError? {
        if case .failed(let error) = self { return error }
        return nil
    }

    /// The designed inline state for this value, or `nil` when there is nothing
    /// to say. Copy comes from the reviewed ``UserFacingError`` vocabulary and
    /// the fixed queued string — never from raw transport text.
    public var inlineState: CFInlineState? {
        switch self {
        case .idle, .saving:
            return nil
        case .queued:
            // The copy names the mechanism that actually exists: the replay runs
            // when ChapterFlow is in the foreground and the network path comes
            // back, and on every launch. It does not promise a background send.
            return CFInlineState(
                kind: .offline,
                title: "Setup Saved on This Device",
                message: "Your answers are stored here. ChapterFlow finishes "
                    + "setting up your account the next time you open it with a "
                    + "connection."
            )
        case .failed(let error):
            return CFInlineState(
                kind: error.category == .connection ? .offline : .error,
                title: error.title,
                message: error.message
            )
        }
    }
}
