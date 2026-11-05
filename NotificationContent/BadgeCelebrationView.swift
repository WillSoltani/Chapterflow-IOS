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
    /// `aps.alert.title` as delivered.
    let alertTitle: String
    /// `aps.alert.body` as delivered.
    let alertBody: String
    /// `data.badgeId`, or `nil` when the push carries none.
    let badgeId: String?

    var body: some View {
        VStack(spacing: 20) {
            if let badgeId {
                // Describes the drawn image only; the badge's name is not in
                // the push, so none is spoken or shown.
                badgeIcon(for: badgeId)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Badge"))
                    .accessibilityAddTraits(.isImage)
            }

            VStack(spacing: 6) {
                if !alertTitle.isEmpty {
                    Text(verbatim: alertTitle)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                }

                if !alertBody.isEmpty {
                    Text(verbatim: alertBody)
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

    private func badgeIcon(for badgeId: String) -> some View {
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

            Image(systemName: Self.systemImageName(for: badgeId))
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white)
        }
    }

    /// A decorative symbol for the badge family the id names; the id itself is
    /// never shown.
    private static func systemImageName(for badgeId: String) -> String {
        if badgeId.contains("streak") { return "flame.fill" }
        if badgeId.contains("chapter") { return "book.fill" }
        if badgeId.contains("quiz") { return "checkmark.seal.fill" }
        if badgeId.contains("social") { return "person.2.fill" }
        return "trophy.fill"
    }
}

// MARK: - Previews

#Preview("Badge — with badge id (light)") {
    BadgeCelebrationView(alertTitle: "Badge earned", alertBody: "First chapter", badgeId: "first_chapter")
        .frame(height: 260)
}

#Preview("Badge — streak (dark)") {
    BadgeCelebrationView(alertTitle: "Badge earned", alertBody: "7-day streak", badgeId: "streak_7")
        .frame(height: 260)
        .preferredColorScheme(.dark)
}

#Preview("Badge — no badge id: alert text only") {
    BadgeCelebrationView(alertTitle: "Journey complete", alertBody: "You finished Habits 101", badgeId: nil)
        .frame(height: 260)
}

#Preview("Badge — XXL type") {
    BadgeCelebrationView(alertTitle: "Badge earned", alertBody: "First chapter", badgeId: "first_chapter")
        .frame(height: 320)
        .environment(\.dynamicTypeSize, .accessibility5)
}
