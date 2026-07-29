import Testing
import SwiftUI
@testable import LibraryFeature

/// Contrast contract for the cover-tile placeholder glyph (WP-SEARCH-01).
///
/// The render guards can only prove a state lays out; they assert
/// `uiImage != nil` and are blind to a glyph that resolves to the same colour
/// as its own tile. These assertions are the ones that can fail on a token
/// substitution, so they are arithmetic rather than visual — and the
/// arithmetic reads ``CoverGlyphTreatment/glyphColor`` itself, so re-pointing a
/// fixed-fill treatment at a scheme-adaptive role fails here (it did not when
/// the luminances were keyed off the enum case).
@Suite("Cover tile — placeholder glyph contrast")
struct CoverTilePaletteTests {

    /// WCAG minimum for non-text content is 3:1; the pairing below never drops
    /// under 4.5:1, which is the *text* bar.
    private static let minimumRatio = 4.5

    /// Relative luminance of the treatment's **actual** ``glyphColor``.
    ///
    /// Reading the property instead of switching on the enum case is the whole
    /// point of this file. The regression class it guards is a *token
    /// substitution*: the case stays `.onDarkFill`, only the colour behind it
    /// changes. A luminance keyed off the case would keep reporting 1.0 for a
    /// glyph that had been re-pointed at a scheme-adaptive content role, and
    /// the contrast assertions below would pass over the exact bug.
    ///
    /// Only the two scheme-independent literals have a luminance at all: a
    /// dynamic role resolves differently per colour scheme, so on a *fixed*
    /// brand fill it has no single contrast value and cannot be certified.
    /// Anything else therefore returns `nil` and fails the caller.
    private static func fixedGlyphLuminance(of treatment: CoverGlyphTreatment) -> Double? {
        switch treatment.glyphColor {
        case Color.white: return 1.0
        case Color.black: return 0.0
        default: return nil
        }
    }

    private static func ratioAgainstGlyph(_ hex: String) -> Double {
        guard let rgb = CoverTilePalette.rgb(forCoverHex: hex) else {
            Issue.record("\(hex) should parse")
            return 0
        }
        let treatment = CoverTilePalette.glyphTreatment(forCoverHex: hex)
        guard treatment != .onNeutralSurface else {
            Issue.record("\(hex) is a brand fill, not the neutral surface")
            return 0
        }
        guard let glyph = fixedGlyphLuminance(of: treatment) else {
            Issue.record(
                """
                \(hex): \(treatment) paints the glyph with a colour that is not a \
                scheme-independent literal, so its contrast against this fixed brand \
                fill cannot be guaranteed in both colour schemes.
                """
            )
            return 0
        }
        return CoverTilePalette.contrastRatio(CoverTilePalette.relativeLuminance(rgb), glyph)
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

    /// Pins the colours themselves, not the cases.
    ///
    /// The contrast arithmetic above is only meaningful if the fixed-fill
    /// treatments really do resolve to the two scheme-independent literals; a
    /// substitution to any adaptive role must fail here first and loudest,
    /// because on a fill that does *not* follow the colour scheme an adaptive
    /// glyph is near-invisible in one of the two schemes.
    @Test("a fixed brand fill pins the glyph to a scheme-independent literal")
    func fixedFillGlyphColorsAreLiterals() {
        #expect(CoverGlyphTreatment.onDarkFill.glyphColor == Color.white)
        #expect(CoverGlyphTreatment.onLightFill.glyphColor == Color.black)

        let adaptiveRoles: [Color] = [
            .cfContentPrimary, .cfContentSecondary, .cfContentTertiary,
            .cfSurfacePrimary, .cfSurfaceSecondary, .cfAccent,
        ]
        for role in adaptiveRoles {
            #expect(
                CoverGlyphTreatment.onDarkFill.glyphColor != role,
                "the dark-fill glyph must not use a scheme-adaptive role"
            )
            #expect(
                CoverGlyphTreatment.onLightFill.glyphColor != role,
                "the light-fill glyph must not use a scheme-adaptive role"
            )
        }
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
