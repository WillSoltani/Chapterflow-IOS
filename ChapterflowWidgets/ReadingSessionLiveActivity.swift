import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

// Colour, radius and type tokens come from WidgetDesignTokens.swift, the
// target's one token-definition site; Color(hexString:) is in WidgetDataReader.swift.

// MARK: - Lock Screen / Banner view

struct ReadingSessionLockScreenView: View {
    let context: ActivityViewContext<ReadingSessionAttributes>

    private var coverColor: Color {
        Color(hexString: context.attributes.bookColor) ?? .cfWidgetAccent.opacity(0.8)
    }

    var body: some View {
        HStack(spacing: 14) {
            // Book cover thumbnail
            ZStack {
                RoundedRectangle(cornerRadius: WidgetRadius.cover)
                    .fill(coverColor)
                    .frame(width: 52, height: 68)
                Text(context.attributes.bookEmoji)
                    .font(.title)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .frame(width: 44, height: 44)
            }
            .shadow(color: .black.opacity(0.15), radius: 4, x: 0, y: 2)

            // Session info
            VStack(alignment: .leading, spacing: 4) {
                // Kind badge
                Label(
                    context.attributes.sessionKind == .audio ? "Listening" : "Reading",
                    systemImage: context.attributes.sessionKind == .audio
                        ? "headphones"
                        : "book.fill"
                )
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.cfWidgetAccent)

                Text(context.attributes.bookTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text("Chapter \(context.attributes.chapterNumber)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 4)

                // Progress bar
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.cfWidgetAccent.opacity(0.15))
                            .frame(height: 4)
                        Capsule()
                            .fill(Color.cfWidgetAccent)
                            .frame(
                                width: geo.size.width * context.state.chapterProgress,
                                height: 4
                            )
                    }
                }
                .frame(height: 4)

                HStack {
                    Text(context.state.elapsedString)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer()
                    Text("\(context.state.progressPercent)%")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .activityBackgroundTint(context.attributes.sessionKind == .audio
            ? Color.cfWidgetAccent.opacity(0.08)
            : Color.clear)
        .activitySystemActionForegroundColor(.primary)
    }

}

// MARK: - Dynamic Island: Compact Leading

struct ReadingCompactLeadingView: View {
    let context: ActivityViewContext<ReadingSessionAttributes>

    var body: some View {
        HStack(spacing: 4) {
            Text(context.attributes.bookEmoji)
                .font(.subheadline)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
            // Mini progress ring
            ProgressView(value: context.state.chapterProgress)
                .progressViewStyle(.circular)
                .tint(.cfWidgetAccent)
                .frame(width: 16, height: 16)
        }
        .padding(.leading, 4)
        // An emoji and a ring say nothing to VoiceOver (CL-172): read the state,
        // the book and how far through the chapter it is instead.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary)
    }

    private var summary: Text {
        let title = context.attributes.bookTitle
        let chapter = context.attributes.chapterNumber
        let percent = context.state.progressPercent
        guard context.attributes.sessionKind == .audio else {
            return Text("Reading \(title), chapter \(chapter), \(percent) percent through")
        }
        return context.state.isPlaying
            ? Text("Narration playing: \(title), chapter \(chapter), \(percent) percent through")
            : Text("Narration paused: \(title), chapter \(chapter), \(percent) percent through")
    }
}

// MARK: - Dynamic Island: Compact Trailing

struct ReadingCompactTrailingView: View {
    let context: ActivityViewContext<ReadingSessionAttributes>

    var body: some View {
        HStack(spacing: 4) {
            if context.attributes.sessionKind == .audio {
                Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.cfWidgetAccent)
                    .symbolEffect(.variableColor.iterative, isActive: context.state.isPlaying)
                    // The glyph is the only thing that says playing or paused.
                    .accessibilityLabel(glyphLabel)
            }
            Text(context.state.elapsedString)
                .font(.widgetTimer(.caption))
                .foregroundStyle(.primary)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
        .padding(.trailing, 4)
    }

    private var glyphLabel: Text {
        let title = context.attributes.bookTitle
        let percent = context.state.progressPercent
        return context.state.isPlaying
            ? Text("Narration playing, \(percent) percent through \(title)")
            : Text("Narration paused, \(percent) percent through \(title)")
    }
}

// MARK: - Dynamic Island: Minimal

struct ReadingMinimalView: View {
    let context: ActivityViewContext<ReadingSessionAttributes>

    var body: some View {
        Text(context.attributes.bookEmoji)
            .font(.callout)
            .minimumScaleFactor(0.5)
            .lineLimit(1)
    }
}

// MARK: - Dynamic Island: Expanded

/// The expanded Dynamic Island layout: `ReadingSessionActivity` renders it as
/// the expanded presentation's one region (CL-166), so the reviewed layout is
/// the one a reader sees.
struct ReadingExpandedView: View {
    let context: ActivityViewContext<ReadingSessionAttributes>

    private var coverColor: Color {
        Color(hexString: context.attributes.bookColor) ?? .cfWidgetAccent.opacity(0.8)
    }

    var body: some View {
        HStack(spacing: 0) {
            // Leading region: cover + emoji
            VStack {
                ZStack {
                    RoundedRectangle(cornerRadius: WidgetRadius.compactCover)
                        .fill(coverColor)
                        .frame(width: 36, height: 46)
                    Text(context.attributes.bookEmoji)
                        .font(.title3)
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .frame(width: 30, height: 30)
                }
                // Decorative: the title beside it is what VoiceOver reads.
                .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)

            // Center region: book + chapter info
            VStack(alignment: .center, spacing: 2) {
                Text(context.attributes.bookTitle)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("Ch. \(context.attributes.chapterNumber) · \(context.state.progressPercent)%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                // Progress bar
                ProgressView(value: context.state.chapterProgress)
                    .progressViewStyle(.linear)
                    .tint(.cfWidgetAccent)
                    .frame(maxWidth: 140)
            }
            .frame(maxWidth: .infinity)

            // Trailing region: elapsed time, and for narration whether it is
            // playing. Account-bound audio controls are deferred until the
            // Live Activity has explicit owner identity.
            VStack(spacing: 6) {
                Text(context.state.elapsedString)
                    .font(.widgetTimer(.footnote))
                    .foregroundStyle(.primary)
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                if context.attributes.sessionKind == .audio {
                    Text(context.state.isPlaying ? "Playing" : "Paused")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 12)
    }

}

// MARK: - ActivityConfiguration Widget

struct ReadingSessionActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ReadingSessionAttributes.self) { context in
            ReadingSessionLockScreenView(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                // The reviewed expanded layout (CL-166): one full-width row
                // below the camera — cover, book and chapter progress, time.
                DynamicIslandExpandedRegion(.bottom) {
                    ReadingExpandedView(context: context)
                }
            } compactLeading: {
                ReadingCompactLeadingView(context: context)
            } compactTrailing: {
                ReadingCompactTrailingView(context: context)
            } minimal: {
                ReadingMinimalView(context: context)
            }
            .contentMargins(.all, 0, for: .minimal)
            .widgetURL(URL(string: "chapterflow://live-activity/reading"))
        }
    }
}

// MARK: - Previews

#if DEBUG

private let sampleReadingAttributes = ReadingSessionAttributes(
    bookTitle: "Atomic Habits",
    bookEmoji: "⚛️",
    bookColor: "#3A86FF",
    chapterNumber: 5,
    chapterTitle: "The Secret to Self-Control",
    sessionKind: .reading
)

private let sampleAudioAttributes = ReadingSessionAttributes(
    bookTitle: "Thinking, Fast and Slow",
    bookEmoji: "🧠",
    bookColor: "#FF6B6B",
    chapterNumber: 3,
    chapterTitle: "The Lazy Controller",
    sessionKind: .audio
)

#Preview("Lock Screen — Reading", as: .content, using: sampleReadingAttributes) {
    ReadingSessionActivity()
} contentStates: {
    ReadingSessionStatus(elapsedSeconds: 754, chapterProgress: 0.62, isPlaying: false, streakAtRisk: false)
    ReadingSessionStatus(elapsedSeconds: 120, chapterProgress: 0.15, isPlaying: false, streakAtRisk: true)
}

#Preview("Lock Screen — Audio Playing", as: .content, using: sampleAudioAttributes) {
    ReadingSessionActivity()
} contentStates: {
    ReadingSessionStatus(elapsedSeconds: 423, chapterProgress: 0.38, isPlaying: true, streakAtRisk: false)
    ReadingSessionStatus(elapsedSeconds: 423, chapterProgress: 0.38, isPlaying: false, streakAtRisk: false)
}

#Preview("Dynamic Island Compact — Reading", as: .dynamicIsland(.compact), using: sampleReadingAttributes) {
    ReadingSessionActivity()
} contentStates: {
    ReadingSessionStatus(elapsedSeconds: 754, chapterProgress: 0.62, isPlaying: false, streakAtRisk: false)
}

#Preview("Dynamic Island Compact — Audio", as: .dynamicIsland(.compact), using: sampleAudioAttributes) {
    ReadingSessionActivity()
} contentStates: {
    ReadingSessionStatus(elapsedSeconds: 423, chapterProgress: 0.38, isPlaying: true, streakAtRisk: false)
}

#Preview("Dynamic Island Expanded — Reading", as: .dynamicIsland(.expanded), using: sampleReadingAttributes) {
    ReadingSessionActivity()
} contentStates: {
    ReadingSessionStatus(elapsedSeconds: 754, chapterProgress: 0.62, isPlaying: false, streakAtRisk: false)
}

#Preview("Dynamic Island Expanded — Audio", as: .dynamicIsland(.expanded), using: sampleAudioAttributes) {
    ReadingSessionActivity()
} contentStates: {
    ReadingSessionStatus(elapsedSeconds: 423, chapterProgress: 0.38, isPlaying: true, streakAtRisk: false)
}

#Preview("Dynamic Island Minimal", as: .dynamicIsland(.minimal), using: sampleReadingAttributes) {
    ReadingSessionActivity()
} contentStates: {
    ReadingSessionStatus(elapsedSeconds: 754, chapterProgress: 0.62, isPlaying: false, streakAtRisk: false)
}

#endif
