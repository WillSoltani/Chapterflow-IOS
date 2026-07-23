import SwiftUI

/// Motion tokens (DESIGN_LANGUAGE_SPEC §Motion).
///
/// Motion explains hierarchy and causality; it is never idle decoration.
/// Feature code uses only these three curves — no custom springs.
///
/// Reduce Motion: every named transition must collapse to a cross-fade. Use
/// ``resolved(_:reduceMotion:)`` to pick the animation — under Reduce Motion it
/// returns ``quick`` (easeOut 0.2), which is the accepted cross-fade curve.
public enum Motion {
    /// Interactive transitions (cover→detail, quiz reveal). `spring 0.35 / 0.15`.
    public static let standard = Animation.spring(duration: 0.35, bounce: 0.15)

    /// State / opacity changes and the Reduce Motion fallback. `easeOut 0.2`.
    public static let quick = Animation.easeOut(duration: 0.2)

    /// Celebratory moments (streak, book completion). `spring 0.5 / 0.3`.
    public static let celebrate = Animation.spring(duration: 0.5, bounce: 0.3)

    /// Resolves the animation for the current Reduce Motion setting: the given
    /// curve normally, collapsing to ``quick`` (easeOut 0.2) when Reduce Motion
    /// is on.
    public static func resolved(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? quick : animation
    }
}

public extension View {
    /// Applies a motion token, honoring Reduce Motion (collapses to a cross-fade
    /// curve). Pass the environment's `accessibilityReduceMotion` value.
    func cfAnimation<V: Equatable>(
        _ animation: Animation,
        value: V,
        reduceMotion: Bool
    ) -> some View {
        self.animation(Motion.resolved(animation, reduceMotion: reduceMotion), value: value)
    }
}
