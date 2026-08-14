// docs/VISUAL-QA.md §3b, executed.
//
// Why this suite exists
// ---------------------
// §3b makes numeric claims about the two committed safety references: which
// colour the panel is at `2,2`, which the banner card is at `360,300`, how much
// of each image those two cover, and — the load-bearing one — that the light
// card's 161 is not a token value at all but `underPageBackgroundColor`
// (150,150,150 at alpha 0.898) composited over a 255 panel. Every one of those
// was prose. Prose does not re-derive itself when somebody re-records a
// reference, so the table quietly becomes a description of a file that no longer
// exists — which is exactly what happened once already, and nothing in this
// repository would have caught it.
//
// So the table is asserted here. If a re-recording moves the panel, the card,
// their areas, or the palette they were composited from, this suite fails by
// name and the fix is to update §3b in the same commit that moves the pixels.
//
// Two properties worth stating, because they are unusual for a snapshot test:
//
//  * It renders nothing. It decodes committed bytes and reads committed JSON,
//    so it answers identically on every host — including the macos-15
//    `contract-drift.yml` lane, where the *comparison* tests cannot answer at
//    all (§3b, `CFSnapshotReferenceEvidence`). This is the one part of §3b that
//    lane genuinely enforces.
//  * It cross-checks two independent decoders. The values below are also
//    printed by `scripts/sample-reference-pixel.py`, which implements its own
//    inflate and unfilter and never touches CoreGraphics; the numbers agree
//    because both read the same file, not because they share code.

import DesignSystemSnapshotSupport
import Foundation
import Testing

/// One row of the §3b table, so a parameterised case names the file it is about
/// in the failure output.
struct ReferenceClaim: Sendable, CustomStringConvertible {
    let name: String
    let panel: Int
    let card: Int
    var panelPercent: Double = 0
    var cardPercent: Double = 0

    var description: String { name }
}

@Suite("The committed references still hold the colours VISUAL-QA §3b describes")
struct ReferencePixelClaimsTests {

    private static let snapshots = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("__Snapshots__")

    private func reference(_ name: String) throws -> CFSnapshotRaster {
        let url = Self.snapshots.appendingPathComponent("\(name).png")
        return try #require(
            CFSnapshotRaster.decoded(pngAt: url),
            "docs/VISUAL-QA.md §3b describes \(name).png; it must be committed and decodable"
        )
    }

    /// The panel/card pair of the light reference, exactly as §3b tabulates it.
    @Test("safety-delivery-stack-light: panel 255, card 161, at the documented points")
    func lightStackSamplePoints() throws {
        let raster = try reference("safety-delivery-stack-light")
        #expect(raster.width == 720, "§3b: 360x460 pt recorded at 2x")
        #expect(raster.height == 920)
        #expect(
            raster.pixel(x: 2, y: 2) == CFSnapshotPixel(red: 255, green: 255, blue: 255, alpha: 255),
            "§3b: cfGroupedBackground → .windowBackgroundColor, light"
        )
        #expect(
            raster.pixel(x: 360, y: 300)
                == CFSnapshotPixel(red: 161, green: 161, blue: 161, alpha: 255),
            "§3b: cfSecondaryBackground → .underPageBackgroundColor composited, light"
        )
    }

    @Test("safety-delivery-stack-dark: panel 30, card 40, at the documented points")
    func darkStackSamplePoints() throws {
        let raster = try reference("safety-delivery-stack-dark")
        #expect(raster.width == 720)
        #expect(raster.height == 920)
        #expect(
            raster.pixel(x: 2, y: 2) == CFSnapshotPixel(red: 30, green: 30, blue: 30, alpha: 255),
            "§3b: cfGroupedBackground → .windowBackgroundColor, dark"
        )
        #expect(
            raster.pixel(x: 360, y: 300)
                == CFSnapshotPixel(red: 40, green: 40, blue: 40, alpha: 255),
            "§3b: cfSecondaryBackground → .underPageBackgroundColor, dark (alpha 1.0, unmixed)"
        )
    }

    /// §3b tells the next reader how the sample points were chosen: "y 0–31 is
    /// the panel above the first banner, which is what `2,2` samples", and the
    /// middle banner's card band "runs y 228–343, so `360,300` lands inside it".
    /// Both are checkable, and checking them also pins the reading order — a
    /// decoder that handed back rows bottom-up would answer 255 at `2,2` too
    /// (the bottom of this column is panel as well), and only the run lengths
    /// tell the two apart: 32 rows of panel above the stack, 268 below it.
    @Test(
        "the documented sample points sit in the documented bands",
        arguments: [
            ReferenceClaim(name: "safety-delivery-stack-light", panel: 255, card: 161),
            ReferenceClaim(name: "safety-delivery-stack-dark", panel: 30, card: 40),
        ]
    )
    func sampleBandsAreWhereTheDocSaysTheyAre(claim: ReferenceClaim) throws {
        let raster = try reference(claim.name)
        let panelPixel = CFSnapshotPixel(
            red: claim.panel, green: claim.panel, blue: claim.panel, alpha: 255
        )
        let cardPixel = CFSnapshotPixel(
            red: claim.card, green: claim.card, blue: claim.card, alpha: 255
        )

        // Column 360, top down: the panel band above the first banner.
        for y in 0...31 {
            #expect(raster.pixel(x: 360, y: y) == panelPixel, "§3b: y 0–31 is panel")
        }
        #expect(raster.pixel(x: 360, y: 32) == cardPixel, "§3b: the first banner starts at y 32")

        // The middle (confirmed) banner's card band, which `360,300` samples.
        #expect(raster.pixel(x: 360, y: 227) == panelPixel, "§3b: the gap above the middle banner")
        #expect(raster.pixel(x: 360, y: 228) == cardPixel, "§3b: card band runs y 228–343")
        #expect(raster.pixel(x: 360, y: 343) == cardPixel, "§3b: card band runs y 228–343")
        #expect(raster.pixel(x: 360, y: 344) == panelPixel, "§3b: the gap below the middle banner")
    }

    /// "Two backgrounds make up ~96 % of `safety-delivery-stack-{light,dark}`."
    /// The claim is what makes the 2 % tolerance meaningful: a repainted
    /// background cannot hide inside it, which is the argument the host guard
    /// rests on.
    @Test(
        "two backgrounds really are ~96 % of the delivery stack",
        arguments: [
            ReferenceClaim(
                name: "safety-delivery-stack-light",
                panel: 255, card: 161,
                panelPercent: 45.13, cardPercent: 51.00
            ),
            ReferenceClaim(
                name: "safety-delivery-stack-dark",
                panel: 30, card: 40,
                panelPercent: 45.14, cardPercent: 50.64
            ),
        ]
    )
    func twoBackgroundsDominateTheStack(claim: ReferenceClaim) throws {
        let ranked = try reference(claim.name).rankedColors(limit: 2)
        #expect(ranked.count == 2)
        #expect(
            ranked[0].pixel
                == CFSnapshotPixel(red: claim.card, green: claim.card, blue: claim.card, alpha: 255)
        )
        #expect(ranked[0].percent == claim.cardPercent)
        #expect(
            ranked[1].pixel
                == CFSnapshotPixel(
                    red: claim.panel, green: claim.panel, blue: claim.panel, alpha: 255
                )
        )
        #expect(ranked[1].percent == claim.panelPercent)
        #expect(
            ranked[0].share + ranked[1].share > 0.95,
            "§3b: the two backgrounds are ~96 % of this image"
        )
    }

    /// "`pairs-empty-states-light.png` has no card layer over that panel:
    /// 92.72 % of it is the same 255,255,255, and its largest other colour
    /// covers 2.42 %."
    @Test("the pairs empty state is one flat panel, as §3b says")
    func pairsEmptyStateIsOneFlatPanel() throws {
        let raster = try reference("pairs-empty-states-light")
        #expect(raster.width == 720, "§3b: 360x720 pt recorded at 2x")
        #expect(raster.height == 1440)
        let ranked = raster.rankedColors(limit: 2)
        #expect(ranked[0].pixel == CFSnapshotPixel(red: 255, green: 255, blue: 255, alpha: 255))
        #expect(ranked[0].percent == 92.72)
        #expect(ranked[1].percent == 2.42, "§3b: the largest other colour covers 2.42 %")
    }

    /// The one claim in §3b a reader is most likely to "correct" back to
    /// something wrong: the light card is a **composite**, not the token's own
    /// value. 150 at 89.8 % over 255 is 160.7 → 161. Both operands come from
    /// the committed `recording-host.json`, so this is arithmetic over measured
    /// values rather than two prose numbers agreeing with each other.
    @Test("the light card is the recorded alpha-0.898 colour composited over the panel")
    func lightCardIsAComposite() throws {
        let palette = try recordedPalette()
        let card = try channels(of: #require(palette["NSAppearanceNameAqua/underPageBackgroundColor"]))
        let panel = try channels(of: #require(palette["NSAppearanceNameAqua/windowBackgroundColor"]))
        #expect(card.red == 150, "§3b: underPageBackgroundColor is 150,150,150 under .aqua")
        #expect(card.alpha == 0.898, "§3b: …at alpha 0.898, which is why the file says 161")
        #expect(panel.alpha == 1.0, "§3b: windowBackgroundColor is opaque in both schemes")

        let composited = Int((card.red * card.alpha + panel.red * (1 - card.alpha)).rounded())
        #expect(
            composited == 161,
            "§3b: 150 at 89.8 % over 255 is 160.7, which is the 161 in the file"
        )
        let stored = try reference("safety-delivery-stack-light").pixel(x: 360, y: 300)?.red
        #expect(
            stored == composited,
            "the arithmetic must land on the byte the committed PNG actually stores"
        )
    }

    /// Dark is the control for the bullet above: same token, alpha 1.0, so the
    /// file stores the colour unmixed. If this ever became a composite too, the
    /// §3b sentence would be wrong in the other direction.
    @Test("the dark card is opaque, so it lands unmixed")
    func darkCardIsNotAComposite() throws {
        let palette = try recordedPalette()
        let card = try channels(
            of: #require(palette["NSAppearanceNameDarkAqua/underPageBackgroundColor"])
        )
        #expect(card.red == 40)
        #expect(card.alpha == 1.0)
        let stored = try reference("safety-delivery-stack-dark").pixel(x: 360, y: 300)?.red
        #expect(stored == 40, "alpha 1.0 means the file stores the token's own value")
    }

    // MARK: - The committed palette

    private func recordedPalette() throws -> [String: String] {
        let url = Self.snapshots.appendingPathComponent(CFSnapshotHostFingerprint.fileName)
        let data = try #require(
            try? Data(contentsOf: url),
            "the references must commit the palette that drew them"
        )
        return try #require(CFSnapshotHostFingerprint.decoded(from: data)).palette
    }

    /// `"r,g,b,a"` as recorded by `CFSnapshotHostFingerprint`.
    private func channels(of recorded: String) throws -> (red: Double, alpha: Double) {
        let parts = recorded.split(separator: ",").map(String.init)
        #expect(parts.count == 4, "a recorded colour is r,g,b,a")
        return (
            red: try #require(Double(parts[0])),
            alpha: try #require(Double(parts[3]))
        )
    }
}
