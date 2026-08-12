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
