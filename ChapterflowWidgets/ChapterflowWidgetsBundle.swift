import WidgetKit
import SwiftUI

@main
struct ChapterflowWidgetsBundle: WidgetBundle {
    var body: some Widget {
        // Home-screen & Lock Screen widgets (P8.1)
        StreakWidget()
        ContinueReadingWidget()
        ProgressRingWidget()
        NextReviewWidget()
        // Live Activities (P8.2)
        ReadingSessionActivity()
        StreakAtRiskActivity()
        // P8.9 controls remain unregistered: WP-ID-01B binds the widget
        // snapshot to its account, but not the controls' App Group commands
        // or playback state, so no control can yet prove which account it
        // acts for.
    }
}
