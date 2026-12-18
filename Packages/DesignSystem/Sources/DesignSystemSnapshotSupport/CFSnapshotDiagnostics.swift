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
    case tooFewCasesToCompare(names: [String])
    case recordModeForbiddenInCI
    case recordingHostUnrecorded(name: String, expectedPath: String)
    case recordingHostMismatch(
        name: String,
        path: String,
        recorded: CFSnapshotHostFingerprint,
        measured: CFSnapshotHostFingerprint,
        differences: [String]
    )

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
                but this renderer does not apply Dynamic Type to text — the environment value \
                still reaches views that read it, but text is laid out at the same size at \
                every setting, so the image would be a \
                standard-size render wearing an accessibility name. Recording it would put a \
                value nobody measured into the repository. This needs a host that honours \
                Dynamic Type, and every lane in this repository that runs these package tests \
                runs them on macOS: `.github/workflows/pr.yml` and \
                `.github/workflows/pr-v2.yml` run every package's `swift test` on macos-26, \
                `.github/workflows/contract-drift.yml` runs Models, Networking and \
                SocialFeature on macos-15, the only simulator job is \
                `-only-testing:ChapterFlowUITests`, and `release.yml` runs no tests.
                """
        case .tooFewCasesToCompare(let names):
            let listed = names.isEmpty ? "none" : names.joined(separator: ", ")
            return """
                Distinctness needs at least two states to compare; it was handed \(names.count) \
                (\(listed)). A sweep that performs no comparison is not a pass — it is a test \
                name asserting something nothing measured.
                """
        case .recordModeForbiddenInCI:
            return """
                SNAPSHOT_RECORD=1 is set while CI is set. Recording in CI would rewrite every \
                reference and report green. Record locally and commit the result instead.
                """
        case .recordingHostUnrecorded(let name, let path):
            return """
                Snapshot '\(name)': the committed references here do not say which host drew \
                them. A reference in this repository is a picture of the *host's* resolution of \
                the semantic colour tokens (docs/VISUAL-QA.md §3b), so without \
                \(CFSnapshotHostFingerprint.fileName) a pixel difference cannot be told apart \
                from a different macOS painting the same design. Re-record this directory with \
                SNAPSHOT_RECORD=1 and commit \(path) alongside the PNGs.
                """
        case .recordingHostMismatch(let name, let path, let recorded, let measured, let differences):
            return """
                Snapshot '\(name)': this host does not paint from the palette the committed \
                references were recorded with, so a pixel comparison here would measure the OS, \
                not the design.
                  recorded on: \(recorded.platform) \(recorded.osVersion)
                  this host:   \(measured.platform) \(measured.osVersion)
                  differences: \(differences.joined(separator: "\n               "))
                  record:      \(path)
                Raising the tolerance is not the fix — a tolerance wide enough to swallow a \
                repainted background cannot catch the lost control this reference exists for. \
                Run this suite on the recording host, or re-record deliberately with \
                SNAPSHOT_RECORD=1 and commit both the PNGs and the record above.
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

/// What a committed-reference comparison proved **on this host**.
///
/// Three answers, kept apart for the same reason
/// ``CFSnapshotDynamicTypeEvidence`` keeps its four apart. "The picture matched"
/// and "this host cannot be asked" are not the same fact, and a suite that
/// spells the second as the first reports coverage nothing delivered. The
/// direction that bit here is the other one: spelling "cannot be asked" as a
/// hard failure leaves a CI lane with no green path, and a lane with no green
/// path gets its reference coverage deleted rather than fixed.
public enum CFSnapshotReferenceEvidence: Sendable, Equatable {

    /// Compared against the committed reference and within tolerance. The only
    /// pass, and the only case ``isEvidence`` is true for.
    case matchedReference(name: String)

    /// `SNAPSHOT_RECORD=1`: a human minted this reference, nothing compared it.
    /// Never reachable in CI — ``CFSnapshotMode/fromEnvironment(_:)`` refuses
    /// record mode there.
    case recorded(name: String)

    /// This host does not paint from the palette the reference was recorded
    /// with (or has no bitmap back end at all), so its pixels measure the OS
    /// rather than the design. Absence of evidence: not a pass, and not a
    /// defect either.
    case unanswerableOnThisHost(name: String, differences: [String], detail: String)

    /// True only when a committed reference was actually compared and held.
    /// Deliberately not spelled as the absence of a failure.
    public var isEvidence: Bool {
        if case .matchedReference = self { return true }
        return false
    }

    /// What the run says out loud, naming the reference and the moved colours.
    public var report: String {
        switch self {
        case .matchedReference(let name):
            return "Reference '\(name)' matched within tolerance."
        case .recorded(let name):
            return """
                Reference '\(name)' was RECORDED, not compared. Nothing here proves the picture \
                is the approved one — commit it and let the next run compare against it.
                """
        case .unanswerableOnThisHost(let name, let differences, let detail):
            return """
                Reference '\(name)' was NOT compared on this host, so it is UNCOVERED on this \
                lane: \(differences.joined(separator: "; ")). A committed reference in this \
                repository is a picture of the host's resolution of the semantic colour tokens \
                (docs/VISUAL-QA.md §3b), so on a host that resolves them differently every pixel \
                measured here is a property of the OS. The comparison is delivered by the lane \
                that runs on the recording host; raising the tolerance would not deliver it here, \
                because a tolerance wide enough to swallow a repainted background catches nothing \
                at all.
                \(detail)
                """
        }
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

/// One named state's Dynamic Type measurement. The name travels with the
/// outcome so a sweep can say *which* state is uncovered or broken rather than
/// how many are.
public struct CFSnapshotDynamicTypeMeasurement: Sendable, Equatable {
    public let name: String
    public let outcome: CFSnapshotDynamicTypeOutcome

    public init(name: String, outcome: CFSnapshotDynamicTypeOutcome) {
        self.name = name
        self.outcome = outcome
    }
}

/// What a whole Dynamic Type sweep proved — the verdict a *suite* reports, as
/// opposed to the per-state ``CFSnapshotDynamicTypeOutcome``.
///
/// This type exists because `!outcome.isDefect` is a trap. It is `true` for
/// `.scaled` (measured, and it grew) and equally `true` for
/// `.hostDoesNotApplyDynamicType` (nothing was measured at all), so a suite
/// asserting it reports an accessibility pass on a host that never applied an
/// accessibility size. Two feature suites did exactly that. Only
/// ``scaledEverywhere`` is coverage; every other case has to reach the run
/// output as something other than a silent pass.
public enum CFSnapshotDynamicTypeEvidence: Sendable, Equatable {
    /// Every state was measured and every state grew. The only pass.
    case scaledEverywhere
    /// These states were measured and refused to grow — a defect in the view.
    case refusedToScale(states: [String])
    /// This renderer does not apply Dynamic Type, so these states were never
    /// laid out at an accessibility size. Absence of evidence, never a pass.
    case unmeasurableOnThisHost(states: [String])
    /// The sweep was handed no states. A suite that measures nothing must not
    /// report coverage for something.
    case nothingMeasured

    public init(_ measurements: [CFSnapshotDynamicTypeMeasurement]) {
        guard !measurements.isEmpty else {
            self = .nothingMeasured
            return
        }
        // A measured defect outranks an unmeasured neighbour: it is positive
        // evidence of a broken state, and filing it under "we could not
        // measure" would turn a real finding into a lane limitation.
        let refused = measurements.filter(\.outcome.isDefect).map(\.name)
        guard refused.isEmpty else {
            self = .refusedToScale(states: refused)
            return
        }
        let unmeasured = measurements
            .filter { $0.outcome == .hostDoesNotApplyDynamicType }
            .map(\.name)
        self = unmeasured.isEmpty
            ? .scaledEverywhere
            : .unmeasurableOnThisHost(states: unmeasured)
    }

    /// True only when the sweep actually proved something about accessibility
    /// sizes. Deliberately not spelled as the absence of a failure, because
    /// that spelling is what let an unanswerable question read as a pass.
    public var isEvidence: Bool {
        if case .scaledEverywhere = self { return true }
        return false
    }

    /// What the run says out loud. Names the states, so nobody has to open the
    /// test to learn which one is uncovered or broken.
    public var report: String {
        switch self {
        case .scaledEverywhere:
            return "Every state was laid out at accessibility5 and grew."
        case .refusedToScale(let states):
            return """
                These states do not grow at accessibility5: \(states.joined(separator: ", ")). \
                Text pinned to a point size, or content pinned to a fixed height, is not a \
                designed state — it is a state that becomes unreadable for the people who need \
                it most.
                """
        case .unmeasurableOnThisHost(let states):
            return """
                This renderer does not scale text with Dynamic Type, so there is no \
                accessibility evidence for: \(states.joined(separator: ", ")). Dynamic Type is \
                an iOS behaviour: on macOS `\\.dynamicTypeSize` still reaches views that read \
                it, but text is laid out at the same size at `.large` and `.accessibility5` \
                (measured by `CFSnapshotRunner.hostAppliesDynamicType`, not assumed). Every \
                lane this repository runs for these package tests is that host — \
                `.github/workflows/pr.yml` and `.github/workflows/pr-v2.yml` reach them \
                through `swift test` on macos-26, `.github/workflows/contract-drift.yml` \
                reaches Models, Networking and SocialFeature through `swift test` on \
                macos-15, the only simulator job is `-only-testing:ChapterFlowUITests`, and \
                `release.yml` runs no tests. These states are therefore UNCOVERED at \
                accessibility text sizes until this suite runs on an iOS host.
                """
        case .nothingMeasured:
            return """
                No state was measured, so there is no accessibility evidence to report. A \
                sweep over an empty list is not a pass.
                """
        }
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
