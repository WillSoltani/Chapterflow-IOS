import SwiftUI
import Models
import DesignSystem
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Chapter list (extracted to keep BookDetailView under the length budget)

extension BookDetailView {
    @ViewBuilder
    var chapterListSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Chapters")
                .cfTextStyle(.title)
                .foregroundStyle(Color.cfContentPrimary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, Space.md)
                .padding(.bottom, Space.xs)

            if let chapters = model.manifest?.chapters {
                ForEach(chapters) { chapter in
                    Divider().padding(.leading, Space.md)
                    if model.hasAuthoritativeStartedState {
                        ChapterRowView(
                            chapter: chapter,
                            isUnlocked: model.isUnlocked(chapter),
                            isCompleted: model.isCompleted(chapter),
                            score: model.score(chapter),
                            applicationState: model.applicationState(chapter),
                            lockReason: model.lockReason(chapter),
                            onTap: {
                                triggerSelectionHaptic()
                                model.tapChapter(chapter)
                            }
                        )
                        .padding(.horizontal, Space.md)
                    } else {
                        chapterOutlineRow(chapter)
                            .padding(.horizontal, Space.md)
                    }
                }
                Divider().padding(.leading, Space.md)
            }
        }
    }

    private func chapterOutlineRow(_ chapter: BookManifestChapter) -> some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Text("\(chapter.number)")
                .cfTextStyle(.caption)
                .foregroundStyle(Color.cfContentSecondary)
                .frame(width: 28, height: 28)
                .background(Color.cfSecondaryFill, in: Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(chapter.title)
                    .cfTextStyle(.subhead)
                    .foregroundStyle(Color.cfContentPrimary)
                    .multilineTextAlignment(.leading)
                Label("\(chapter.readingTimeMinutes) min", systemImage: "clock")
                    .cfTextStyle(.caption)
                    .foregroundStyle(Color.cfContentTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Space.sm)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Chapter \(chapter.number): \(chapter.title). " +
            "\(chapter.readingTimeMinutes) minutes. \(chapterOutlineStatus)"
        )
    }

    private var chapterOutlineStatus: String {
        if model.isGuest { return "Sign in to check access." }
        switch model.privateState {
        case .notStarted:
            return "Start this book to check access."
        case .loading:
            return "Reading status is loading."
        case .unavailable, .compatibilityUnknown:
            return "Reading status is unavailable."
        case .started:
            return ""
        }
    }
}

@MainActor
func triggerSelectionHaptic() {
    #if canImport(UIKit)
    UISelectionFeedbackGenerator().selectionChanged()
    #endif
}

extension VariantFamily {
    var displayName: String {
        switch self {
        case .emh: return "Easy · Medium · Hard"
        case .pbc: return "Precise · Balanced · Challenging"
        case .unknown: return "Custom"
        }
    }
}

extension CGFloat {
    static let cfSpacing14: CGFloat = 14
}

#if DEBUG
#Preview("Guest — browsing (sign in to read)") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailFreeLocked,
            isGuest: true
        )
    }
}

#Preview("Guest — dark mode") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailFreeLocked,
            isGuest: true
        )
    }
    .preferredColorScheme(.dark)
}

#Preview("Guest — XXL text") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailFreeLocked,
            isGuest: true
        )
    }
    .dynamicTypeSize(.accessibility3)
}

#Preview("Free — locked (paywall)") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailFreeLocked
        )
    }
}

#Preview("In-progress") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailInProgress
        )
    }
}

#Preview("Completed") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailCompleted
        )
    }
}

#Preview("Private reading status unavailable") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailStateUnavailable
        )
    }
}

#Preview("Compatibility-unknown reading status") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailCompatibilityUnknown
        )
    }
}

#Preview("Dark mode — in-progress") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailInProgress
        )
    }
    .preferredColorScheme(.dark)
}

#Preview("XXL text") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailInProgress
        )
    }
    .dynamicTypeSize(.accessibility3)
}
#endif
