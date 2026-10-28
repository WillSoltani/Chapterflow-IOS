import SwiftUI
import WidgetKit
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Timeline Entry

struct ContinueEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

// MARK: - Provider

struct ContinueProvider: TimelineProvider {
    func placeholder(in context: Context) -> ContinueEntry {
        ContinueEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (ContinueEntry) -> Void) {
        completion(ContinueEntry(date: Date(), snapshot: .load()))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<ContinueEntry>) -> Void) {
        let snapshot = WidgetSnapshot.load()
        let entry = ContinueEntry(date: Date(), snapshot: snapshot)
        // Refresh every 30 minutes
        let next = Date().addingTimeInterval(1_800)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

// MARK: - Cover View

struct BookCoverView: View {
    let emoji: String?
    let color: String?
    let size: CGFloat
    /// The staged cover asset, already proved to belong to the book this view
    /// is drawn beside. `nil` draws the generated cover.
    ///
    /// `nil` when the app had no cached cover to stage for this book — the
    /// producer (WP-COVER-03, see ``WidgetStagedArtwork``) reuses cached assets
    /// and never fetches, so the generated cover below is what a reader whose
    /// shelf has not loaded this cover yet still sees.
    var artwork: Data?

    private var bgColor: Color {
        Color(hexString: color) ?? Color.cfWidgetAccent.opacity(0.8)
    }

    var body: some View {
        ZStack {
            // The generated cover is always the ground: it is what shows when
            // nothing is staged, and it is what shows through if a staged asset
            // turns out not to be a decodable image. A widget timeline cannot
            // go and get a better one, so there is no loading state to show —
            // this IS the answer, not a wait for one.
            RoundedRectangle(cornerRadius: size * 0.14)
                .fill(bgColor)
            // A text style, shrunk to the cover's emoji box: the glyph keeps
            // its proportion to the cover at every Dynamic Type size.
            Text(emoji ?? "📖")
                .font(.largeTitle)
                .minimumScaleFactor(0.1)
                .lineLimit(1)
                .frame(width: size * 0.6, height: size * 0.6)
            if let image = stagedImage {
                image
                    .resizable()
                    .scaledToFill()
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.14))
            }
        }
        .frame(width: size, height: size * 1.3)
        // Decorative: the title beside it is what VoiceOver reads. An image
        // whose only description would be the title it sits next to adds a
        // second stop for the same information.
        .accessibilityHidden(true)
    }

    private var stagedImage: Image? {
        #if canImport(UIKit)
        guard let artwork, let decoded = UIImage(data: artwork) else { return nil }
        return Image(uiImage: decoded)
        #else
        return nil
        #endif
    }
}

// MARK: - Progress Ring (widget-local)

struct WidgetProgressRing: View {
    let progress: Double
    let lineWidth: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.cfWidgetAccent.opacity(0.15), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0, min(1, progress)))
                .stroke(Color.cfWidgetAccent,
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}

// MARK: - Medium View

struct ContinueMediumView: View {
    let snapshot: WidgetSnapshot

    private var deepLink: URL? {
        guard let id = snapshot.continueBookId,
              let chapter = snapshot.continueChapterNumber
        else { return nil }
        return URL(string: "chapterflow://book/\(id)/chapter/\(chapter)")
    }

    var body: some View {
        if snapshot.hasContinueReading {
            readingContent
        } else {
            emptyState
        }
    }

    private var readingContent: some View {
        HStack(spacing: .wS12) {
            // Cover
            BookCoverView(
                emoji: snapshot.continueBookCoverEmoji,
                color: snapshot.continueBookCoverColor,
                size: 56,
                artwork: snapshot.continueArtwork
            )
            .shadow(color: .black.opacity(0.12), radius: 4, x: 0, y: 2)

            // Info
            VStack(alignment: .leading, spacing: .wS4) {
                Text("Continue Reading")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.cfWidgetAccent)
                    .textCase(.uppercase)
                    .tracking(0.3)

                Text(snapshot.continueBookTitle ?? "")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if let chapter = snapshot.continueChapterNumber {
                    Text("Chapter \(chapter)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                // Progress bar + interactive CTA
                if let progress = snapshot.continueProgress {
                    VStack(alignment: .leading, spacing: .wS8) {
                        VStack(alignment: .leading, spacing: 2) {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: WidgetRadius.track)
                                        .fill(Color.cfWidgetAccent.opacity(0.15))
                                        .frame(height: 4)
                                    RoundedRectangle(cornerRadius: WidgetRadius.track)
                                        .fill(Color.cfWidgetAccent)
                                        .frame(width: geo.size.width * progress, height: 4)
                                }
                            }
                            .frame(height: 4)
                            Text("\(Int(progress * 100))% complete")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        // Opens this book's chapter: the same owned deep link
                        // as the card. A control intent here would only open
                        // the app and route nowhere, so no intent runs.
                        if let link = deepLink {
                            Link(destination: link) {
                                Label("Continue Reading", systemImage: "play.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, .wS8)
                                    .padding(.vertical, 4)
                                    .background(Color.cfWidgetAccent, in: Capsule())
                            }
                            .accessibilityLabel("Continue reading \(snapshot.continueBookTitle ?? "your book")")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.wS16)
        .containerBackground(.background, for: .widget)
        .widgetURL(deepLink)
    }

    private var emptyState: some View {
        VStack(spacing: .wS8) {
            Image(systemName: "book.closed.fill")
                .font(.title)
                .foregroundStyle(Color.cfWidgetAccent.opacity(0.4))
            Text("Open ChapterFlow to start reading")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.wS16)
        .containerBackground(.background, for: .widget)
    }
}

// MARK: - Widget

struct ContinueReadingWidget: Widget {
    static let kind = "ContinueReadingWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: ContinueProvider()) { entry in
            // An unknown card is not "no book": it is unavailable, not the
            // empty state that says nothing is in progress.
            if entry.snapshot.isAccountDataAvailable, entry.snapshot.isContinueReadingKnown {
                ContinueMediumView(snapshot: entry.snapshot)
            } else {
                WidgetAccountDataUnavailableView()
            }
        }
        .configurationDisplayName("Continue Reading")
        .description("Pick up where you left off.")
        .supportedFamilies([.systemMedium])
        .contentMarginsDisabled()
    }
}

// MARK: - Previews

#Preview("Continue Reading — Active", as: .systemMedium) {
    ContinueReadingWidget()
} timeline: {
    ContinueEntry(date: .now, snapshot: .placeholder)
}

#Preview("Continue Reading — Empty", as: .systemMedium) {
    ContinueReadingWidget()
} timeline: {
    ContinueEntry(date: .now, snapshot: WidgetSnapshot(
        streakDays: 0, longestStreak: 0, streakShieldsHeld: 0,
        streakAtRisk: false, dueReviewCount: 0,
        dailyGoalMinutes: 20, goalProgressMinutes: 0, lastUpdated: .now
    ))
}

#Preview("Continue Reading — Dark", as: .systemMedium) {
    ContinueReadingWidget()
} timeline: {
    ContinueEntry(date: .now, snapshot: .placeholder)
}
