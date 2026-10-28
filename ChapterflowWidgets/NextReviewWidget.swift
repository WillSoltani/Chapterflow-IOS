import WidgetKit
import SwiftUI

// MARK: - Timeline Entry

struct ReviewEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

// MARK: - Provider

struct ReviewProvider: TimelineProvider {
    func placeholder(in context: Context) -> ReviewEntry {
        ReviewEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (ReviewEntry) -> Void) {
        completion(ReviewEntry(date: Date(), snapshot: .load()))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<ReviewEntry>) -> Void) {
        let snapshot = WidgetSnapshot.load()
        let entry = ReviewEntry(date: Date(), snapshot: snapshot)
        // Refresh every 15 minutes
        let next = Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

// MARK: - Small View

struct ReviewSmallView: View {
    let snapshot: ConfirmedReviewCount

    /// A `LocalizedStringKey`: the previous `String` reached `Text` verbatim,
    /// so this widget's headline was never in the extension's catalog.
    private var dueLabel: LocalizedStringKey {
        let n = snapshot.dueReviewCount
        if n == 0 { return "All caught up!" }
        return "^[\(n) card](inflect: true) due"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "brain.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.cfWidgetAccent)
                Spacer()
                if snapshot.dueReviewCount > 0 {
                    Text("\(min(snapshot.dueReviewCount, 99))\(snapshot.dueReviewCount > 99 ? "+" : "")")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.cfWidgetAccent, in: Capsule())
                }
            }

            Spacer()

            Text("\(snapshot.dueReviewCount)")
                .font(.widgetHeroNumeral)
                .foregroundStyle(snapshot.dueReviewCount > 0 ? Color.primary : Color.secondary)
                .minimumScaleFactor(0.6)
                .lineLimit(1)

            Text(dueLabel)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if snapshot.dueReviewCount > 0 {
                Spacer(minLength: .wS8)
                // Interactive button: opens the app directly to the review session
                Button(intent: StartReviewControlIntent()) {
                    Label("Review Now", systemImage: "arrow.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, .wS8)
                        .padding(.vertical, 4)
                        .background(Color.cfWidgetAccent, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Start review session — \(snapshot.dueReviewCount) cards due")
            }
        }
        .padding(.wS16)
        .containerBackground(.background, for: .widget)
        .widgetURL(URL(string: "chapterflow://review"))
    }
}

// MARK: - Lock Screen Views

struct ReviewAccessoryCircularView: View {
    let snapshot: ConfirmedReviewCount

    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 1) {
                Image(systemName: "brain.fill")
                    .font(.caption2.weight(.semibold))
                Text("\(snapshot.dueReviewCount)")
                    .font(.widgetNumeral(.subheadline))
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
            }
        }
    }
}

struct ReviewAccessoryRectangularView: View {
    let snapshot: ConfirmedReviewCount

    var body: some View {
        HStack(spacing: .wS4) {
            Image(systemName: "brain.fill")
                .font(.caption)
                .foregroundStyle(Color.cfWidgetAccent)
            if snapshot.dueReviewCount == 0 {
                Text("All reviews done")
                    .font(.footnote.weight(.semibold))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            } else {
                Text("^[\(snapshot.dueReviewCount) card](inflect: true) due")
                    .font(.footnote.weight(.semibold))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            }
            Spacer()
        }
    }
}

struct ReviewAccessoryInlineView: View {
    let snapshot: ConfirmedReviewCount

    var body: some View {
        let count = snapshot.dueReviewCount
        if count == 0 {
            Label("No reviews due", systemImage: "brain.fill")
        } else {
            Label("^[\(count) review](inflect: true) due", systemImage: "brain.fill")
        }
    }
}

// MARK: - Widget

struct NextReviewWidget: Widget {
    static let kind = "NextReviewWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: ReviewProvider()) { entry in
            NextReviewEntryView(entry: entry)
        }
        .configurationDisplayName("Due Reviews")
        .description("See how many flashcards are ready for review.")
        .supportedFamilies([.systemSmall,
                            .accessoryCircular, .accessoryRectangular, .accessoryInline])
        .contentMarginsDisabled()
    }
}

struct NextReviewEntryView: View {
    let entry: ReviewEntry
    @Environment(\.widgetFamily) var family

    var body: some View {
        // Not this account's, or a due count the server did not confirm:
        // unknown is drawn as unavailable, never as "0 due" or "All caught up".
        if let reviews = entry.snapshot.confirmedReviews {
            switch family {
            case .systemSmall:
                ReviewSmallView(snapshot: reviews)
            case .accessoryCircular:
                ReviewAccessoryCircularView(snapshot: reviews)
            case .accessoryRectangular:
                ReviewAccessoryRectangularView(snapshot: reviews)
            case .accessoryInline:
                ReviewAccessoryInlineView(snapshot: reviews)
            default:
                ReviewSmallView(snapshot: reviews)
            }
        } else {
            WidgetAccountDataUnavailableView()
        }
    }
}

// MARK: - Previews

#Preview("Review Small — Due", as: .systemSmall) {
    NextReviewWidget()
} timeline: {
    ReviewEntry(date: .now, snapshot: .placeholder)
}

#Preview("Review Small — All Done", as: .systemSmall) {
    NextReviewWidget()
} timeline: {
    ReviewEntry(date: .now, snapshot: WidgetSnapshot(
        streakDays: 12, longestStreak: 30, streakShieldsHeld: 1,
        streakAtRisk: false, dueReviewCount: 0,
        dailyGoalMinutes: 20, goalProgressMinutes: 18, lastUpdated: .now
    ))
}

#Preview("Review accessoryCircular", as: .accessoryCircular) {
    NextReviewWidget()
} timeline: {
    ReviewEntry(date: .now, snapshot: .placeholder)
}

#Preview("Review accessoryRectangular", as: .accessoryRectangular) {
    NextReviewWidget()
} timeline: {
    ReviewEntry(date: .now, snapshot: .placeholder)
}
