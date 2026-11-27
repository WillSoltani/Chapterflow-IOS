import WidgetKit
import SwiftUI

// MARK: - Timeline Entry

struct ProgressEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

// MARK: - Provider

struct ProgressProvider: TimelineProvider {
    func placeholder(in context: Context) -> ProgressEntry {
        ProgressEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (ProgressEntry) -> Void) {
        completion(ProgressEntry(date: Date(), snapshot: .load()))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<ProgressEntry>) -> Void) {
        let snapshot = WidgetSnapshot.load()
        let now = Date()
        // Now, and the next device midnight: each entry is judged at its own
        // date, so the ring turns unknown at midnight without an app publish (V4-05).
        let entries = WidgetSnapshotOwnership.goalTimelineDates(from: now, in: .current).map {
            ProgressEntry(date: $0, snapshot: snapshot)
        }
        // Refresh every 15 minutes during the day
        let next = now.addingTimeInterval(900)
        completion(Timeline(entries: entries, policy: .after(next)))
    }
}

// MARK: - Small View

struct ProgressSmallView: View {
    let snapshot: ConfirmedGoalProgress

    private var minutesLabel: String {
        let remaining = max(0, snapshot.dailyGoalMinutes - snapshot.goalProgressMinutes)
        if snapshot.isDailyGoalMet { return "Goal met!" }
        return "\(remaining) min left"
    }

    var body: some View {
        VStack(spacing: .wS8) {
            ZStack {
                WidgetProgressRing(progress: snapshot.goalFraction, lineWidth: 8)
                VStack(spacing: 2) {
                    Text("\(snapshot.goalProgressMinutes)")
                        .font(.widgetNumeral(.title3))
                        .foregroundStyle(.primary)
                        .minimumScaleFactor(0.7)
                        .lineLimit(1)
                    Text("min")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 70, height: 70)

            VStack(spacing: 2) {
                Text(minutesLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(snapshot.isDailyGoalMet ? Color.green : .primary)
                    .lineLimit(1)
                Text("of \(snapshot.dailyGoalMinutes) min goal")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.wS12)
        .containerBackground(.background, for: .widget)
    }
}

// MARK: - Lock Screen Views

struct ProgressAccessoryCircularView: View {
    let snapshot: ConfirmedGoalProgress

    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            ProgressView(value: snapshot.goalFraction)
                .progressViewStyle(.circular)
                .tint(Color.cfWidgetAccent)
        }
    }
}

struct ProgressAccessoryRectangularView: View {
    let snapshot: ConfirmedGoalProgress

    var body: some View {
        HStack(spacing: .wS8) {
            ProgressView(value: snapshot.goalFraction)
                .progressViewStyle(.circular)
                .tint(Color.cfWidgetAccent)
                .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text("Daily Goal")
                    .font(.caption2.weight(.semibold))
                Text("\(snapshot.goalProgressMinutes) / \(snapshot.dailyGoalMinutes) min")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

struct ProgressAccessoryInlineView: View {
    let snapshot: ConfirmedGoalProgress

    var body: some View {
        Label(
            "\(snapshot.goalProgressMinutes)/\(snapshot.dailyGoalMinutes) min\(snapshot.isDailyGoalMet ? " ✓" : "")",
            systemImage: "circle.dotted.circle.fill"
        )
    }
}

// MARK: - Widget

struct ProgressRingWidget: Widget {
    static let kind = "ProgressRingWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: ProgressProvider()) { entry in
            ProgressRingEntryView(entry: entry)
        }
        .configurationDisplayName("Daily Goal")
        .description("Track your daily reading progress.")
        .supportedFamilies([.systemSmall,
                            .accessoryCircular, .accessoryRectangular, .accessoryInline])
        .contentMarginsDisabled()
    }
}

struct ProgressRingEntryView: View {
    let entry: ProgressEntry
    @Environment(\.widgetFamily) var family

    var body: some View {
        // Not this account's, today's minutes unmeasured, or minutes from
        // another day: unknown is drawn as unavailable, never as an empty ring,
        // "0 min" or an earlier day's "Goal met!".
        if let goal = entry.snapshot.confirmedGoal(at: entry.date) {
            switch family {
            case .systemSmall:
                ProgressSmallView(snapshot: goal)
            case .accessoryCircular:
                ProgressAccessoryCircularView(snapshot: goal)
            case .accessoryRectangular:
                ProgressAccessoryRectangularView(snapshot: goal)
            case .accessoryInline:
                ProgressAccessoryInlineView(snapshot: goal)
            default:
                ProgressSmallView(snapshot: goal)
            }
        } else {
            WidgetAccountDataUnavailableView()
        }
    }
}

// MARK: - Previews

#Preview("Progress Small — In Progress", as: .systemSmall) {
    ProgressRingWidget()
} timeline: {
    ProgressEntry(date: .now, snapshot: .placeholder)
}

#Preview("Progress Small — Goal Met", as: .systemSmall) {
    ProgressRingWidget()
} timeline: {
    ProgressEntry(date: .now, snapshot: WidgetSnapshot(
        streakDays: 12, longestStreak: 30, streakShieldsHeld: 1,
        streakAtRisk: false, dueReviewCount: 0,
        dailyGoalMinutes: 20, goalProgressMinutes: 22, lastUpdated: .now
    ))
}

#Preview("Progress accessoryCircular", as: .accessoryCircular) {
    ProgressRingWidget()
} timeline: {
    ProgressEntry(date: .now, snapshot: .placeholder)
}

#Preview("Progress accessoryRectangular", as: .accessoryRectangular) {
    ProgressRingWidget()
} timeline: {
    ProgressEntry(date: .now, snapshot: .placeholder)
}
