// CFSnapshotDiagnostics — what a snapshot failure says, and the values it says
// it with.
//
// A snapshot lane lives or dies on its failure message. "Images differ" sends
// the reader to a folder of PNGs to eyeball; the reports here name the two
// states involved, how far apart they are, where on the image the difference
// sits, and the exact paths of the actual / expected / diff files. Everything
// in this file exists so a human can act on a red run without re-deriving what
// happened.

import CoreGraphics
import Foundation

// MARK: - Failure

/// Every failure carries the paths a human needs, never just a boolean.
public enum CFSnapshotFailure: Error, CustomStringConvertible {
    case renderFailed(name: String)
    case missingReference(name: String, expectedPath: String)
    case unreadableReference(name: String, path: String)
    case mismatch(CFSnapshotDiffReport)
    case statesRenderAlike(
        first: String,
        second: String,
        divergence: Double,
        minimum: Double,
        artifacts: [String]
    )
    case accessibilitySizeUnavailable(name: String, variant: String)
    case recordModeForbiddenInCI

    public var description: String {
        switch self {
        case .renderFailed(let name):
            return "Snapshot '\(name)': the renderer produced no image."
        case .missingReference(let name, let path):
            return """
                Snapshot '\(name)': no committed reference at \(path).
                A missing reference is a failure, not a pass. Record it deliberately with \
                SNAPSHOT_RECORD=1 and commit the PNG so the reference lands in review.
                """
        case .unreadableReference(let name, let path):
            return "Snapshot '\(name)': the reference at \(path) could not be read as an image."
        case .mismatch(let report):
            return report.description
        case .statesRenderAlike(let first, let second, let divergence, let minimum, let artifacts):
            let pct = Self.percent(divergence)
            let floor = Self.percent(minimum)
            return """
                States '\(first)' and '\(second)' render alike: only \(pct) of pixels differ \
                (at least \(floor) required). Two states that mean different things must not \
                look the same — this is the confusion the user sees, not a tolerance to raise.
                Images: \(artifacts.joined(separator: ", "))
                """
        case .accessibilitySizeUnavailable(let name, let variant):
            return """
                Snapshot '\(name)': variant '\(variant)' asks for an accessibility text size, \
                but this renderer does not apply Dynamic Type — the image would be a \
                standard-size render wearing an accessibility name. Recording it would put a \
                value nobody measured into the repository. Run this reference on a host that \
                honours Dynamic Type (the iOS simulator lane) instead.
                """
        case .recordModeForbiddenInCI:
            return """
                SNAPSHOT_RECORD=1 is set while CI is set. Recording in CI would rewrite every \
                reference and report green. Record locally and commit the result instead.
                """
        }
    }

    static func percent(_ ratio: Double) -> String {
        String(format: "%.3f%%", ratio * 100)
    }
}

/// The diagnosable half of a mismatch: what changed, how much, and where.
public struct CFSnapshotDiffReport: Sendable, CustomStringConvertible {
    public let name: String
    public let changedPixels: Int
    public let totalPixels: Int
    public let ratio: Double
    public let tolerance: Double
    public let changedRegion: CGRect
    public let actualPath: String
    public let expectedPath: String
    public let diffPath: String?

    public var description: String {
        var lines = [
            "Snapshot '\(name)' does not match its committed reference.",
            "  changed: \(changedPixels) of \(totalPixels) pixels "
                + "(\(CFSnapshotFailure.percent(ratio)), tolerance \(CFSnapshotFailure.percent(tolerance)))",
            "  region:  x \(Int(changedRegion.minX))–\(Int(changedRegion.maxX)), "
                + "y \(Int(changedRegion.minY))–\(Int(changedRegion.maxY))",
            "  actual:   \(actualPath)",
            "  expected: \(expectedPath)",
        ]
        if let diffPath {
            lines.append("  diff:     \(diffPath)  (changed pixels in red)")
        }
        return lines.joined(separator: "\n")
    }
}

/// The verdict of a Dynamic Type measurement. `.hostDoesNotApplyDynamicType`
/// is an *absence of evidence*, never a pass.
public enum CFSnapshotDynamicTypeOutcome: Sendable, Equatable {
    case scaled(baseHeight: CGFloat, accessibilityHeight: CGFloat)
    case notScaled(baseHeight: CGFloat, accessibilityHeight: CGFloat)
    case hostDoesNotApplyDynamicType

    /// True only when the renderer answered and the answer was "it grew".
    public var isScaled: Bool {
        if case .scaled = self { return true }
        return false
    }

    /// True when the renderer answered and the answer was "it did not grow" —
    /// the only shape that is a defect in the view under test.
    public var isDefect: Bool {
        if case .notScaled = self { return true }
        return false
    }
}

/// One rendered case, kept together so a failure can name it and write it out.
struct CFRenderedCase {
    let name: String
    let png: Data
    let raster: CFSnapshotRaster
}

/// Where the three images a human needs after a mismatch were written.
struct CFFailureArtifacts {
    let actual: String
    let expected: String
    let diff: String?
}
