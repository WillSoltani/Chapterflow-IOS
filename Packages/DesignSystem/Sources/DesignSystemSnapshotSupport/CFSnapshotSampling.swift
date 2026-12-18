// CFSnapshotSampling — reading a committed PNG's stored pixels, for tests that
// pin what a reference IS rather than that it did not change.
//
// docs/VISUAL-QA.md §3b describes the two committed safety references by their
// actual colours: the panel at `2,2`, the banner card at `360,300`, and how much
// of the image each covers. Those numbers were re-derived by hand once and were
// wrong once before that, which is the whole argument for this file: a prose
// number nothing executes is a number that drifts the next time the reference is
// re-recorded, and the doc keeps its old values while the PNG moves on.
//
// So the same numbers are readable from Swift, and `ReferencePixelClaimsTests`
// asserts them. That test decodes committed bytes and touches no renderer, so
// unlike the comparison tests it answers identically on every host — it is the
// one piece of §3b that the macos-15 contract-drift lane genuinely enforces.
//
// `scripts/sample-reference-pixel.py` prints the same values from an
// independent stdlib decoder (its own inflate, its own unfilter, no
// CoreGraphics), so the two agree by measurement rather than by sharing a bug.

import CoreGraphics
import Foundation
import ImageIO

/// One pixel of a decoded reference: 8-bit sRGB channels, exactly the numbers
/// `scripts/sample-reference-pixel.py` prints.
public struct CFSnapshotPixel: Sendable, Equatable, CustomStringConvertible {
    public let red: Int
    public let green: Int
    public let blue: Int
    public let alpha: Int

    public init(red: Int, green: Int, blue: Int, alpha: Int) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public var description: String { "(\(red), \(green), \(blue), \(alpha))" }
}

/// A colour and the share of the image it covers, ranked by area — the source
/// of the "~96 %" and "92.72 %" claims in docs/VISUAL-QA.md §3b.
public struct CFSnapshotColorShare: Sendable, Equatable {
    public let pixel: CFSnapshotPixel
    /// 0…1 of the image's total pixels.
    public let share: Double

    /// The share as the percentage the documentation prints, rounded to two
    /// decimals. Compared rather than the raw `Double` so a doc line and a test
    /// assert the *same* rendering of the number.
    public var percent: Double { (share * 100 * 100).rounded() / 100 }
}

extension CFSnapshotRaster {

    /// Decodes a committed PNG into the same canonical 8-bit sRGB raster the
    /// comparison path uses.
    ///
    /// Returns `nil` rather than throwing on an undecodable file; every caller
    /// here is a test that should say which file it could not read.
    public static func decoded(pngAt url: URL) -> CFSnapshotRaster? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return raster(fromPNG: data)
    }

    /// The stored pixel at `x, y`, top-left origin — the coordinate convention
    /// of both docs/VISUAL-QA.md §3b and `scripts/sample-reference-pixel.py`.
    ///
    /// These are device pixels, not points: the references record at 2x, so a
    /// 360x460 pt view is a 720x920 px file.
    public func pixel(x: Int, y: Int) -> CFSnapshotPixel? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let offset = (y * width + x) * 4
        return CFSnapshotPixel(
            red: Int(pixels[offset]),
            green: Int(pixels[offset + 1]),
            blue: Int(pixels[offset + 2]),
            alpha: Int(pixels[offset + 3])
        )
    }

    /// Every distinct colour in the image, largest area first.
    ///
    /// - Parameter limit: how many to return. The tail of a rendered image is
    ///   thousands of one-off antialiasing colours; nothing documented reads
    ///   past the first few.
    public func rankedColors(limit: Int = 8) -> [CFSnapshotColorShare] {
        var counts: [UInt32: Int] = [:]
        counts.reserveCapacity(4096)
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let key = UInt32(pixels[offset]) << 24
                | UInt32(pixels[offset + 1]) << 16
                | UInt32(pixels[offset + 2]) << 8
                | UInt32(pixels[offset + 3])
            counts[key, default: 0] += 1
        }
        let total = Double(width * height)
        return counts
            .sorted { ($0.value, $0.key) > ($1.value, $1.key) }
            .prefix(limit)
            .map { key, count in
                CFSnapshotColorShare(
                    pixel: CFSnapshotPixel(
                        red: Int((key >> 24) & 0xFF),
                        green: Int((key >> 16) & 0xFF),
                        blue: Int((key >> 8) & 0xFF),
                        alpha: Int(key & 0xFF)
                    ),
                    share: total > 0 ? Double(count) / total : 0
                )
            }
    }
}
