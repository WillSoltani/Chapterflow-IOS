import SwiftUI
import DesignSystem

/// How a placeholder glyph must be drawn on a book-cover tile.
///
/// A cover tile is filled with one of two very different things, and a single
/// foreground colour cannot serve both:
///
/// - the neutral `surface.secondary` role, which flips with the colour scheme;
/// - a **fixed** brand colour from the book's cover metadata, which does not.
///
/// Painting a surface role onto either one is what makes a glyph vanish: a
/// background role on a background fill is ~1:1. The treatment below is chosen
/// from the fill instead, so the glyph stays legible in Light, in Dark, and over
/// any brand colour (AGENTS §14, sufficient contrast).
enum CoverGlyphTreatment: Equatable {
    /// Neutral tile: use the system content hierarchy, which already tracks the
    /// colour scheme (the same role as the row subtitle beside it).
    case onNeutralSurface
    /// Fixed dark brand fill: pin the glyph light. A scheme-adaptive role would
    /// turn near-black on this fill in Dark Mode.
    case onDarkFill
    /// Fixed light brand fill: pin the glyph dark.
    case onLightFill
}

extension CoverGlyphTreatment {
    /// Foreground colour for the glyph.
    ///
    /// `.white` / `.black` are deliberate literals rather than tokens: the fill
    /// they sit on is a fixed brand colour that does not change with the colour
    /// scheme, so a scheme-adaptive role would be wrong in one of the two.
    var glyphColor: Color {
        switch self {
        case .onNeutralSurface: return .cfContentSecondary
        case .onDarkFill: return .white
        case .onLightFill: return .black
        }
    }
}

/// Fill + glyph pairing for a book-cover tile.
enum CoverTilePalette {

    /// Tile fill for a cover colour, falling back to the neutral surface role
    /// when the book has no (or an unparseable) cover colour.
    static func fill(forCoverHex hex: String?) -> Color {
        guard let rgb = Self.rgb(forCoverHex: hex) else { return .cfSurfaceSecondary }
        return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }

    /// Fill and glyph for one book's tile: the server's cover colour when it is
    /// usable, otherwise the book's own colour (``CFCoverPalette``), whose glyph
    /// is light in both schemes.
    static func tile(forCoverHex hex: String?, bookId: String) -> (fill: Color, glyph: CoverGlyphTreatment) {
        guard let server = CFCoverPalette.usableServerHex(hex) else {
            return (CFCoverPalette.tint(forBook: bookId).color, .onDarkFill)
        }
        return (fill(forCoverHex: server), glyphTreatment(forCoverHex: server))
    }

    /// Glyph treatment that contrasts with ``fill(forCoverHex:)``.
    static func glyphTreatment(forCoverHex hex: String?) -> CoverGlyphTreatment {
        guard let rgb = Self.rgb(forCoverHex: hex) else { return .onNeutralSurface }
        // WCAG: white wins below the crossover luminance, black above it. The
        // worse of the two options is never below 4.5:1 at the crossover.
        return relativeLuminance(rgb) < 0.1791 ? .onDarkFill : .onLightFill
    }

    // MARK: - Colour math (pure, testable)

    /// sRGB components in 0…1.
    struct RGB: Equatable {
        let red: Double
        let green: Double
        let blue: Double
    }

    /// Parses `#RRGGBB` into sRGB components. Returns `nil` for anything else,
    /// including the empty/short/invalid strings the catalog may carry.
    static func rgb(forCoverHex hex: String?) -> RGB? {
        guard let hex, hex.hasPrefix("#"), hex.count == 7,
              let value = UInt64(hex.dropFirst(), radix: 16)
        else { return nil }
        return RGB(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    /// WCAG 2.x relative luminance of an sRGB colour.
    static func relativeLuminance(_ rgb: RGB) -> Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.red)
            + 0.7152 * linear(rgb.green)
            + 0.0722 * linear(rgb.blue)
    }

    /// WCAG contrast ratio between two relative luminances (1…21).
    static func contrastRatio(_ first: Double, _ second: Double) -> Double {
        let lighter = max(first, second)
        let darker = min(first, second)
        return (lighter + 0.05) / (darker + 0.05)
    }
}
