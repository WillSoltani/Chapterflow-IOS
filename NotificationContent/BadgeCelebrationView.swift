import RichNotificationCore
import SwiftUI

/// Custom expanded notification UI shown when the user long-presses an
/// `ACHIEVEMENT` push.
///
/// Driven from the push only (RF4): the alert title and body the server wrote,
/// and the badge icon only when the push names a badge (`data.badgeId`). The
/// server sends no badge display name (owner question 3), so none is shown or
/// invented; with no badge id the view is the alert text alone. No network
/// calls, no SwiftData.
struct BadgeCelebrationView: View {
    /// What the push carries (``BadgeCelebrationContent``, unit-tested in
    /// `RichNotificationCoreTests`).
    let content: BadgeCelebrationContent

    var body: some View {
        VStack(spacing: 20) {
            if let symbol = content.badgeSymbol {
                // Describes the drawn image only; the badge's name is not in
                // the push, so none is spoken or shown.
                badgeIcon(symbol: symbol)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Badge"))
                    .accessibilityAddTraits(.isImage)
            }

            VStack(spacing: 6) {
                if let title = content.title {
                    Text(verbatim: title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                }

                if let body = content.body {
                    Text(verbatim: body)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 24)

            Spacer(minLength: 16)
        }
        .padding(.top, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }

    private func badgeIcon(symbol: String) -> some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        // cfAccent value from DesignSystem, replicated here because
                        // content extensions are a separate binary that cannot import
                        // DesignSystem without adding a redundant project dependency.
                        colors: [Color(red: 0.18, green: 0.40, blue: 0.82), .purple],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 88, height: 88)

            Image(systemName: symbol)
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}

// MARK: - Previews

#Preview("Badge — with badge id (light)") {
    BadgeCelebrationView(content: BadgeCelebrationContent(
        alertTitle: "Badge earned", alertBody: "First chapter",
        userInfo: ["data": ["badgeId": "first_chapter"]]
    ))
        .frame(height: 260)
}

#Preview("Badge — streak (dark)") {
    BadgeCelebrationView(content: BadgeCelebrationContent(
        alertTitle: "Badge earned", alertBody: "7-day streak",
        userInfo: ["data": ["badgeId": "streak_7"]]
    ))
        .frame(height: 260)
        .preferredColorScheme(.dark)
}

#Preview("Badge — no badge id: alert text only") {
    BadgeCelebrationView(content: BadgeCelebrationContent(
        alertTitle: "Journey complete", alertBody: "You finished Habits 101",
        userInfo: [:]
    ))
        .frame(height: 260)
}

#Preview("Badge — XXL type") {
    BadgeCelebrationView(content: BadgeCelebrationContent(
        alertTitle: "Badge earned", alertBody: "First chapter",
        userInfo: ["data": ["badgeId": "first_chapter"]]
    ))
        .frame(height: 320)
        .environment(\.dynamicTypeSize, .accessibility5)
}
