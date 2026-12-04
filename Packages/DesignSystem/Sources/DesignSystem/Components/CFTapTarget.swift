import SwiftUI

// MARK: - Tap target (CL-133)

/// The minimum hit region of a control a finger has to land on: 44×44 pt
/// (AGENTS §14, Apple HIG).
public let cfMinimumTapTarget: CGFloat = 44

/// The hit regions laid out by ``SwiftUI/View/cfTapTarget()`` in a view tree,
/// in layout order.
///
/// Published so a package test can measure the region a control was actually
/// given by the renderer — not the modifier's arguments — through the
/// production composition of the screen it is on.
public struct CFTapTargetRegionsKey: PreferenceKey {
    public static let defaultValue: [CGSize] = []

    public static func reduce(value: inout [CGSize], nextValue: () -> [CGSize]) {
        value.append(contentsOf: nextValue())
    }
}

private struct CFTapTargetModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(minWidth: cfMinimumTapTarget, minHeight: cfMinimumTapTarget)
            .contentShape(Rectangle())
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: CFTapTargetRegionsKey.self, value: [geometry.size])
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

public extension View {
    /// Gives this control a hit region of at least 44×44 pt.
    ///
    /// The glyph and the text keep their size: only the frame they are laid
    /// out in, and the shape that receives the tap, grow to the minimum.
    /// Apply it to the control's label, inside the `Button`: a plain button
    /// is exactly as large as its label, so that is what grows the frame a
    /// finger and VoiceOver meet. A frame around the `Button` would leave the
    /// button itself, and its accessibility frame, at the glyph's size.
    func cfTapTarget() -> some View {
        modifier(CFTapTargetModifier())
    }
}
