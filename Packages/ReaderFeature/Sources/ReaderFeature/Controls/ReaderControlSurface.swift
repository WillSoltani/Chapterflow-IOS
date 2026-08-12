import SwiftUI
import Models
import DesignSystem
import Persistence

/// The complete reader experience: content + auto-hiding controls.
///
/// Wraps the chapter content in either a continuous scroll view or a paginated
/// tab view, and overlays `ReaderToolbar` at the bottom. Tapping anywhere on
/// the content toggles the toolbar. In focus mode all chrome is hidden.
///
/// Depth and tone switches are instant — content is re-resolved from in-memory
/// variant data by `ChapterContentResolver`. Scroll position is preserved across
/// every switch using a block-index anchor.
///
/// Selections (depth and tone) are persisted per-book via `BookReadingPreferences`.
///
/// **Host-side chrome removal for focus mode:**
/// This view hides the toolbar and shows a tap-to-exit hint, but cannot reach
/// the navigation bar. Apply `.navigationBarHidden(model.isFocusModeActive)` and
/// `.statusBar(hidden: model.isFocusModeActive)` from the hosting navigation view.
public struct ReaderControlSurface: View {
    @State private var model: ReaderControlsModel
    @State private var paginatedPage = 0
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// When non-nil, highlights, notes, and bookmarks are enabled for this chapter.
    var annotationModel: AnnotationModel?

    /// When non-nil, enables the in-reader ToC and prev/next navigation.
    var navModel: ChapterNavModel?

    /// Creates the control surface for a chapter.
    ///
    /// - Parameters:
    ///   - chapter: The fully-loaded chapter with all `contentVariants`.
    ///   - bookId: Scopes per-book preference persistence.
    ///   - variantFamily: Determines the depth picker labels (EMH or PBC).
    ///   - preferences: Global reading preferences for appearance.
    ///   - store: Key-value store for per-book persistence.
    @MainActor
    public init(
        chapter: Chapter,
        bookId: String,
        variantFamily: VariantFamily,
        preferences: AppPreferences,
        store: KeyValueStore = KeyValueStore()
    ) {
        _model = State(initialValue: ReaderControlsModel(
            chapter: chapter,
            bookId: bookId,
            variantFamily: variantFamily,
            preferences: preferences,
            store: store
        ))
    }

    /// Creates the control surface from an externally-owned `ReaderControlsModel`.
    ///
    /// Use this initialiser when `ReaderModel` owns the controls model and needs
    /// to observe `readPercent` / `currentTopBlockIndex` for progress tracking.
    ///
    /// - Parameters:
    ///   - model: The externally-owned controls model.
    ///   - annotationModel: Optional annotation model. When non-nil, all blocks
    ///     support long-press highlights, notes, and bookmarks.
    ///   - navModel: Optional navigation model. When non-nil, enables the ToC and
    ///     prev/next chapter controls in the toolbar.
    @MainActor
    public init(
        model: ReaderControlsModel,
        annotationModel: AnnotationModel? = nil,
        navModel: ChapterNavModel? = nil
    ) {
        _model = State(initialValue: model)
        self.annotationModel = annotationModel
        self.navModel = navModel
    }

    public var body: some View {
        @Bindable var m = model
        let appearance = ReadingAppearance(preferences: model.preferences)

        ZStack(alignment: .bottom) {
            contentArea(appearance: appearance)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !model.isFocusModeActive else {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            model.toggleFocusMode()
                        }
                        return
                    }
                    withAnimation(.easeInOut(duration: 0.22)) {
                        model.toggleToolbar()
                    }
                }

            toolbarLayer
        }
        .ignoresSafeArea(edges: .bottom)
        // Changing how the chapter is presented must not change where in it the
        // reader is. The new presentation is seeked to the block the old one
        // last measured and re-measures from there, so a reader who switches to
        // pages half way down a chapter keeps the half they read. (A depth or
        // tone switch needs nothing here: `rebuildContent` already writes the
        // anchor, and both presentations consume the same one.)
        .onChange(of: model.readingMode) { _, _ in
            model.pendingScrollAnchor = model.currentTopBlockIndex
        }
        .sheet(isPresented: $m.isAppearancePanelPresented) {
            ReadingAppearancePanel(preferences: model.preferences)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(
            isPresented: Binding(
                get: { annotationModel?.isShowingNoteEditor ?? false },
                set: { annotationModel?.isShowingNoteEditor = $0 }
            )
        ) {
            if let ann = annotationModel {
                NoteEditorView(model: ann)
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
            }
        }
        .sheet(
            isPresented: Binding(
                get: { annotationModel?.isShowingAnnotationsList ?? false },
                set: { annotationModel?.isShowingAnnotationsList = $0 }
            )
        ) {
            if let ann = annotationModel {
                AnnotationsListView(model: ann, onJumpToBlock: { blockIndex in
                    model.pendingScrollAnchor = blockIndex
                })
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            }
        }
        // ToC sheet: shown on compact (iPhone). On regular (iPad) the sidebar in ReaderView shows instead.
        .sheet(
            isPresented: Binding(
                get: { (navModel?.isToCPresented ?? false) && horizontalSizeClass != .regular },
                set: { navModel?.isToCPresented = $0 }
            )
        ) {
            if let nav = navModel {
                TableOfContentsView(
                    model: nav,
                    currentReadPercent: model.readPercent,
                    isSheet: true
                )
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            }
        }
    }

    // MARK: - Content area

    @ViewBuilder
    private func contentArea(appearance: ReadingAppearance) -> some View {
        switch model.readingMode {
        case .scroll:
            scrollContent(appearance: appearance)
        case .paginate:
#if os(iOS)
            ReaderPaginatedView(
                blocks: model.blocks,
                pagination: model.pagination,
                currentPage: $paginatedPage,
                appearance: appearance,
                reportTopBlock: positionSink
            )
            // A seek reaches paginated reading as a page turn. Same anchor, same
            // four writers; `.task(id:)` rather than `.onChange` so an anchor
            // that is already set when this view is built — the saved-position
            // restore — is honoured instead of being missed.
            .task(id: model.pendingScrollAnchor) {
                guard let anchor = model.pendingScrollAnchor else { return }
                paginatedPage = model.pagination.page(containingBlock: anchor)
                model.clearPendingAnchor()
            }
#else
            scrollContent(appearance: appearance)
#endif
        }
    }

    private func scrollContent(appearance: ReadingAppearance) -> some View {
        ReaderScrollColumn(
            model: model,
            appearance: appearance,
            annotationModel: annotationModel,
            reportTopBlock: positionSink
        )
    }

    /// The reader's one position sink, handed to whichever presentation is on
    /// screen. Both of them measure a position; neither of them owns one.
    private var positionSink: (Int) -> Void {
        { [model] index in model.reportVisibleTopBlock(index) }
    }

    // MARK: - Toolbar layer

    @ViewBuilder
    private var toolbarLayer: some View {
        if model.isFocusModeActive {
            focusModeHint
        } else {
            if model.isToolbarVisible {
                ReaderToolbar(
                    model: model,
                    currentTopIndex: model.currentTopBlockIndex,
                    navModel: navModel
                )
                .transition(
                    reduceMotion
                        ? .opacity
                        : .move(edge: .bottom).combined(with: .opacity)
                )
            }
        }
    }

    // MARK: - Focus mode exit hint

    private var focusModeHint: some View {
        Button {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .easeInOut(duration: 0.3)) {
                model.toggleFocusMode()
            }
        } label: {
            Text("Tap to show controls")
                .font(.cfCaption2)
                .foregroundStyle(Color.cfTertiaryLabel)
                .padding(.bottom, .cfSpacing32)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show reader controls")
        .accessibilityHint("Exits focus mode")
    }
}
