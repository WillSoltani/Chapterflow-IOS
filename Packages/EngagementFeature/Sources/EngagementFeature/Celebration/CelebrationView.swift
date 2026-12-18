import SwiftUI
import DesignSystem

// MARK: - CelebrationView

/// A full-screen overlay that presents the current event in the sequence.
///
/// Mount this once at the top of the view hierarchy and pass a shared
/// ``CelebrationPresenter``. The view observes the presenter and shows/hides
/// itself automatically.
///
/// ```swift
/// ContentView()
///     .overlay {
///         CelebrationView(presenter: sharedPresenter)
///     }
/// ```
public struct CelebrationView: View {

    let presenter: CelebrationPresenter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(presenter: CelebrationPresenter) {
        self.presenter = presenter
    }

    public var body: some View {
        // The overlay root stays mounted so the DesignSystem milestone haptic
        // (driven by `presenter.celebrationTick`) fires on the *first*
        // celebration too — `sensoryFeedback` only plays on a trigger change,
        // not on appear.
        ZStack {
            if let event = presenter.currentEvent {
                ZStack {
                    // Dimmed backdrop — tap to advance.
                    Color.black
                        .opacity(0.45)
                        .ignoresSafeArea()
                        .accessibilityHidden(true)
                        .onTapGesture { presenter.advance() }

                    // Confetti — gated to real milestones via MilestonePolicy and
                    // suppressed entirely when Reduce Motion is on (spec §Motion:
                    // Reduce Motion fallback is a cross-fade, no confetti).
                    if !reduceMotion && MilestonePolicy.decision(for: event).wantsConfetti {
                        CFConfetti(isActive: true)
                    }

                    // Card — always centred.
                    CelebrationCardView(event: event)
                        .padding(.horizontal, .cfSpacing24)
                        .onTapGesture { presenter.advance() }
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.92)),
                                    removal:   .opacity.combined(with: .scale(scale: 1.04))
                                )
                        )
                        .id(event.headline) // force re-render on each new event
                }
                .animation(
                    reduceMotion
                        ? .easeInOut(duration: 0.2)
                        : .spring(response: 0.4, dampingFraction: 0.8),
                    value: event.headline
                )
                .accessibilityAddTraits(.isModal)
            }
        }
        // Everything the presenter shows is a real milestone (gated by
        // MilestonePolicy at enqueue), so the semantic haptic is always
        // `.milestone` — `.success` then a light impact at +120ms, per the
        // single DesignSystem Haptics map. Feature code no longer touches
        // `UIImpactFeedbackGenerator` directly.
        .cfHaptic(.milestone, trigger: presenter.celebrationTick)
    }
}

// MARK: - View modifier convenience

public extension View {
    /// Overlays a ``CelebrationView`` driven by the given presenter.
    ///
    /// Call this once near the root of the feature's view hierarchy so the
    /// overlay spans the full screen.
    func celebrationOverlay(_ presenter: CelebrationPresenter) -> some View {
        overlay { CelebrationView(presenter: presenter) }
    }
}
