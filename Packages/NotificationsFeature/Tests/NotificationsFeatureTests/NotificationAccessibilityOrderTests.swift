import Foundation
import Testing

// The macOS test host does not expose the native iPhone form's accessibility
// tree. These checks pin the view wiring. The iPhone matrix measures the result.
@Suite("Notification accessibility controls")
struct NotificationAccessibilityOrderTests {
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/NotificationsFeature")

    @Test
    func inboxRowReadsInVisualOrder() throws {
        let source = try Self.read("NotificationRowView.swift")
        let representation = try Self.segment(
            in: source,
            from: ".accessibilityRepresentation",
            to: "private func openNotification"
        )
        #expect(representation.contains("Button(action: openNotification)"))
        #expect(representation.contains("Text(verbatim: accessibilityLabel)"))
        #expect(source.contains(#"\(notification.title). \(relativeTime). \(notification.body)"#))
    }

    @Test(arguments: [
        "Push Notifications", "Email Notifications", "Daily Reading Reminder",
        "Streak At-Risk Reminder", "Review Reminders",
    ])
    func settingsTogglesReadLabelThenState(title: String) throws {
        let source = try Self.read("NotificationSettingsView.swift")
        let row = try Self.segment(in: source, from: "Label(\"\(title)\"", to: ".accessibilityLabel(")
        let style = try Self.segment(in: source, from: "struct NotificationSwitchRowStyle", to: "#Preview")
        #expect(row.contains(".toggleStyle(NotificationSwitchRowStyle())"))
        let representation = try Self.segment(
            in: style,
            from: ".accessibilityRepresentation",
            to: ".accessibilityValue("
        )
        #expect(representation.contains(".accessibilityElement(children: .combine)"))
        #expect(representation.contains(".accessibilityAddTraits(.isToggle)"))
    }

    @Test(arguments: [
        "Push Notifications", "Email Notifications", "Daily Reading Reminder", "Streak At-Risk Reminder",
        "Review Reminders", "Celebration Emails", "Weekly Reading Digest",
    ])
    func settingsRowsMeetTheTouchMinimum(title: String) throws {
        let source = try Self.read("NotificationSettingsView.swift")
        let row = try Self.segment(in: source, from: "Label(\"\(title)\"", to: ".accessibilityLabel(")
        let style = try Self.segment(in: source, from: "struct NotificationSwitchRowStyle", to: "#Preview")
        #expect(row.contains(".toggleStyle(NotificationSwitchRowStyle())"))
        let visualControl = try Self.segment(in: style, from: "Button {", to: ".accessibilityRepresentation")
        let accessibleControl = try Self.segment(
            in: style,
            from: ".accessibilityRepresentation",
            to: ".accessibilityValue("
        )
        #expect(visualControl.contains(".cfTapTarget()"))
        #expect(accessibleControl.contains(".cfTapTarget()"))
    }

    private static func read(_ file: String) throws -> String {
        try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
    }

    private static func segment(in source: String, from start: String, to end: String) throws -> String {
        let first = try #require(source.range(of: start))
        let last = try #require(source.range(of: end, range: first.upperBound..<source.endIndex))
        return String(source[first.lowerBound..<last.lowerBound])
    }
}
