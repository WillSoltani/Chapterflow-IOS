import Foundation
import Testing

// AuthKit's SwiftUI screens compile only on iOS. The host suite checks their
// call-site wiring; the iPhone accessibility matrix measures the actual frames.
@Suite("Auth accessibility controls")
struct AuthControlAccessibilityTests {
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/AuthKit")

    @Test
    func logInControlsMeetTheTouchMinimum() throws {
        try Self.expectTarget(
            in: "AuthComponents.swift",
            from: "Image(systemName: isVisible ?",
            to: ".accessibilityLabel(isVisible"
        )
        try Self.expectTextButtonTarget(in: "LogInView.swift", title: "Forgot password?")
    }

    @Test
    func resendCodeMeetsTheTouchMinimum() throws {
        try Self.expectTextButtonTarget(in: "VerifyEmailView.swift", title: "Resend code")
    }

    @Test
    func codeInputIsNamedAndSpeaksItsDigits() throws {
        let field = try Self.segment(in: "AuthComponents.swift", from: "struct VerificationCodeField", to: "// MARK: - CFToast")
        let inputStart = try #require(field.range(of: "TextField("))
        let boxesStart = try #require(field.range(of: "ForEach(0..<6"))
        let input = field[inputStart.lowerBound..<boxesStart.lowerBound]
        #expect(input.contains(".accessibilityLabel(\"Verification code\")"))
        #expect(input.contains(".accessibilityValue(Text(verbatim: code.map(String.init).joined(separator: \" \")))"))
        #expect(input.contains(".textContentType(.oneTimeCode)"))
    }

    @Test(arguments: [
        "Already have an account? Log in",
        "Browse without account",
    ])
    func welcomeLinksMeetTheTouchMinimumInBothStates(title: String) throws {
        // The links are shared by both states; only the verification reminder
        // is conditional on hasPendingVerification.
        try Self.expectTextButtonTarget(in: "WelcomeView.swift", title: title)
    }

    @Test
    func verificationReminderControlsMeetTheTouchMinimum() throws {
        try Self.expectTarget(in: "WelcomeView.swift", from: "\"Dismiss\"", to: ".disabled(model.isLoading)")
        try Self.expectTextButtonTarget(in: "WelcomeView.swift", title: "Verify your email")
    }

    private static func expectTextButtonTarget(in file: String, title: String) throws {
        let call = "CFTextButton(String(localized: \"\(title)\"))"
        _ = try segment(in: file, from: call, to: ".disabled(model.isLoading)")
        let component = try segment(
            in: "AuthComponents.swift",
            from: "struct CFTextButton:",
            to: "// MARK: - VerificationCodeField"
        )
        let text = try #require(component.range(of: "Text(title)"))
        let buttonLabel = component[text.upperBound...].prefix(while: { $0 != "}" })
        #expect(buttonLabel.contains(".cfTapTarget()"), "\(title) in \(file) needs the CFTextButton hit region")
    }

    private static func expectTarget(in file: String, from start: String, to end: String) throws {
        let control = try segment(in: file, from: start, to: end)
        #expect(control.contains(".cfTapTarget()"), "\(start) in \(file) needs the DesignSystem hit region")
    }

    private static func segment(in file: String, from start: String, to end: String) throws -> Substring {
        let source = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
        let first = try #require(source.range(of: start))
        let last = try #require(source.range(of: end, range: first.upperBound..<source.endIndex))
        return source[first.lowerBound..<last.lowerBound]
    }
}
