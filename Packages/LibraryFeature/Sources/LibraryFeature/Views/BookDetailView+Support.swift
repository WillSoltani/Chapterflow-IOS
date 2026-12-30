import SwiftUI
import Models
import CoreKit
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

// MARK: - Save toolbar (extracted for file length)

extension BookDetailView {

    @ToolbarContentBuilder
    var saveToolbarButton: some ToolbarContent {
        if model.canToggleSaved {
            ToolbarItem(placement: .primaryAction) {
                let isSaved = model.isSaved ?? false
                Button {
                    performSave()
                } label: {
                    Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                        .foregroundStyle(isSaved ? Color.cfAccent : Color.cfContentSecondary)
                        .frame(minWidth: .cfIconLarge, minHeight: .cfIconLarge)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(isSaved ? "Remove from Saved" : "Save for later")
                .accessibilityValue(isSaved ? "Saved" : "Not saved")
                // The value shown is always the last one the server confirmed; a
                // failed refresh keeps it rather than hiding the control, and says
                // that it was not re-confirmed just now.
                .accessibilityHint(
                    model.savedRefreshError == nil ? "" : "Showing the last confirmed value"
                )
                .accessibilityIdentifier("book-detail-save-toggle")
            }
        }
    }
}

// MARK: - Share toolbar (CL-131)

extension BookDetailView {

    /// One tap shares the book: a `ShareLink`, so the system sheet presents
    /// itself (anchored on iPad) and VoiceOver activates it like any button.
    /// Drawn once the manifest names the book — before that there is nothing
    /// to share. The payload comes from ``BookSharePayload``, the one builder.
    @ToolbarContentBuilder
    var shareToolbarButton: some ToolbarContent {
        if let manifest = model.manifest,
           let payload = BookSharePayload(title: manifest.title, author: manifest.author) {
            ToolbarItem(placement: Self.sharePlacement) {
                BookShareLink(payload: payload) {
                    Image(systemName: "square.and.arrow.up")
                        .frame(minWidth: .cfIconLarge, minHeight: .cfIconLarge)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Share \(payload.title)")
                .accessibilityIdentifier("book-detail-share")
            }
        }
    }
}

extension BookDetailView {
    /// Trailing and pinned: a `.primaryAction` item may fold into the bar's
    /// "More" overflow at the 11-inch iPad's width, and Share is one tap.
    static var sharePlacement: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .primaryAction
        #endif
    }
}

// MARK: - Loading and terminal error states (extracted for file length)

extension BookDetailView {
    // MARK: - Loading (skeleton mirrors the hero + chapter layout — spec §State)

    var loadingView: some View {
        VStack(alignment: .center, spacing: Space.sm) {
            CFSkeleton(RoundedRectangle(cornerRadius: CFCornerRadius.cover, style: .continuous))
                .frame(width: 132, height: 132 * CFCoverMetrics.editorialAspect)
                .padding(.top, Space.xl)
            CFSkeleton().frame(width: 220, height: 26)
            CFSkeleton().frame(width: 140, height: 16)

            VStack(spacing: Space.sm) {
                ForEach(0..<5, id: \.self) { _ in
                    HStack(spacing: Space.sm) {
                        CFSkeleton(Circle()).frame(width: 28, height: 28)
                        CFSkeleton().frame(height: 16).frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(.horizontal, Space.md)
            .padding(.top, Space.xl)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityLabel("Loading book")
    }

    // MARK: - Error (human copy + retry, codes behind disclosure — spec §State)

    /// A recoverable failure offers a retry. A terminal one — the book itself is
    /// gone — offers the way back out instead of a retry that can never succeed.
    func errorView(_ error: UserFacingError) -> some View {
        CFErrorState(
            title: error.title,
            message: error.message,
            systemImage: error.recovery == .none ? "book.closed" : "exclamationmark.triangle",
            retryLabel: error.recovery == .none ? "Back to Library" : "Try Again",
            detail: errorDetail(error),
            retry: {
                if error.recovery == .none {
                    dismiss()
                } else {
                    Task { await model.fetch() }
                }
            }
        )
        .accessibilityIdentifier("book-detail-error-state")
    }

    private func errorDetail(_ error: UserFacingError) -> String {
        var lines = ["Support code: \(error.supportCode.rawValue)"]
        if let requestId = error.requestId {
            lines.append("Request reference: \(requestId)")
        }
        return lines.joined(separator: "\n")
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

#Preview("Finished — read again, saved") {
    NavigationStack {
        BookDetailView(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailCompletedAndSaved
        )
    }
}

#Preview("Book no longer available") {
    NavigationStack {
        BookDetailView(
            bookId: "b-deleted",
            repository: PreviewData.bookDetailMissing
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

// MARK: - Lane notices (extracted to keep BookDetailView under the length budget)

extension BookDetailView {

    // MARK: - Metadata refresh notice
    //
    // A failed refresh keeps the cached detail on screen; the notice explains
    // that what is shown may be out of date instead of replacing it.
    @ViewBuilder
    var metadataNotice: some View {
        if let error = model.metadataError {
            CFInlineStateView(
                state: CFInlineState(
                    kind: error.category == .connection ? .offline : .error,
                    title: error.title,
                    message: "Showing the last version we loaded. \(error.message)"
                ),
                retryAction: CFInlineRetryAction("Try Again") {
                    Task { await model.retryMetadata() }
                }
            )
            .accessibilityIdentifier("book-detail-metadata-notice")
        }
    }

    // MARK: - Private data notice
    @ViewBuilder
    var privateDataNotice: some View {
        if !model.isGuest {
            VStack(alignment: .leading, spacing: Space.sm) {
                privateStateRefreshNotice
                privateLaneNotice
            }
        }
    }

    /// A reading-state refresh failed over progress the server had already
    /// confirmed. The progress stays on screen and interactive; this only admits
    /// that it was not re-confirmed just now, and offers a lane-scoped retry
    /// (AGENTS §15).
    @ViewBuilder
    private var privateStateRefreshNotice: some View {
        if let error = model.privateStateRefreshError {
            CFInlineStateView(
                state: CFInlineState(
                    kind: error.category == .connection ? .offline : .error,
                    title: "Showing your last confirmed progress",
                    message: "We couldn't re-check your reading progress just now. \(error.message)"
                ),
                retryAction: CFInlineRetryAction("Try Again") {
                    Task { await model.retryPrivateState() }
                }
            )
            .accessibilityIdentifier("book-detail-private-state-stale-notice")
        }
    }

    @ViewBuilder
    private var privateLaneNotice: some View {
        Group {
            switch model.privateState {
            case .unavailable(let error):
                inlineErrorNotice(error) {
                    Task { await model.retryPrivateState() }
                }
            case .compatibilityUnknown:
                inlineErrorNotice(.compatibility) {
                    Task { await model.retryPrivateState() }
                }
            case .notStarted:
                switch model.entitlementState {
                case .unavailable(let error):
                    inlineErrorNotice(error) {
                        Task { await model.retryEntitlement() }
                    }
                case .leased(_, let error):
                    // Access is honored from the last verified authority. Say so —
                    // cached authority is never presented as freshly confirmed.
                    CFInlineStateView(
                        state: CFInlineState(
                            kind: error.category == .connection ? .offline : .error,
                            title: "Using your last confirmed access",
                            message: "We couldn't re-check your subscription just now. \(error.message)"
                        ),
                        retryAction: CFInlineRetryAction("Try Again") {
                            Task { await model.retryEntitlement() }
                        }
                    )
                    .accessibilityIdentifier("book-detail-entitlement-lease-notice")
                case .loading, .available, .notRequired:
                    EmptyView()
                }
            case .loading, .started:
                EmptyView()
            }
        }
    }

    /// The primary action failed or had nowhere to go.
    ///
    /// A gate this composition cannot route is NOT retryable, so the notice says
    /// exactly that and offers the one route that does exist — back to the
    /// library — instead of copy promising a "try again" with no control under it.
    @ViewBuilder
    func startErrorNotice(_ error: UserFacingError) -> some View {
        if model.isPrimaryActionRouteUnavailable {
            inlineErrorNotice(
                error,
                message: "ChapterFlow can't open that from this screen.",
                actionTitle: "Back to Library",
                onRetry: { dismiss() }
            )
            .accessibilityIdentifier("book-detail-route-unavailable-notice")
        } else if Self.startErrorOffersSupport(error) {
            // The copy names support, so the notice carries the way there.
            inlineErrorNotice(error, actionTitle: "Contact Support") {
                openURL(ChapterFlowWebLinks.support)
            }
        } else {
            inlineErrorNotice(error) {
                Task { await model.performPrimaryAction() }
            }
        }
    }

    /// Whether a refused start is one only support can help with: the check in
    /// front of a free book, which no retry can clear.
    static func startErrorOffersSupport(_ error: UserFacingError) -> Bool {
        error.category == .freeBookNotOpened || error.category == .emailNotVerified
    }

    /// Book Detail's spelling of the shared ``InlineFailureNotice``. The visual
    /// treatment, the copy rules and every accessibility identifier are the ones
    /// this screen already published; the body now lives in one component so the
    /// shelves surface a failed save in the identical treatment.
    func inlineErrorNotice(
        _ error: UserFacingError,
        message: String? = nil,
        actionTitle: String? = nil,
        onRetry: @escaping () -> Void
    ) -> some View {
        InlineFailureNotice(
            error: error,
            message: message,
            actionTitle: actionTitle,
            identifierPrefix: "book-detail-private-state",
            actionIdentifier: actionTitle == nil ? nil : "book-detail-notice-action",
            actionHint: actionTitle == nil
                ? "Retries only the unavailable account-backed information"
                : "",
            onRetry: onRetry
        )
    }
}
