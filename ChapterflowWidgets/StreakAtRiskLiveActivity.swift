import ActivityKit
import SwiftUI
import WidgetKit

// MARK: - Streak-at-Risk Live Activity
//
// An evening countdown shown when the user's reading streak is about to reset
// at midnight. The activity ends when the server counts today for the streak
// (a passed chapter quiz, markStreakSaved) or at midnight (dismissAtMidnight)
// via StreakAtRiskActivityManager.

// MARK: - Lock Screen / Banner

struct StreakAtRiskLockScreenView: View {
    let context: ActivityViewContext<StreakAtRiskAttributes>

    var body: some View {
        HStack(spacing: 14) {
            // Flame icon
            ZStack {
                Circle()
                    .fill(Color.cfWidgetFlame.opacity(0.12))
                    .frame(width: 52, height: 52)
                Image(systemName: "flame.fill")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color.cfWidgetFlame)
            }

            VStack(alignment: .leading, spacing: 4) {
                if context.state.isStreakSaved {
                    Label("Streak saved! 🎉", systemImage: "checkmark.seal.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                } else {
                    Text("Keep your streak alive!")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    HStack(spacing: 4) {
                        Text("\(context.attributes.streakDays)")
                            .font(.widgetNumeral(.footnote))
                            .foregroundStyle(Color.cfWidgetFlame)
                        Text(context.attributes.streakDays == 1 ? "day streak" : "days streak")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 4) {
                        Image(systemName: "clock.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        Text(timerText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            if !context.state.isStreakSaved {
                Text(timerDate, style: .timer)
                    .font(.widgetTimer(.callout))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.trailing)
            }
        }
        .padding(16)
        .activityBackgroundTint(Color.cfWidgetFlame.opacity(0.06))
    }

    private var timerDate: Date { context.state.midnightDeadline }
    private var timerText: String { "Resets at midnight" }
}

// MARK: - Dynamic Island: Compact Leading

struct StreakCompactLeadingView: View {
    let context: ActivityViewContext<StreakAtRiskAttributes>

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "flame.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.cfWidgetFlame)
            Text("\(context.attributes.streakDays)")
                .font(.widgetNumeral(.caption))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
        }
        .padding(.leading, 4)
    }
}

// MARK: - Dynamic Island: Compact Trailing

struct StreakCompactTrailingView: View {
    let context: ActivityViewContext<StreakAtRiskAttributes>

    var body: some View {
        if context.state.isStreakSaved {
            Image(systemName: "checkmark.seal.fill")
                .font(.caption)
                .foregroundStyle(.green)
                .padding(.trailing, 4)
        } else {
            Text(context.state.midnightDeadline, style: .timer)
                .font(.widgetTimer(.caption2))
                .minimumScaleFactor(0.7)
                .lineLimit(1)
                .foregroundStyle(.orange)
                .padding(.trailing, 4)
        }
    }
}

// MARK: - Dynamic Island: Minimal

struct StreakMinimalView: View {
    let context: ActivityViewContext<StreakAtRiskAttributes>

    var body: some View {
        Image(systemName: "flame.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.cfWidgetFlame)
    }
}

// MARK: - Dynamic Island: Expanded

/// The expanded Dynamic Island layout: `StreakAtRiskActivity` renders it as the
/// expanded presentation's one region (CL-166), so the reviewed layout is the
/// one a reader sees.
struct StreakExpandedView: View {
    let context: ActivityViewContext<StreakAtRiskAttributes>

    var body: some View {
        if context.state.isStreakSaved {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Streak saved!")
                        .font(.subheadline.weight(.semibold))
                    Text("\(context.attributes.streakDays) days and counting")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
        } else {
            HStack {
                // Leading: flame + streak count
                VStack(spacing: 2) {
                    Image(systemName: "flame.fill")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Color.cfWidgetFlame)
                    Text("\(context.attributes.streakDays)")
                        .font(.widgetNumeral(.title3))
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity)

                // Center: label
                VStack(spacing: 2) {
                    Text("Keep your streak!")
                        .font(.footnote.weight(.semibold))
                    Text("Resets at midnight")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)

                // Trailing: countdown
                VStack(spacing: 2) {
                    Text("Time left")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(context.state.midnightDeadline, style: .timer)
                        .font(.widgetTimer(.subheadline))
                        .foregroundStyle(.orange)
                        .minimumScaleFactor(0.7)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 12)
        }
    }
}

// MARK: - ActivityConfiguration Widget

struct StreakAtRiskActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: StreakAtRiskAttributes.self) { context in
            StreakAtRiskLockScreenView(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                // The reviewed expanded layout (CL-166): one full-width row
                // below the camera — flame and count, the prompt, time left.
                DynamicIslandExpandedRegion(.bottom) {
                    StreakExpandedView(context: context)
                }
            } compactLeading: {
                StreakCompactLeadingView(context: context)
            } compactTrailing: {
                StreakCompactTrailingView(context: context)
            } minimal: {
                StreakMinimalView(context: context)
            }
            .widgetURL(URL(string: "chapterflow://streak"))
        }
    }
}

// MARK: - Previews

#if DEBUG

private let sampleStreakAttributes = StreakAtRiskAttributes(streakDays: 12)

private func midnight() -> Date {
    Calendar.current.startOfDay(for: Date()).addingTimeInterval(86_400)
}

#Preview("Streak At Risk — Lock Screen", as: .content, using: sampleStreakAttributes) {
    StreakAtRiskActivity()
} contentStates: {
    StreakAtRiskStatus(midnightDeadline: midnight(), isStreakSaved: false)
    StreakAtRiskStatus(midnightDeadline: midnight(), isStreakSaved: true)
}

#Preview("Streak At Risk — Compact", as: .dynamicIsland(.compact), using: sampleStreakAttributes) {
    StreakAtRiskActivity()
} contentStates: {
    StreakAtRiskStatus(midnightDeadline: midnight(), isStreakSaved: false)
}

#Preview("Streak At Risk — Expanded", as: .dynamicIsland(.expanded), using: sampleStreakAttributes) {
    StreakAtRiskActivity()
} contentStates: {
    StreakAtRiskStatus(midnightDeadline: midnight(), isStreakSaved: false)
    StreakAtRiskStatus(midnightDeadline: midnight(), isStreakSaved: true)
}

#endif
