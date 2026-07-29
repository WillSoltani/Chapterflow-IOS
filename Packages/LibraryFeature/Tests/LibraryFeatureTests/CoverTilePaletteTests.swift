import Testing
import SwiftUI
@testable import LibraryFeature

/// Contrast contract for the cover-tile placeholder glyph (WP-SEARCH-01).
///
/// The render guards can only prove a state lays out; they assert
/// `uiImage != nil` and are blind to a glyph that resolves to the same colour
/// as its own tile. These assertions are the ones that can fail on a token
/// substitution, so they are arithmetic rather than visual.
@Suite("Cover tile — placeholder glyph contrast")
struct CoverTilePaletteTests {

    /// WCAG minimum for non-text content is 3:1; the pairing below never drops
    /// under 4.5:1, which is the *text* bar.
    private static let minimumRatio = 4.5

    private static func ratioAgainstGlyph(_ hex: String) -> Double {
        guard let rgb = CoverTilePalette.rgb(forCoverHex: hex) else {
            Issue.record("\(hex) should parse")
            return 0
        }
        let fill = CoverTilePalette.relativeLuminance(rgb)
        let glyph: Double
        switch CoverTilePalette.glyphTreatment(forCoverHex: hex) {
        case .onDarkFill: glyph = 1.0    // white
        case .onLightFill: glyph = 0.0   // black
        case .onNeutralSurface:
            Issue.record("\(hex) is a brand fill, not the neutral surface")
            return 0
        }
        return CoverTilePalette.contrastRatio(fill, glyph)
    }

    @Test(
        "the glyph clears 4.5:1 on every brand cover colour",
        arguments: [
            "#000000", "#FFFFFF", "#808080", "#7F7F7F",
            "#1B4332", "#0A2540", "#F2F2F7", "#FFD166",
            "#E63946", "#457B9D", "#2A9D8F", "#264653",
            "#B76E79", "#111111", "#EEEEEE",
        ]
    )
    func brandFillsKeepTheGlyphLegible(hex: String) {
        let ratio = Self.ratioAgainstGlyph(hex)
        #expect(
            ratio >= Self.minimumRatio,
            "\(hex): placeholder glyph contrast \(ratio) is below \(Self.minimumRatio):1"
        )
    }

    @Test("a dark cover takes the light glyph and a light cover the dark one")
    func treatmentFollowsFillLuminance() {
        #expect(CoverTilePalette.glyphTreatment(forCoverHex: "#0A2540") == .onDarkFill)
        #expect(CoverTilePalette.glyphTreatment(forCoverHex: "#FFD166") == .onLightFill)
        #expect(CoverTilePalette.glyphTreatment(forCoverHex: "#000000") == .onDarkFill)
        #expect(CoverTilePalette.glyphTreatment(forCoverHex: "#FFFFFF") == .onLightFill)
    }

    @Test(
        "a missing or malformed cover colour falls back to the neutral pairing",
        arguments: [nil, "", "#FFF", "FFFFFF", "#GGGGGG", "#12345678"] as [String?]
    )
    func neutralFallback(hex: String?) {
        #expect(CoverTilePalette.rgb(forCoverHex: hex) == nil)
        #expect(CoverTilePalette.glyphTreatment(forCoverHex: hex) == .onNeutralSurface)
    }

    /// The regression this file exists for: the glyph must never be painted with
    /// a *surface* role, which is by definition the colour of the thing behind
    /// it (background-on-background, ~1:1).
    @Test("the neutral pairing uses a content role, never a surface role")
    func neutralGlyphIsAContentRole() {
        let glyph = CoverGlyphTreatment.onNeutralSurface.glyphColor
        #expect(glyph == Color.cfContentSecondary)
        #expect(glyph != Color.cfSurfacePrimary)
        #expect(glyph != Color.cfSurfaceSecondary)
    }

    @Test("relative luminance matches the WCAG reference endpoints")
    func luminanceEndpoints() {
        #expect(CoverTilePalette.relativeLuminance(.init(red: 1, green: 1, blue: 1)) == 1.0)
        #expect(CoverTilePalette.relativeLuminance(.init(red: 0, green: 0, blue: 0)) == 0.0)
        #expect(CoverTilePalette.contrastRatio(1.0, 0.0) == 21.0)
    }
}
