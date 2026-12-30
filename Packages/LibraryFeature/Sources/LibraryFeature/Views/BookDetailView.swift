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
    @State private var showPreferencesSheet = false
    /// The presented Ask sheet's model. The sheet is bound to it (`sheet(item:)`),
    /// so Ask cannot present without its model (CL-122).
    @State private var askModel: AskTheBookModel?
    /// The Ask sheet's way forward after a 403 `book_not_accessible` (V8-01), held
    /// until the sheet has dismissed.
    @State private var askHandOff: AskAccessRoute.Kind?
    /// Fires the spec primary-action haptic (`Haptics.primaryConfirm`).
    @State private var startTick = 0
    /// Drives the cover entrance (Reduce Motion fallback for the cover→detail
    /// matched-geometry transition — see ``heroCover``).
    @State private var heroAppeared = false
    /// Shared-element namespace for the cover→detail transition seam.
    @Namespace private var coverNamespace

    /// Fires the bookmark haptic (`Haptics.bookmarkPlaced`) on an accepted save.
    @State var saveTick = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) var dismiss
    @Environment(\.openURL) var openURL
    /// The served kill switches (OD-19): Ask's toolbar entry reads `ai_tutor`.
    @Environment(\.featureFlags) private var featureFlags
    /// The book-titled paywall the shell set once (CL-169); handed to the model.
    @Environment(\.bookPaywall) private var bookPaywall

    private let aiRepository: (any AIRepository)?
    private let preferences: AppPreferences
    private let store: KeyValueStore
    private let automaticallyFetch: Bool

    public init(
        bookId: String,
        repository: any BookDetailRepository,
        savedBooks: SavedBooksStore? = nil,
        aiRepository: (any AIRepository)? = nil,
        preferences: AppPreferences = AppPreferences(),
        store: KeyValueStore = KeyValueStore(),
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
            // The saved lane is owned by the shelves' store, never by a second
            // Book Detail copy of the same server fact.
            savedBooks: isGuest ? nil : savedBooks,
            downloadManager: downloadManager,
            accountID: accountID,
            analytics: analytics,
            workPermit: workPermit,
            // The ENT-02 lease sidecar lives in the same account-scoped store the
            // app's entitlement authority writes, so this screen reads the same
            // authority rather than inventing a second one.
            entitlementLease: .accountScoped(store: store)
        )
        m.isGuest = isGuest
        m.onOpenReader = onOpenReader
        m.onShowPaywall = onShowPaywall
        m.onSignInRequired = onSignInRequired
        _model = State(initialValue: m)
        self.aiRepository = aiRepository
        self.preferences = preferences
        self.store = store
        self.automaticallyFetch = true
    }

    /// Deterministic render-guard seam for an already-loaded model.
    init(model: BookDetailModel, automaticallyFetch: Bool = false) {
        _model = State(initialValue: model)
        self.aiRepository = nil
        self.preferences = AppPreferences()
        self.store = KeyValueStore()
        self.automaticallyFetch = automaticallyFetch
    }

    // MARK: - Save

    /// Runs the save write and plays the confirm haptic only once the server has
    /// taken it. The bookmark still flips on the tap — optimism is not the
    /// problem; a haptic that celebrates a write about to fail is (AGENTS §14
    /// "success follows real success"). The failure itself is surfaced by
    /// ``BookDetailModel/saveError``, in the same notice the shelves now use.
    func performSave() {
        Task {
            let outcome = await model.toggleSaved()
            if outcome.playsSaveConfirmationHaptic { saveTick &+= 1 }
        }
    }

    public var body: some View {
        contentView
            .navigationTitle(model.manifest?.title ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { shareToolbarButton }
            .toolbar { saveToolbarButton }
            .toolbar { askToolbarButton }
            .cfHaptic(.primaryConfirm, trigger: startTick)
            .cfHaptic(.bookmarkPlaced, trigger: saveTick)
            .sheet(item: $askModel, onDismiss: runAskHandOff) { askModel in
                AskTheBookSheet(model: askModel)
            }
            .sheet(isPresented: $showPreferencesSheet) {
                if let variantFamily = model.manifest?.variantFamily {
                    BookPreferencesSheet(
                        model: BookPreferencesModel(
                            bookId: model.bookId,
                            variantFamily: variantFamily,
                            store: store,
                            preferences: preferences
                        )
                    )
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                }
            }
            .onAppear { model.bookPaywall = bookPaywall }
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
                metadataNotice
                    .padding(.horizontal, .cfSpacing16)
                    .padding(.top, .cfSpacing16)
                statsSection
                    .padding(.horizontal, .cfSpacing16)
                    .padding(.top, .cfSpacing16)
                privateDataNotice
                    .padding(.horizontal, .cfSpacing16)
                    .padding(.top, .cfSpacing16)
                primaryActionSection
                    .padding(.top, .cfSpacing20)
                if let error = model.startError {
                    startErrorNotice(error)
                        .padding(.horizontal, .cfSpacing16)
                        .padding(.top, .cfSpacing12)
                }
                if let error = model.saveError {
                    inlineErrorNotice(error) { performSave() }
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
        BookDetailCategoryPills(categories: categories)
    }

    // MARK: - Stats
    private var statsSection: some View {
        BookDetailStatsRow {
            progressSummary
        } readingTime: {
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
        .accessibilityHint(primaryActionHint ?? "")
        .accessibilityIdentifier("book-detail-primary-action")
    }

    private var primaryActionLabel: String {
        switch model.primaryAction {
        case .startReading:    return "Start Reading"
        case .continueReading: return "Continue Reading"
        case .reread:          return "Read Again"
        case .showPaywall:     return "Unlock Book"
        case .signInRequired:  return "Sign in to Read"
        case .disabled:        return disabledPrimaryActionLabel
        }
    }

    /// Spoken alongside the label so VoiceOver users hear where the action goes
    /// before they trigger it.
    private var primaryActionHint: String? {
        switch model.primaryAction {
        case .continueReading:
            return "Resumes at chapter \(model.primaryActionChapterNumber)"
        case .reread:
            return "You finished this book. Opens chapter \(model.primaryActionChapterNumber) again"
        case .showPaywall:
            return "Opens the subscription options for this book"
        case .signInRequired, .startReading, .disabled:
            return nil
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
            // `.unavailable` no longer disables the action — it routes to the
            // paywall — so only the still-loading lane can reach this label.
            case .available, .leased, .unavailable, .notRequired:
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

    // MARK: - Ask the book toolbar

    /// Whether Book Detail draws its Ask entry: an Ask destination, and the
    /// served `ai_tutor` kill switch not false (OD-19).
    static func offersAsk(hasRepository: Bool, flags: FeatureFlags) -> Bool {
        hasRepository && flags.isEnabled(.aiTutor)
    }

    @ToolbarContentBuilder
    private var askToolbarButton: some ToolbarContent {
        if Self.offersAsk(hasRepository: aiRepository != nil, flags: featureFlags) {
            // Hidden only where the server's refusal is known (V8-01).
            if model.offersAskForAccess {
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
    }

    /// The one Book Detail Ask entry point (OD-19): presents the sheet by setting
    /// its model, which is the sheet's identity.
    private func presentAskSheet(selectionContext: String?) {
        guard let aiRepository else { return }
        let am = Self.makeAskModel(
            bookId: model.bookId,
            manifest: model.manifest,
            repository: aiRepository,
            selectionContext: selectionContext
        )
        am.onJumpToChapter = { chapterNumber in
            askModel = nil
            model.onOpenReader?(model.bookId, chapterNumber, model.manifest?.variantFamily ?? .emh)
        }
        // Read when a 403 `book_not_accessible` arrives; the tap only records the hand-off.
        am.accessRoute = {
            model.askAccessKind.map { kind in AskAccessRoute(kind: kind) { askHandOff = kind } }
        }
        askModel = am
    }

    /// Runs the Ask sheet's way forward (start or unlock) once the sheet has dismissed.
    private func runAskHandOff() {
        guard let kind = askHandOff else { return }
        askHandOff = nil
        Task { await model.performAskHandOff(kind) }
    }

    /// Book Detail's Ask model: the book's title and chapter count from the
    /// manifest (citation chips stay in range; an unknown count bounds nothing,
    /// it is never read as zero), and the account repository, whose container
    /// keeps the thread in the account store. `internal` for tests.
    static func makeAskModel(
        bookId: String,
        manifest: BookManifest?,
        repository: any AIRepository,
        selectionContext: String?
    ) -> AskTheBookModel {
        AskTheBookModel(
            bookId: bookId,
            bookTitle: manifest?.title,
            repository: repository,
            selectionContext: selectionContext,
            chapterCount: manifest?.chapterCount
                ?? manifest.flatMap { $0.chapters.isEmpty ? nil : $0.chapters.count }
        )
    }

}

struct BookDetailStatsRow<Progress: View, ReadingTime: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ViewBuilder var progress: () -> Progress
    @ViewBuilder var readingTime: () -> ReadingTime

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: .cfSpacing12) {
                progress()
                Divider()
                readingTime()
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(spacing: .cfSpacing20) {
                progress()
                Divider().frame(height: .cfSpacing32)
                readingTime()
                Spacer()
            }
        }
    }
}

struct BookDetailCategoryPills: View {
    let categories: [String]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            pills
            ScrollView(.horizontal) { pills }
        }
    }

    private var pills: some View {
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
        .fixedSize(horizontal: true, vertical: false)
    }
}
