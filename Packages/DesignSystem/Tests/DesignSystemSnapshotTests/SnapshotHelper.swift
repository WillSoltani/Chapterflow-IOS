// SnapshotHelper — the DesignSystem gallery's entry point into the shared
// snapshot harness (`DesignSystemSnapshotSupport`).
//
// What changed, and why (CF2-010)
// -------------------------------
// This helper used to treat "there is no reference image" and "the user asked
// to record" as the same branch:
//
//     if isSnapshotRecordMode || !FileManager.default.fileExists(...) { write; return }
//
// So a snapshot for a state nobody had ever recorded wrote itself and reported
// success — on the first run, on a fresh clone, and in CI. A gate that mints
// its own expectations is not a gate. A missing reference is now a FAILURE
// outside explicit record mode.
//
// The render and PNG-encoding path is unchanged, so every reference recorded
// before this rewrite is still valid; only the missing-reference verdict and
// the failure diagnostics changed.
//
// Recording (deliberate, local, and it leaves a reviewable diff):
//
//     SNAPSHOT_RECORD=1 swift test --package-path Packages/DesignSystem \
//       --filter "DesignSystemSnapshotTests"
//
// `SNAPSHOT_RECORD=1` is refused when `CI` is set.

import DesignSystemSnapshotSupport
import Foundation
import SwiftUI
import Testing

/// Renders `view` at `size` points (@`scale`×) and compares it against the
/// committed reference, or records it when the environment explicitly says so.
///
/// - Throws: `CFSnapshotFailure` — including `.missingReference` when nothing
///   has been recorded for `name`.
@MainActor
func assertSnapshot<V: View>(
    _ view: V,
    named name: String,
    size: CGSize = CGSize(width: 393, height: 852),
    scale: CGFloat = 2.0,
    tolerance: Double = 0.01,
    file: String = #filePath
) throws {
    let runner = try CFSnapshotRunner(testFile: file, scale: scale)
    try runner.assertMatchesReference(
        view,
        fileNamed: name,
        size: size,
        tolerance: tolerance
    )
}

// MARK: - Views the system lays out

/// What comparing a system-drawn view proved on this host.
enum SystemDrawnSnapshotOutcome: Equatable {
    /// Compared against the committed reference and within tolerance.
    case matched
    /// Another macOS build drew the reference, and the pixels differ.
    case uncovered(String)
}

/// Sorts a mismatch on a view whose metrics belong to macOS rather than to this
/// repository.
///
/// Two macOS builds can lay the same view out differently while they resolve every
/// semantic colour identically, so the palette guard does not see it. Measured:
/// `cache-miss-action`, recorded on 26.5, differs by 5.929 % on GitHub's 26.7.3
/// runner, the same 29,823 pixels in two runs. The changed region is the drawn
/// panel from edge to edge, as it is when the panel's height changes by a few points.
///
/// On the recording build every mismatch throws. On another build a mismatch of at
/// most twice the tolerance becomes `.uncovered`; a larger one throws, and so do a
/// missing or unreadable reference and a failed render.
@MainActor
func systemDrawnSnapshotOutcome(
    recordedOSVersion: String,
    currentOSVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
    compare: () throws -> Void
) throws -> SystemDrawnSnapshotOutcome {
    do {
        try compare()
        return .matched
    } catch let failure as CFSnapshotFailure {
        guard
            case .mismatch(let report) = failure,
            recordedOSVersion != currentOSVersion,
            report.ratio <= report.tolerance * 2
        else { throw failure }
        return .uncovered("""
            renderer OS build: recorded '\(recordedOSVersion)', this host '\(currentOSVersion)'. \
            This reference is UNCOVERED on this host.
            \(failure)
            """)
    }
}

/// ``assertSnapshot(_:named:size:scale:tolerance:file:)`` for a system-drawn
/// view: on a macOS build other than the recording one, a small mismatch is
/// recorded as a known issue that names both builds (docs/VISUAL-QA.md).
@MainActor
func assertSystemDrawnSnapshot<V: View>(
    _ view: V,
    named name: String,
    size: CGSize,
    tolerance: Double,
    file: String = #filePath,
    sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let record = try CFSnapshotRunner(testFile: file).recordingHostURL
    let recorded = try #require(
        CFSnapshotHostFingerprint.decoded(from: try Data(contentsOf: record)),
        "\(record.path) does not say which host drew the references"
    )
    let outcome = try systemDrawnSnapshotOutcome(recordedOSVersion: recorded.osVersion) {
        try assertSnapshot(view, named: name, size: size, tolerance: tolerance, file: file)
    }
    guard case .uncovered(let reason) = outcome else { return }
    withKnownIssue("Snapshot '\(name)' was drawn by another macOS build", sourceLocation: sourceLocation) {
        Issue.record(Comment(rawValue: reason), sourceLocation: sourceLocation)
    }
}
