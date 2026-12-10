import Foundation
import XCTest

@MainActor
struct ScreenshotRobot {
    let app: XCUIApplication
    let journey: JourneyRobot

    private static let forbiddenLabel =
        #"(?i)\b(test|stub|fake|uitest|journey note|example\.com|loading|placeholder|error|offline)"#
        + #"\b|\b(couldn['’]t (load|refresh)|try again|atomic journey|identity journey|journey review|journey answer)\b"#

    func capture(_ slug: String, anchoredBy anchor: XCUIElement) throws {
        journey.waitUntil("a visible loaded anchor for \(slug)", timeout: 40) {
            anchor.exists && anchor.isHittable
        }

        let window = app.windows.firstMatch.frame
        let screen = XCUIScreen.main
        XCTAssertLessThan(window.width, window.height, "\(slug) must be captured in portrait")
        let progress = app.progressIndicators.allElementsBoundByIndex.filter { visible($0, in: window) }
        let candidates = app.staticTexts.allElementsBoundByIndex + app.buttons.allElementsBoundByIndex
        let labels = Set(candidates.filter { visible($0, in: window) }.map(\.label))
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted()
        XCTAssertTrue(progress.isEmpty, "\(slug) shows a progress indicator")
        XCTAssertFalse(labels.isEmpty, "\(slug) did not report any visible labels")
        // The download control exposes both visible copy and a VoiceOver label.
        let downloadLabels = ["Download for offline use", "Download book for offline reading"]
        let rejected = labels.filter { label in
            !downloadLabels.contains(label)
                && label.range(of: Self.forbiddenLabel, options: .regularExpression) != nil
        }
        XCTAssertTrue(rejected.isEmpty, "\(slug) has loading, error or fixture labels: \(rejected)")

        let image = XCTAttachment(screenshot: screen.screenshot())
        image.name = slug
        image.lifetime = .keepAlways
        let text = XCTAttachment(data: try JSONEncoder().encode(labels), uniformTypeIdentifier: "public.json")
        text.name = "\(slug)-labels"
        text.lifetime = .keepAlways
        XCTContext.runActivity(named: "Capture \(slug)") {
            $0.add(image)
            $0.add(text)
        }
    }

    private func visible(_ element: XCUIElement, in window: CGRect) -> Bool {
        element.exists && !element.frame.isEmpty && window.intersects(element.frame) && element.isHittable
    }
}
