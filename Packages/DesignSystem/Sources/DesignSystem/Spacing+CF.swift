import CoreFoundation

/// ChapterFlow spacing and radius tokens (in points).
///
/// Use these for paddings, margins, gaps, and corner radii. Never use raw
/// numeric literals in layout code — always reference a token so the grid
/// stays consistent.
public extension CGFloat {
    // MARK: Spacing grid (base-4)

    static let cfSpacing2:  CGFloat = 2
    static let cfSpacing4:  CGFloat = 4
    static let cfSpacing8:  CGFloat = 8
    static let cfSpacing12: CGFloat = 12
    static let cfSpacing16: CGFloat = 16
    static let cfSpacing20: CGFloat = 20
    static let cfSpacing24: CGFloat = 24
    static let cfSpacing32: CGFloat = 32
    static let cfSpacing40: CGFloat = 40
    static let cfSpacing48: CGFloat = 48
    static let cfSpacing64: CGFloat = 64

    // MARK: Corner radii
    //
    // This numeric-named scale predates the ratified role-based radius scale
    // (``CFCornerRadius``, Layout+CF.swift) and conflicts with it: the spec's
    // corner-radius scale is exactly `4/8/12/16` + `.capsule`, "nothing else"
    // (DESIGN_LANGUAGE_SPEC §Materials, elevation, radius) — `cfRadius20`/
    // `cfRadius24` fall outside that scale outright, and even the matching
    // values (4/8/12/16) duplicate a competing, non-semantic naming surface.
    // Unlike `CGFloat.cfSpacing*` (explicitly kept as a compatible spelling by
    // the `Space` enum's doc comment), nothing keeps this scale — deprecated
    // in place (zero behavior change) in favor of `CFCornerRadius`.

    @available(*, deprecated, message: "Use CFCornerRadius.badge — conflicts with the ratified corner-radius scale (DESIGN_LANGUAGE_SPEC §Materials, elevation, radius).")
    static let cfRadius4:  CGFloat = 4
    @available(*, deprecated, message: "Use CFCornerRadius.cover — conflicts with the ratified corner-radius scale (DESIGN_LANGUAGE_SPEC §Materials, elevation, radius).")
    static let cfRadius8:  CGFloat = 8
    @available(*, deprecated, message: "Use CFCornerRadius.control — conflicts with the ratified corner-radius scale (DESIGN_LANGUAGE_SPEC §Materials, elevation, radius).")
    static let cfRadius12: CGFloat = 12
    @available(*, deprecated, message: "Use CFCornerRadius.card — conflicts with the ratified corner-radius scale (DESIGN_LANGUAGE_SPEC §Materials, elevation, radius).")
    static let cfRadius16: CGFloat = 16
    @available(*, deprecated, message: "20pt is outside the ratified corner-radius scale (DESIGN_LANGUAGE_SPEC says exactly 4/8/12/16 + .capsule, \"nothing else\") — reassess this call site against CFCornerRadius.card (16) or a capsule shape.")
    static let cfRadius20: CGFloat = 20
    @available(*, deprecated, message: "24pt is outside the ratified corner-radius scale (DESIGN_LANGUAGE_SPEC says exactly 4/8/12/16 + .capsule, \"nothing else\") — reassess this call site against CFCornerRadius.card (16) or a capsule shape.")
    static let cfRadius24: CGFloat = 24

    // MARK: Icon sizes

    static let cfIconSmall:  CGFloat = 20
    static let cfIconMedium: CGFloat = 28
    static let cfIconLarge:  CGFloat = 44
}
