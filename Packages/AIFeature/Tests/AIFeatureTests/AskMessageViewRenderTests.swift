import Foundation
import SwiftUI
import Testing
@testable import AIFeature

#if canImport(AppKit)
import AppKit
#endif

// V3-01, target G: an answer whose Save to Notebook did not commit draws the
// "Not saved to Notebook" line — measured from the rendered row, which is one
// line taller with it than without it — and the file ships a preview of that
// state. Until this test nothing asserted the row: AskSaveToNotebookTests pins
// only the model's flag.

@MainActor
@Suite("V3-01 — the save-failed Ask row")
struct AskMessageViewRenderTests {

    private static let message = AskMessage(
        question: "What is the habit loop?",
        selectionContext: nil,
        answer: "The habit loop consists of cue, craving, response, and reward.",
        citations: [1, 3],
        isOnDeviceAnswer: false
    )

    private static func source() throws -> String {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AIFeature/Views/Components")
        return try String(contentsOf: views.appendingPathComponent("AskMessageView.swift"), encoding: .utf8)
    }

    #if canImport(AppKit)
    private static func renderedHeight(saveFailed: Bool) -> CGFloat {
        _ = NSApplication.shared
        let row = AskMessageView(
            message: message,
            onJumpToChapter: { _ in },
            onSaveToNotebook: { _ in },
            saveFailed: saveFailed
        )
        .frame(width: 393)
        .fixedSize(horizontal: false, vertical: true)
        let host = NSHostingView(rootView: row)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    @Test("a save-failed row draws the Not-saved line: it is taller than the same row saved")
    func aSaveFailedRowShowsTheNotSavedLabel() throws {
        let failed = Self.renderedHeight(saveFailed: true)
        let normal = Self.renderedHeight(saveFailed: false)
        #expect(failed > normal + 8, "the save-failed row (\(failed) pt) draws nothing more than a saved one (\(normal) pt)")

        // What that line says, and that it is the branch the flag draws.
        let source = try Self.source()
        #expect(source.contains("if saveFailed {\n                saveFailureLabel\n            }"))
        #expect(source.contains("Label(\"Not saved to Notebook. Try again from this answer's menu.\""))
    }
    #endif

    @Test("AskMessageView ships a preview of the save-failed state")
    func theSaveFailedStateHasAPreview() throws {
        let source = try Self.source()
        let preview = try #require(source.range(of: "#Preview(\"Ask — save failed\")"), "no save-failed preview")
        let body = source[preview.upperBound...].prefix(600)
        #expect(body.contains("saveFailed: true"), "the save-failed preview does not set saveFailed")
    }
}
