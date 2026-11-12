import SwiftUI
import Models
import DesignSystem
import Persistence

/// The complete reader experience: content + auto-hiding controls.
///
/// Wraps the chapter content in either a continuous scroll view or a paginated
/// tab view, and overlays `ReaderToolbar` at the bottom. A tap on the middle of
/// the page enters immersion and a tap on either side band toggles the toolbar
/// alone (``ReaderTapZone`` / ``ReaderTapAction``); from inside immersion every
/// tap comes back out.
///
/// Depth and tone switches are instant — content is re-resolved from in-memory
/// variant data by `ChapterContentResolver`. Scroll position is preserved across
/// every switch using a block-index anchor.
///
/// Selections (depth and tone) are persisted per-book via `BookReadingPreferences`.
///
/// **Host-side chrome removal for focus mode:**
/// This view owns only the toolbar and the tap-to-exit hint. The rest of the
/// reader's chrome is out of its reach, and the host is what makes immersion
/// mean what DESIGN_LANGUAGE_SPEC §Reader says it means:
/// `.navigationBarHidden(model.isFocusModeActive)` and
/// `.statusBar(hidden: model.isFocusModeActive)` for the system bars, and — in
/// `ReaderView` — the progress chrome (``ReaderProgressHeader``) and the
/// chapter-end panel (`ChapterEndCTA`). A host that applies only the first two
/// ships an immersion that leaves the progress line on the page, which is what
/// this reader did until WP-READER-03 round 3.
public struct ReaderControlSurface: View {
    @State private var model: ReaderControlsModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The reading column's width, for ``ReaderTapZone``.
    ///
    /// Written from `onGeometryChange` on the content area, which fires on a
    /// *width* change — a rotation, a split-view resize — and not on scrolling.
    /// That distinction is the whole point: a `@State` written from the column's
    /// scroll geometry rebuilds this non-lazy column on every frame of every
    /// move (`READER-CLOSE-WEDGE`, docs/PerfBudget.md). A width changes when the
    /// window does, which is exactly when a rebuild is correct anyway.
    @State private var columnWidth: CGFloat = 0
    /// Bumped on every measured width change; restarts the settle timer.
    @State private var widthSettleTick = 0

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
        let appearance = ReadingAppearance(
            preferences: model.preferences,
            typeface: model.typography.typeface
        )

        ZStack(alignment: .bottom) {
            contentArea(appearance: appearance)
                .contentShape(Rectangle())
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { oldWidth, width in
                    columnWidth = width
                    // A width change re-flows the chapter under the reader; hold
                    // the block measured before it (Invariant 8). The sidebar
                    // hands the change off earlier, from `ReaderView`.
                    model.columnWidthDidChange(from: oldWidth, to: width)
                    widthSettleTick &+= 1
                }
                .task(id: widthSettleTick) {
                    guard widthSettleTick > 0 else { return }
                    try? await Task.sleep(for: ReaderWidthChangeTiming.settle)
                    model.columnWidthDidSettle()
                }
                // Tap-centre is immersion; the side bands toggle the toolbar
                // only — and while chrome is hidden every tap brings it back, so
                // a reader in immersion is never left with no way out
                // (``ReaderTapAction``). The rule lives in ``ReaderTapZone`` /
                // ``ReaderTapAction`` so it is graded without a rendered column;
                // this is only where it is applied.
                .onTapGesture(coordinateSpace: .local) { location in
                    withAnimation(ReaderMotion.chrome(reduceMotion: reduceMotion)) {
                        _ = model.handleReadingSurfaceTap(
                            atX: location.x,
                            columnWidth: columnWidth
                        )
                    }
                }
                // The tap above is a coordinate (centre vs side band), which
                // VoiceOver cannot aim. These are its named equivalents: the
                // same two model methods, and the state they leave behind as
                // the column's value (CL-058).
                .accessibilityValue(readingChromeState)
                .accessibilityAction(named: ReaderColumnAccessibilityAction.focusMode.name(for: model)) {
                    performColumnAction(.focusMode)
                }
                .accessibilityAction(named: ReaderColumnAccessibilityAction.toolbar.name(for: model)) {
                    performColumnAction(.toolbar)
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
            ReadingAppearancePanel(
                preferences: model.preferences,
                typography: model.typography
            )
                // `.large` as well as `.medium` since WP-READER-03 added the
                // typeface control: at an accessibility text size the panel is
                // taller than a medium sheet, and a detent that cannot grow
                // clips the last control rather than shrinking it.
                .presentationDetents([.medium, .large])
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
                content: paginatedContent(appearance: appearance),
                currentPage: pageSelection,
                reportPageOnScreen: reportPageOnScreen
            )
            // The wash's two seconds and its column identifier, in the same 1 pt
            // leaf the scrolling column uses — pages wash too (CL-013, CL-082).
            .overlay(alignment: .topLeading) { ReaderCitationWashState(model: model) }
            // A seek reaches paginated reading as a page turn. Same anchor, same
            // four writers; `.task(id:)` rather than `.onChange` so an anchor
            // that is already set when this view is built — the saved-position
            // restore — is honoured instead of being missed.
            .task(id: model.pendingScrollAnchor) { seekPaginatedReadingToPendingAnchor() }
            // Pages filter highlights by depth and tone exactly as the column
            // does, so a switch made while paging re-filters them here too.
            .onChange(of: model.selectedVariant.rawValue) { _, vk in
                annotationModel?.updateVariantTone(variant: vk, tone: model.selectedTone.rawValue)
            }
            .onChange(of: model.selectedTone.rawValue) { _, tk in
                annotationModel?.updateVariantTone(variant: model.selectedVariant.rawValue, tone: tk)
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

    /// What paginated reading builds each page from: the annotation model, the
    /// cross-variant switch and the **live** wash source the scrolling column
    /// gets, with chapter-absolute indices (``ReaderPageContent``, CL-013).
    ///
    /// Built here on every platform, rather than inside the iOS-only pager, so
    /// the macOS lane can prove a page carries all three.
    func paginatedContent(appearance: ReadingAppearance) -> ReaderPageContent {
        ReaderPageContent(
            blocks: model.blocks,
            pagination: model.pagination,
            appearance: appearance,
            annotationModel: annotationModel,
            switchToVariantTone: { [model] vk, tk in
                model.switchVariant(VariantKey(rawValue: vk), currentTopIndex: model.currentTopBlockIndex)
                model.switchTone(ToneKey(rawValue: tk), currentTopIndex: model.currentTopBlockIndex)
            },
            wash: .live(model)
        )
    }

    /// The reader's one position sink, handed to whichever presentation is on
    /// screen. Both of them measure a position; neither of them owns one.
    private var positionSink: (Int) -> Void {
        { [model] index in model.reportVisibleTopBlock(index) }
    }

    // MARK: - Paginated reading's position

    /// The pager's selection, and `TabView`'s own report of a turn it performed.
    ///
    /// The only writer of this setter in production is `TabView`, which writes
    /// its selection *after* a swipe has carried the reader — so the write is a
    /// measurement of a page already on screen, and reporting from it is honest.
    /// A seek deliberately does not come through here (see
    /// ``seekPaginatedReadingToPendingAnchor()``): a selection the app writes
    /// itself is a request the pager may not adopt, and publishing it would put
    /// the reader somewhere they are not.
    ///
    /// The reported block is the page's **first** block: the block at the top of
    /// the page now on screen. A page taller than the screen scrolls inside
    /// itself and that further movement is not measured here, so the reported
    /// position is a floor the reader has demonstrably reached and never an
    /// estimate of how much of the page they went on to read.
    var pageSelection: Binding<Int> {
        Binding(
            get: { [model] in model.selectedPage },
            set: { page in
                model.selectedPage = page
                reportPageOnScreen(page)
            }
        )
    }

    /// Records the page paginated reading has actually rendered.
    ///
    /// Handed to ``ReaderPaginatedView``, which calls it from each page's own
    /// rendered frame (``ReaderVisiblePageProbe``), and used by ``pageSelection``
    /// for the turn `TabView` reports itself. Both are measurements of a page in
    /// front of the reader, both land in the one sink, and the sink ignores a
    /// value it already holds — so the two can corroborate a swipe without
    /// double-counting it, and a programmatic turn is still reported by the
    /// first of them alone.
    func reportPageOnScreen(_ page: Int) {
        positionSink(model.pagination.firstBlockIndex(ofPage: page))
    }

    /// Turns a pending seek into a page turn — and reports nothing.
    ///
    /// The anchor is a block index — the one currency every seek in the app
    /// speaks — and ``ReaderPagination`` is the only thing that knows which page
    /// holds it. Asking for that page is all this does. `TabView` does not write
    /// a programmatic selection back, and it is not guaranteed to adopt one
    /// either (a selection written in the same update the pager is built, or
    /// while a swipe is in flight, can be ignored), so the position that follows
    /// comes from ``ReaderVisiblePageProbe`` measuring the page that ends up in
    /// front of the reader. A scrubber drag, a jump to a note, a depth switch and
    /// a saved-position restore therefore bank in paginated mode too — when, and
    /// only when, the page they asked for is the page the reader is looking at.
    func seekPaginatedReadingToPendingAnchor() {
        guard let anchor = model.pendingScrollAnchor else { return }
        model.selectedPage = model.pagination.page(containingBlock: anchor)
        model.clearPendingAnchor()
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

    /// What the reading column says about the chrome: immersion, or whether the
    /// reader's controls are showing.
    private var readingChromeState: Text {
        if model.isFocusModeActive { return Text("Focus mode on") }
        return model.isToolbarVisible ? Text("Reader controls shown") : Text("Reader controls hidden")
    }

    private func performColumnAction(_ action: ReaderColumnAccessibilityAction) {
        withAnimation(ReaderMotion.chrome(reduceMotion: reduceMotion)) { action.perform(on: model) }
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

// MARK: - VoiceOver equivalents of the coordinate tap (CL-058)

/// The reading column's named accessibility actions: what a centre tap and a
/// side-band tap do (``ReaderTapAction``), offered to VoiceOver by name because
/// a coordinate cannot be aimed with it. Each calls the model method the tap
/// reaches; the names say what the action will do from the current state.
enum ReaderColumnAccessibilityAction: CaseIterable {
    /// Immersion in or out: `toggleFocusMode()`, which takes the toolbar with it.
    case focusMode
    /// The toolbar alone: `toggleToolbar()`.
    case toolbar

    @MainActor
    func name(for model: ReaderControlsModel) -> Text {
        switch self {
        case .focusMode:
            if model.isFocusModeActive { return Text("Exit focus mode") }
            return Text("Enter focus mode")
        case .toolbar:
            if model.isToolbarVisible { return Text("Hide reader controls") }
            return Text("Show reader controls")
        }
    }

    @MainActor
    func perform(on model: ReaderControlsModel) {
        switch self {
        case .focusMode: model.toggleFocusMode()
        case .toolbar: model.toggleToolbar()
        }
    }
}

/// How long a width change is given to finish re-flowing the reading column
/// before the reader is seeked back to its held block once more: longer than
/// the contents sidebar's 0.3 s spring.
enum ReaderWidthChangeTiming {
    static let settle: Duration = .milliseconds(500)
}
