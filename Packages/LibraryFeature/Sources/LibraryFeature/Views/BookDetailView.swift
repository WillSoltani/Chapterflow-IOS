import SwiftUI
import Models
import DesignSystem
import CoreKit
import Persistence
import AIFeature
#if canImport(UIKit)
import UIKit
#endif

/// The book detail screen.
///
/// Shows the hero (cover, title, author, categories), an overall progress ring,
/// a primary Start/Continue action, a depth & tone entry point, and the full
/// chapter list with per-chapter lock/complete/score state.
///
/// All gating is server-authoritative — this view never writes unlock state.
/// Navigation callbacks (`onOpenReader`, `onShowPaywall`) are injected from
/// `AppFeature` and default to no-ops until those features are wired.
public struct BookDetailView: View {
    // `internal` (not `private`) so the chapter-list view builders can live in
    // the companion `BookDetailView+Support.swift` extension (keeps this file
    // under the file-length budget).
    @State var model: BookDetailModel
    @State private var showAskSheet = false
    @State private var showPreferencesSheet = false
    @State private var askModel: AskTheBookModel?
    /// Fires the spec primary-action haptic (`Haptics.primaryConfirm`).
    @State private var startTick = 0
    /// Drives the cover entrance (Reduce Motion fallback for the cover→detail
    /// matched-geometry transition — see ``heroCover``).
    @State private var heroAppeared = false
    /// Shared-element namespace for the cover→detail transition seam.
    @Namespace private var coverNamespace

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let aiRepository: (any AIRepository)?
    private let preferences: AppPreferences
    private let store: KeyValueStore
    private let preferencesRepository: (any BookPreferencesRepository)?
    private let automaticallyFetch: Bool

    public init(
        bookId: String,
        repository: any BookDetailRepository,
        aiRepository: (any AIRepository)? = nil,
        preferences: AppPreferences = AppPreferences(),
        store: KeyValueStore = KeyValueStore(),
        preferencesRepository: (any BookPreferencesRepository)? = nil,
        downloadManager: DownloadManager? = nil,
        accountID: String? = nil,
        isGuest: Bool = false,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        onOpenReader: ((String, Int, VariantFamily) -> Void)? = nil,
        onShowPaywall: (() -> Void)? = nil,
        onSignInRequired: ((String, VariantFamily) -> Void)? = nil
    ) {
        let m = BookDetailModel(
            bookId: bookId,
            repository: repository,
            downloadManager: downloadManager,
            accountID: accountID,
            analytics: analytics,
            workPermit: workPermit
        )
        m.isGuest = isGuest
        m.onOpenReader = onOpenReader
        m.onShowPaywall = onShowPaywall
        m.onSignInRequired = onSignInRequired
        _model = State(initialValue: m)
        self.aiRepository = aiRepository
        self.preferences = preferences
        self.store = store
        self.preferencesRepository = preferencesRepository
        self.automaticallyFetch = true
    }

    /// Deterministic render-guard seam for an already-loaded model.
    init(model: BookDetailModel, automaticallyFetch: Bool = false) {
        _model = State(initialValue: model)
        self.aiRepository = nil
        self.preferences = AppPreferences()
        self.store = KeyValueStore()
        self.preferencesRepository = nil
        self.automaticallyFetch = automaticallyFetch
    }

    public var body: some View {
        contentView
            .navigationTitle(model.manifest?.title ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { askToolbarButton }
            .cfHaptic(.primaryConfirm, trigger: startTick)
            .sheet(isPresented: $showAskSheet) {
                if let askModel {
                    AskTheBookSheet(model: askModel)
                }
            }
            .sheet(isPresented: $showPreferencesSheet) {
                if let variantFamily = model.manifest?.variantFamily {
                    BookPreferencesSheet(
                        model: BookPreferencesModel(
                            bookId: model.bookId,
                            variantFamily: variantFamily,
                            store: store,
                            preferences: preferences,
                            repository: preferencesRepository
                        )
                    )
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                }
            }
            .task {
                guard automaticallyFetch else { return }
                await model.fetch()
            }
            .task(id: model.bookId) { await model.refreshDownloadState() }
    }

    // MARK: - Content
    @ViewBuilder
    private var contentView: some View {
        switch model.loadState {
        case .idle, .loading where model.manifest == nil:
            loadingView
        case .error(let msg):
            errorView(msg)
        default:
            loadedScrollView
        }
    }

    // MARK: - Loaded
    private var loadedScrollView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                heroSection
                statsSection
                    .padding(.horizontal, .cfSpacing16)
                    .padding(.top, .cfSpacing16)
                privateDataNotice
                    .padding(.horizontal, .cfSpacing16)
                    .padding(.top, .cfSpacing16)
                primaryActionSection
                    .padding(.top, .cfSpacing20)
                if let error = model.startError {
                    inlineErrorNotice(error) {
                        Task { await model.performPrimaryAction() }
                    }
                    .padding(.horizontal, .cfSpacing16)
                    .padding(.top, .cfSpacing12)
                }
                downloadSection
                    .padding(.horizontal, .cfSpacing16)
                    .padding(.top, .cfSpacing12)
                depthToneRow
                    .padding(.top, .cfSpacing16)
                chapterListSection
                    .padding(.top, .cfSpacing8)
            }
            .padding(.bottom, .cfSpacing40)
        }
    }

    // MARK: - Hero
    private var heroSection: some View {
        VStack(alignment: .center, spacing: Space.sm) {
            if let manifest = model.manifest {
                heroCover(manifest)

                // Book title — display-scale serif per spec §Typography.
                Text(manifest.title)
                    .cfTextStyle(.display, serif: true)
                    .foregroundStyle(Color.cfContentPrimary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Space.xl)

                Text(manifest.author)
                    .cfTextStyle(.subhead)
                    .foregroundStyle(Color.cfContentSecondary)

                if !manifest.categories.isEmpty {
                    categoryPills(manifest.categories)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Space.md)
    }

    /// The hero cover with the cover→detail transition seam prepared: it carries
    /// a `matchedGeometryEffect` id in `coverNamespace` (the shared-element hook a
    /// future Discover→Detail wire in AppFeature drives with `Motion.standard`),
    /// and an opacity+scale 0.96→1.0 entrance that is the spec Reduce Motion
    /// fallback (collapses to a cross-fade when Reduce Motion is on).
    @ViewBuilder
    private func heroCover(_ manifest: BookManifest) -> some View {
        BookCoverView(
            cover: manifest.cover,
            coverImageURL: manifest.coverImageURL,
            size: 132,
            aspect: CFCoverMetrics.editorialAspect
        )
        .matchedGeometryEffect(id: "book-cover-\(model.bookId)", in: coverNamespace)
        .cfCardShadow()
        .scaleEffect(heroAppeared || reduceMotion ? 1.0 : 0.96)
        .opacity(heroAppeared || reduceMotion ? 1.0 : 0.0)
        .padding(.top, Space.xl)
        .onAppear {
            guard !reduceMotion else { heroAppeared = true; return }
            withAnimation(Motion.standard) { heroAppeared = true }
        }
    }

    private func categoryPills(_ categories: [String]) -> some View {
        HStack(spacing: Space.xs) {
            ForEach(categories, id: \.self) { category in
                Text(category)
                    .cfTextStyle(.caption)
                    .padding(.horizontal, Space.xs)
                    .padding(.vertical, Space.xxs)
                    .background(Capsule().fill(Color.cfSecondaryFill))
                    .foregroundStyle(Color.cfContentSecondary)
            }
        }
    }

    // MARK: - Stats
    private var statsSection: some View {
        HStack(spacing: .cfSpacing20) {
            progressSummary

            Divider().frame(height: 32)

            HStack(spacing: .cfSpacing8) {
                Image(systemName: "clock")
                    .foregroundStyle(Color.cfSecondaryLabel)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(model.totalReadingMinutes) min")
                        .font(.cfSubheadline)
                        .foregroundStyle(Color.cfLabel)
                    Text("reading time")
                        .font(.cfCaption2)
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
            }

            Spacer()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(statsAccessibilityLabel)
    }

    @ViewBuilder
    private var progressSummary: some View {
        if model.hasAuthoritativeProgress {
            HStack(spacing: .cfSpacing8) {
                ProgressRingView(progress: model.progressFraction, size: 36, lineWidth: 3.5)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(model.completedChapterCount) of \(model.totalChapters)")
                        .font(.cfSubheadline)
                        .foregroundStyle(Color.cfLabel)
                    Text("chapters")
                        .font(.cfCaption2)
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
            }
        } else {
            HStack(spacing: .cfSpacing8) {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(progressUnavailableLabel)
                        .font(.cfSubheadline)
                        .foregroundStyle(Color.cfLabel)
                    Text("reading progress")
                        .font(.cfCaption2)
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
            }
        }
    }

    private var progressUnavailableLabel: String {
        if case .loading = model.privateState { return "Loading"
        }
        return "Unavailable"
    }

    private var statsAccessibilityLabel: String {
        if model.hasAuthoritativeProgress {
            return "\(model.completedChapterCount) of \(model.totalChapters) chapters completed. " +
                "\(model.totalReadingMinutes) minutes total reading time."
        }
        return "Reading progress \(progressUnavailableLabel.lowercased()). " +
            "\(model.totalReadingMinutes) minutes total reading time."
    }

    // MARK: - Primary action
    private var primaryActionSection: some View {
        Button {
            startTick &+= 1
            Task { await model.performPrimaryAction() }
        } label: {
            HStack {
                if model.isStarting {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .scaleEffect(0.8)
                } else {
                    Text(primaryActionLabel)
                        .cfTextStyle(.headline)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: .cfIconLarge + Space.xxs)
            .background(primaryActionBackground, in: RoundedRectangle(cornerRadius: CFCornerRadius.control, style: .continuous))
            .foregroundStyle(primaryActionForeground)
        }
        .disabled(model.primaryAction == .disabled || model.isStarting)
        .padding(.horizontal, Space.md)
        .accessibilityLabel(primaryActionLabel)
    }

    private var primaryActionLabel: String {
        switch model.primaryAction {
        case .startReading:    return "Start Reading"
        case .continueReading: return "Continue Reading"
        case .showPaywall:     return "Unlock Book"
        case .signInRequired:  return "Sign in to Read"
        case .disabled:        return disabledPrimaryActionLabel
        }
    }

    private var disabledPrimaryActionLabel: String {
        switch model.privateState {
        case .loading:
            return "Loading Reading Status…"
        case .unavailable, .compatibilityUnknown:
            return "Reading Status Unavailable"
        case .notStarted:
            switch model.entitlementState {
            case .loading:
                return "Checking Access…"
            case .unavailable:
                return "Access Unavailable"
            case .available, .notRequired:
                return "Reading Unavailable"
            }
        case .started:
            return "Reading Unavailable"
        }
    }

    private var primaryActionBackground: some ShapeStyle {
        switch model.primaryAction {
        case .showPaywall:    return AnyShapeStyle(Color.cfAccent.opacity(0.15))
        case .signInRequired: return AnyShapeStyle(Color.cfAccent)
        default:              return AnyShapeStyle(Color.cfAccent)
        }
    }

    private var primaryActionForeground: Color {
        switch model.primaryAction {
        case .showPaywall: return Color.cfAccent
        default:           return Color.white
        }
    }

    // MARK: - Download
    private var downloadSection: some View {
        BookDownloadButton(
            state: model.downloadState,
            canStartDownload: model.hasAuthoritativeStartedState,
            onDownload: { model.startDownload() },
            onCancel: { model.cancelDownload() },
            onDelete: { model.deleteDownload() }
        )
    }

    // MARK: - Private data notice
    @ViewBuilder
    private var privateDataNotice: some View {
        if !model.isGuest {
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
                if case .unavailable(let error) = model.entitlementState {
                    inlineErrorNotice(error) {
                        Task { await model.retryEntitlement() }
                    }
                }
            case .loading, .started:
                EmptyView()
            }
        }
    }

    private func inlineErrorNotice(
        _ error: UserFacingError,
        onRetry: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.cfStateWarning)
                    .accessibilityHidden(true)
                Text(error.title)
                    .cfTextStyle(.headline)
                    .foregroundStyle(Color.cfContentPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("book-detail-private-state-heading")
            }

            Text(error.message)
                .cfTextStyle(.callout)
                .foregroundStyle(Color.cfContentSecondary)

            VStack(alignment: .leading, spacing: Space.xxs / 2) {
                Text("Support code: \(error.supportCode.rawValue)")
                if let requestId = error.requestId {
                    Text("Request reference: \(requestId)")
                }
            }
            .font(.cf(.footnote).monospaced())
            .foregroundStyle(Color.cfContentSecondary)
            .textSelection(.enabled)
            .accessibilityIdentifier("book-detail-private-state-support")

            if error.recovery == .retry {
                Button("Try Again", action: onRetry)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(Color.cfAccent)
                    .accessibilityHint("Retries only the unavailable account-backed information")
                    .accessibilityIdentifier("book-detail-private-state-retry")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Space.md)
        .background(Color.cfSecondaryFill, in: RoundedRectangle(cornerRadius: CFCornerRadius.control))
    }

    // MARK: - Depth & Tone entry point
    private var depthToneRow: some View {
        VStack(spacing: 0) {
            Divider().padding(.leading, .cfSpacing16)
            Button {
                triggerSelectionHaptic()
                showPreferencesSheet = true
            } label: {
                HStack {
                    Label("Reading Preferences", systemImage: "slider.horizontal.3")
                        .font(.cfSubheadline)
                        .foregroundStyle(Color.cfLabel)
                    Spacer()
                    if let manifest = model.manifest {
                        Text(manifest.variantFamily.displayName)
                            .font(.cfCaption)
                            .foregroundStyle(Color.cfSecondaryLabel)
                    }
                    Image(systemName: "chevron.right")
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfTertiaryLabel)
                }
                .padding(.horizontal, .cfSpacing16)
                .padding(.vertical, .cfSpacing14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open reading preferences")
            Divider().padding(.leading, .cfSpacing16)
        }
    }

    // MARK: - Loading (skeleton mirrors the hero + chapter layout — spec §State)

    private var loadingView: some View {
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

    private func errorView(_ error: UserFacingError) -> some View {
        CFErrorState(
            title: error.title,
            message: error.message,
            detail: errorDetail(error),
            retry: { Task { await model.fetch() } }
        )
    }

    private func errorDetail(_ error: UserFacingError) -> String {
        var lines = ["Support code: \(error.supportCode.rawValue)"]
        if let requestId = error.requestId {
            lines.append("Request reference: \(requestId)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Ask the book toolbar

    @ToolbarContentBuilder
    private var askToolbarButton: some ToolbarContent {
        if aiRepository != nil {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    presentAskSheet(selectionContext: nil)
                } label: {
                    Label("Ask", systemImage: "sparkles")
                }
                .accessibilityLabel("Ask the book a question")
            }
        }
    }

    private func presentAskSheet(selectionContext: String?) {
        guard let aiRepository else { return }
        let am = AskTheBookModel(
            bookId: model.bookId,
            repository: aiRepository,
            selectionContext: selectionContext
        )
        am.onJumpToChapter = { chapterNumber in
            showAskSheet = false
            model.onOpenReader?(model.bookId, chapterNumber, model.manifest?.variantFamily ?? .emh)
        }
        askModel = am
        showAskSheet = true
    }

}
