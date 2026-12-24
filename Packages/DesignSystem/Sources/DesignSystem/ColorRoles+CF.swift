import SwiftUI

/// Semantic color roles (DESIGN_LANGUAGE_SPEC §Color roles).
///
/// Roles are stable; the resolved values are `[owner-tunable]`. Everything maps
/// onto system colors so both schemes are *designed, not inverted*: system
/// labels already avoid pure-black-on-white, and system backgrounds lighten
/// elevated surfaces in Dark Mode. These alias the pre-existing `cfLabel` /
/// `cfBackground` tokens so both spellings resolve identically.
///
/// Dark-mode rules the resolved values honor:
/// - Surfaces that float over content are **materials** (``CFMaterial/elevated``),
///   not opaque grays — the blur lightens correctly in Dark Mode automatically.
///   A card on a flat page (``CFCard``) has nothing to blur and is opaque.
/// - Artwork/edges get a 1pt hairline via `cfSeparator` to hold their bounds
///   (applied at the call site; documented here as the governing rule).
/// - The accent desaturates one step in Dark Mode, resolved by the dynamic
///   `cfAccent` provider in `Color+CF` (a lighter, one-step-desaturated blue),
///   so it clears 4.5:1 against `systemBackground` in both schemes.
public extension Color {
    // MARK: Surfaces

    /// Base screen background (`surface.primary`).
    static var cfSurfacePrimary: Color { cfBackground }
    /// Grouped / inset cell background (`surface.secondary`).
    static var cfSurfaceSecondary: Color { cfSecondaryBackground }
    // `surface.elevated` is a material, not a Color — see `CFMaterial.elevated`.

    // MARK: Content (system label hierarchy)

    /// Primary text (`content.primary`) — system label, never pure black.
    static var cfContentPrimary: Color { cfLabel }
    /// Secondary text (`content.secondary`).
    static var cfContentSecondary: Color { cfSecondaryLabel }
    /// Tertiary text (`content.tertiary`).
    static var cfContentTertiary: Color { cfTertiaryLabel }

    // MARK: State (semantic only — never decoration)

    /// Success state (`state.success`) — system green.
    static var cfStateSuccess: Color {
#if canImport(UIKit)
        Color(.systemGreen)
#else
        .green
#endif
    }

    /// Warning state (`state.warning`) — system orange.
    static var cfStateWarning: Color {
#if canImport(UIKit)
        Color(.systemOrange)
#else
        .orange
#endif
    }

    /// Danger state (`state.danger`) — system red.
    static var cfStateDanger: Color {
#if canImport(UIKit)
        Color(.systemRed)
#else
        .red
#endif
    }
}

/// Elevated-surface material (`surface.elevated`).
///
/// For surfaces with content behind them, such as bars and overlays: system
/// materials, not opaque grays, so Dark Mode elevation reads correctly. Reduce
/// Transparency callers fall back to `cfSurfaceSecondary`. A card on a flat page
/// is a ``CFCard``, which is opaque.
public enum CFMaterial {
    /// `surface.elevated` — the standard elevated material.
    public static var elevated: Material { .regularMaterial }
}
