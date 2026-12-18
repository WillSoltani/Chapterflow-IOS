import Foundation
import Testing

// CL-059, target K: the sign-in toast is spoken, and an error stays under
// VoiceOver.
//
// AuthKit's toast and its modifier are iOS-only (`#if os(iOS)`), so this macOS
// lane cannot host them. What it can prove is the WIRING, read from the source:
// the modifier hands the model's `message` / `isError` to the DesignSystem
// presenter (whose dismissal behaviour is pinned by target B,
// `AnnouncementTests.anErrorStaysWhileVoiceOverRuns`) and posts what the
// presenter returns through the injectable announcer; the toast offers a
// labelled Dismiss control while the presenter holds an error; and no auth
// model is touched (the model keeps its base toast lines and holds no
// announcer; `git diff 93093aea -- AuthFlowModel.swift` is the byte check).
// The behaviour itself is the presenter's, which DesignSystem tests.

@Suite("CL-059 — the auth toast routes through the DesignSystem presenter")
struct AuthToastAnnouncementTests {

    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/AuthKit")

    private static func source(_ name: String) throws -> String {
        try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
    }

    /// The body of `CFToastModifier`, the struct the `cfToast(message:isError:)`
    /// extension mounts.
    private static func modifierBody() throws -> Substring {
        let components = try source("AuthComponents.swift")
        let start = try #require(
            components.range(of: "private struct CFToastModifier: ViewModifier {"),
            "AuthComponents.swift no longer declares CFToastModifier"
        )
        let end = try #require(
            components.range(of: "public extension View {", range: start.upperBound..<components.endIndex),
            "the cfToast extension after CFToastModifier is gone"
        )
        return components[start.lowerBound..<end.lowerBound]
    }

    @Test("the modifier feeds message and isError to the DesignSystem presenter and posts its announcement")
    func authToastRoutesThroughTheDesignSystemPresenter() throws {
        let body = try Self.modifierBody()

        #expect(body.contains("CFMessagePresenter"), "the modifier does not use the DesignSystem presenter")
        #expect(body.contains("@Environment(\\.cfAnnouncer)"), "the modifier does not read the injectable announcer")
        #expect(
            body.contains("@Environment(\\.accessibilityVoiceOverEnabled)"),
            "the modifier does not tell the presenter whether VoiceOver runs"
        )
        #expect(
            body.contains(".sourceChanged(") && body.contains("message") && body.contains("isError"),
            "the modifier does not hand message / isError to the presenter"
        )
        #expect(body.contains("announcer.post("), "the presenter's announcement is never posted")
        #expect(
            body.contains("presenter.displayed"),
            "the toast must draw what the presenter displays, or a held error still vanishes"
        )
        #expect(body.contains("presenter.dismiss()"), "a held error has no way to be dismissed")
        #expect(
            !body.contains("UIAccessibility.post") && !body.contains("AccessibilityNotification"),
            "AuthKit posts directly instead of through the one DesignSystem seam"
        )
    }

    @Test("the toast offers a labelled Dismiss control and speaks an error with its existing prefix")
    func authToastOffersALabelledDismiss() throws {
        let components = try Self.source("AuthComponents.swift")
        let start = try #require(components.range(of: "public struct CFToast: View {"))
        let end = try #require(components.range(of: "private struct CFToastModifier", range: start.upperBound..<components.endIndex))
        let toast = components[start.lowerBound..<end.lowerBound]
        #expect(toast.contains("Text(\"Dismiss\").cfTapTarget()"), "no Dismiss control in the toast")
        #expect(toast.contains("\"Error: \\(message)\""), "the error prefix the toast speaks changed")
    }

    @Test("the toast is still mounted once on the auth flow, from the model's own state")
    func authFlowMountsTheToastFromTheModel() throws {
        let flow = try Self.source("AuthFlowView.swift")
        #expect(
            flow.components(separatedBy: ".cfToast(message: model.toastMessage, isError: model.toastIsError)").count - 1 == 1,
            "AuthFlowView must mount the toast exactly once from the model's existing state"
        )
    }

    @Test("the auth model keeps its base toast state and its 4 s clear, and holds no announcer")
    func authFlowModelIsUnchanged() throws {
        // The model's toast lines, as they stand at the wave-7 base 93093aea.
        let model = try Self.source("AuthFlowModel.swift")
        #expect(model.contains("    public var toastMessage: String? = nil\n    public var toastIsError = false\n"))
        #expect(model.contains("        toastMessage = message\n        toastIsError = isError\n"))
        #expect(model.contains("            if toastMessage == message { toastMessage = nil }\n"))
        #expect(!model.contains("CFAnnouncer") && !model.contains("cfAnnouncer"))
    }
}
