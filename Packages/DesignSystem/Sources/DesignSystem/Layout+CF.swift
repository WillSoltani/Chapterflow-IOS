import SwiftUI

/// Canonical spacing scale (DESIGN_LANGUAGE_SPEC §Spacing & layout).
///
/// 4pt base grid; components snap to 8pt. The eight inset values
/// `4, 8, 12, 16, 20, 24, 32, 48` are the only spacing constants UI code may
/// use. Named `xxs…xxxl`; the spec shorthand "Space.xxs..Space.xxl" refers to
/// this full ramp (48 is the top step).
///
/// These map onto the pre-existing `CGFloat.cfSpacing*` tokens so both spellings
/// resolve to the same points; new code should prefer `Space`.
public enum Space {
    public static let xxs: CGFloat = 4
    public static let xs: CGFloat = 8
    public static let sm: CGFloat = 12
    public static let md: CGFloat = 16
    public static let lg: CGFloat = 20
    public static let xl: CGFloat = 24
    public static let xxl: CGFloat = 32
    public static let xxxl: CGFloat = 48

    /// The ordered canonical scale, for validation and iteration.
    public static let scale: [CGFloat] = [xxs, xs, sm, md, lg, xl, xxl, xxxl]
}

/// Corner-radius scale (DESIGN_LANGUAGE_SPEC §Materials, elevation, radius).
///
/// Exactly `4` (badges), `8` (covers/thumbnails), `12` (buttons/inputs),
/// `16` (cards/sheet tops), plus `.capsule` (chips/pills). Nothing else.
/// Capsule is a shape, not a fixed radius: use ``capsuleShape`` or
/// `Capsule()` when clipping; ``capsule`` returns `.infinity` as a sentinel.
public enum CFCornerRadius {
    public static let badge: CGFloat = 4
    public static let cover: CGFloat = 8
    public static let control: CGFloat = 12
    public static let card: CGFloat = 16

    /// Sentinel for the capsule role — resolve to a `Capsule` shape, not a
    /// numeric radius.
    public static let capsule: CGFloat = .infinity

    /// The fixed (non-capsule) radii, for validation.
    public static let fixedScale: [CGFloat] = [badge, cover, control, card]

    /// The capsule role as a concrete shape.
    public static var capsuleShape: Capsule { Capsule() }
}

/// The single sanctioned drop shadow (DESIGN_LANGUAGE_SPEC §Materials).
///
/// `shadow.card = black 8% radius 8 y 2`, for floating elements on scroll
/// surfaces only. Elevation is otherwise expressed with system materials +
/// hairlines, never shadow stacks. There is exactly one shadow token.
public struct CFShadow: Equatable, Sendable {
    public let opacity: Double
    public let radius: CGFloat
    public let x: CGFloat
    public let y: CGFloat

    public init(opacity: Double, radius: CGFloat, x: CGFloat, y: CGFloat) {
        self.opacity = opacity
        self.radius = radius
        self.x = x
        self.y = y
    }

    /// The only shadow token: black 8%, blur radius 8, offset y 2.
    public static let card = CFShadow(opacity: 0.08, radius: 8, x: 0, y: 2)

    /// The shadow tint (black at ``opacity``).
    public var color: Color { .black.opacity(opacity) }
}

public extension View {
    /// Applies the single `shadow.card` token for floating scroll-surface cards.
    func cfCardShadow(_ shadow: CFShadow = .card) -> some View {
        self.shadow(color: shadow.color, radius: shadow.radius, x: shadow.x, y: shadow.y)
    }
}
