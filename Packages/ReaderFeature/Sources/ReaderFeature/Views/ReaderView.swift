import SwiftUI
import CoreKit
import Models
import DesignSystem
import Persistence

/// The full reader screen: chapter loading, content, progress tracking,
/// position restore, heartbeats, chapter-end CTA, and injected AI/audio hooks.
///
/// Create a `ReaderModel` and pass it to this view. The host wires the model's
/// hooks (in the app, `ReadingFlowWiring`): the quiz, Listen, Reflect, chapter
/// navigation, and loop completion. A hook left `nil` draws no control.
///
/// One view per chapter: the model is held in `@State` and its `chapterNumber`
/// is fixed, so a host that switches chapters gives the new model a new view
/// identity.
public struct ReaderView: View {
    @State private var readerModel: ReaderModel
    @State private var didFireEndHaptic = false
    /// Bumped once when the reader first reaches the end of a chapter; the
    /// trigger the ``Haptics`` map plays from. A counter rather than the flag
    /// itself so leaving and re-entering the chapter tail cannot replay it.
    @State private var endHapticTick = 0
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    public init(readerModel: ReaderModel) {
        _readerModel = State(initialValue: readerModel)
    }

    public var body: some View {
        ZStack {
            switch readerModel.phase {
            case .loading:
                loadingView

            case .loaded(let controlsModel):
                loadedView(controlsModel: controlsModel)

            case .failed(let error):
                errorView(error: error)
            }
        }
        .task { readerModel.load() }
        .onDisappear { readerModel.onDisappear() }
        // `onDisappear` is not delivered when the scene is backgrounded, and a
        // backgrounded app can be force-quit or reclaimed with no further
        // callback of any kind — so the reader's place AND its measured reading
        // time are committed here too. Without it an offline sitting the system
        // reclaims from the background is lost and the reader records zero
        // minutes for a session they really read.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                readerModel.onEnterBackground()
            case .active:
                readerModel.onEnterForeground()
            default:
                break
            }
        }
    }

    // MARK: - Loading

    /// A skeleton of the block column, not a spinner (CL-129): the design spec
    /// forbids a bare centred `ProgressView` for content that has a shape.
    private var loadingView: some View {
        ReaderSkeletonView()
    }

    // MARK: - Error

    /// The designed failure treatment (DESIGN_LANGUAGE_SPEC §State treatments).
    ///
    /// Copy comes from the reviewed ``UserFacingError`` categories — offline reads
    /// say they are offline and offer the way back, and no transport description,
    /// backend message, or URL ever reaches the screen.
    private func errorView(error: UserFacingError) -> some View {
        let action: (label: String, run: () -> Void)? = if error.recovery == .retry {
            (String(localized: "Try Again"), { readerModel.load() })
        } else if error.isFreeBookRefusal {
            // The copy names support, so the screen carries the way there.
            (String(localized: "Contact Support"), { openURL(ChapterFlowWebLinks.support) })
        } else {
            nil
        }
        return CFErrorState(
            title: error.title,
            message: error.message,
            systemImage: error.category == .connection ? "wifi.slash" : "exclamationmark.triangle",
            retryLabel: action?.label,
            retry: action?.run
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.cfBackground)
    }

    // MARK: - Loaded

    private func loadedView(controlsModel: ReaderControlsModel) -> some View {
        let chapterTitle = controlsModel.resolvedChapter.title
        let navModel = readerModel.navModel
        let showPersistentSidebar = horizontalSizeClass == .regular
            && navModel?.isToCPresented == true

        return HStack(spacing: 0) {
            if showPersistentSidebar, let nav = navModel {
                ReaderContentsSidebar(navModel: nav, readerModel: readerModel)
                Divider()
            }
            readerContentStack(controlsModel: controlsModel, chapterTitle: chapterTitle, navModel: navModel)
        }
        .animation(reduceMotion ? .none : .spring(duration: 0.35), value: readerModel.showQuizCTA)
        .animation(reduceMotion ? .none : .spring(duration: 0.35), value: readerModel.isLoopComplete)
        .animation(reduceMotion ? .none : .spring(duration: 0.3), value: showPersistentSidebar)
        // The contents sidebar takes its column out of the reading column: hand
        // the change to the controls BEFORE the layout that re-flows the
        // chapter, so the block it holds is the one measured before (Invariant 8).
        .onChange(of: showPersistentSidebar) { _, _ in controlsModel.columnWidthWillChange() }
        // ...and once the sidebar's animation has laid the column out at its new width.
        .task(id: showPersistentSidebar) {
            try? await Task.sleep(for: ReaderWidthChangeTiming.settle)
            controlsModel.columnWidthDidSettle()
        }
        // Reading from cache with no connection is a state the reader can stay in
        // for a whole chapter. It floats over the page rather than pushing the
        // text down, because content the user is mid-sentence in must not move.
        .overlay(alignment: .top) { syncStateTreatment }
        .animation(reduceMotion ? .none : .spring(duration: 0.35), value: readerModel.isOffline)
        .animation(reduceMotion ? .none : .spring(duration: 0.35), value: readerModel.queuedWriteCount)
        .overlay {
            if readerModel.isLoopComplete {
                LoopCompletionOverlay(
                    chapterTitle: chapterTitle,
                    onContinue: readerModel.onContinueToNextChapter,
                    onDismiss: { readerModel.dismissLoopComplete() }
                )
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        // The reader's measured position is observed one level down, by
        // ``ReaderProgressHeader`` — deliberately, and not as tidying. Reading it
        // here invalidated this view on every block the reader crossed, and this
        // view builds `ReaderControlSurface` and through it the chapter's block
        // list, so the column was rebuilt under the moving finger once per block.
        // The observation itself is unchanged, including the whole-position rule
        // it carries; only the view that carries it is cheaper to rebuild.
        // (Measured, WP-READER-STALL-01: this removes the rebuilds. It is not
        // what `READER-SCROLL-STALL` was — see docs/PerfBudget.md.)
        .onChange(of: readerModel.isAtChapterEnd) { _, atEnd in
            if atEnd, !didFireEndHaptic {
                didFireEndHaptic = true
                endHapticTick &+= 1
            }
        }
        // Through the DesignSystem haptics map rather than a UIKit feedback
        // generator built here (DESIGN_LANGUAGE_SPEC §Haptics: feature code
        // names a semantic event and never constructs one). Reaching the end of
        // a chapter is the reader completing the thing they came to do, so it is
        // `primaryConfirm` — the same medium impact the raw generator played,
        // now named. `scripts/design-lint.sh` counts the raw type by name, in
        // comments too, which is why this one does not spell it.
        .cfHaptic(.primaryConfirm, trigger: endHapticTick)
        .onChange(of: controlsModel.isBookPreferencesPanelPresented) { _, isPresented in
            if isPresented {
                controlsModel.isBookPreferencesPanelPresented = false
                readerModel.onShowBookPreferences?()
            }
        }
        .readerNavigationHidden(controlsModel.isFocusModeActive)
    }

    // MARK: - Offline / queued treatment

    /// What the reader says about the network while it is serving content.
    ///
    /// The reader is presented as a `fullScreenCover`, so the app-level offline
    /// banner in `AppRootView` is not on screen behind it — the treatment has to
    /// be mounted here or the whole cached-and-readable half of the offline story
    /// goes unsaid (DESIGN_LANGUAGE_SPEC §State treatments).
    ///
    /// It is the DS-00 pill, carrying the count of writes queued for sync, so
    /// "your highlight is held, not lost" is visible rather than implied.
    ///
    /// Deliberately shown only while offline, matching the rest of the app: the
    /// outbox count is account-wide, so a pill that also appeared on a live
    /// connection would interrupt reading for a write the reader never made and
    /// which is draining normally. Offline is the state where the count answers a
    /// question the user actually has.
    @ViewBuilder
    private var syncStateTreatment: some View {
        if readerModel.isOffline {
            OfflineBannerView(
                isOffline: true,
                pendingCount: readerModel.queuedWriteCount
            )
            .padding(.top, .cfSpacing8)
        }
    }

    @ViewBuilder
    private func readerContentStack(
        controlsModel: ReaderControlsModel,
        chapterTitle: String,
        navModel: ChapterNavModel?
    ) -> some View {
        let appearance = ReadingAppearance(
            preferences: controlsModel.preferences,
            typeface: controlsModel.typography.typeface
        )
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                // Everything that moves with the reader's position, and the one
                // place the screen observes it — see ``ReaderProgressHeader``.
                ReaderProgressHeader(
                    readerModel: readerModel,
                    controlsModel: controlsModel,
                    appearance: appearance
                )
                ReaderControlSurface(
                    model: controlsModel,
                    annotationModel: readerModel.annotationModel,
                    navModel: navModel
                )
            }
            // Gone in immersion, with the rest of the chrome: it is a floating
            // panel of controls, and it occupies the same bottom slot the
            // toolbar does — so leaving it up would both break
            // DESIGN_LANGUAGE_SPEC §Reader's *"hide chrome (nav bar, progress,
            // controls)"* and cover the one affordance immersion leaves behind,
            // `ReaderControlSurface.focusModeHint`. A reader who reaches the end
            // of a chapter while immersed taps once and gets it, which is the
            // same tap that gets them everything else back.
            if readerModel.showQuizCTA
                && !readerModel.isLoopComplete
                && !controlsModel.isFocusModeActive {
                ChapterEndCTA(
                    chapterTitle: chapterTitle,
                    onTakeQuiz: readerModel.onTakeQuiz,
                    onListen: readerModel.onListen,
                    onAsk: readerModel.onAsk,
                    onReflect: readerModel.onReflect
                )
            }
        }
        .background(appearance.colors.pageBg)
    }
}

// MARK: - Platform helpers

private extension View {
    /// Hides the navigation bar and status bar on iOS; no-op on other platforms.
    @ViewBuilder
    func readerNavigationHidden(_ hidden: Bool) -> some View {
#if os(iOS)
        self.navigationBarHidden(hidden)
            .statusBar(hidden: hidden)
#else
        self
#endif
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Reader — light (loading → loaded)") {
    let prefs = AppPreferences(defaults: UserDefaults(suiteName: "preview.reader.light"))
    ReaderView(readerModel: ReaderModel(
        bookId: "atomic-habits",
        chapterNumber: 1,
        variantFamily: .emh,
        repository: FakeReaderRepository(),
        preferences: prefs
    ))
}

#Preview("Reader — dark") {
    let prefs = AppPreferences(defaults: UserDefaults(suiteName: "preview.reader.dark"))
    ReaderView(readerModel: ReaderModel(
        bookId: "atomic-habits",
        chapterNumber: 1,
        variantFamily: .emh,
        repository: FakeReaderRepository(),
        preferences: prefs
    ))
    .preferredColorScheme(.dark)
}

#Preview("Reader — XXL text") {
    let prefs = AppPreferences(defaults: UserDefaults(suiteName: "preview.reader.xxl"))
    ReaderView(readerModel: ReaderModel(
        bookId: "atomic-habits",
        chapterNumber: 1,
        variantFamily: .emh,
        repository: FakeReaderRepository(),
        preferences: prefs
    ))
    .dynamicTypeSize(.accessibility3)
}

#Preview("Reader — loop complete") {
    let prefs = AppPreferences(defaults: UserDefaults(suiteName: "preview.reader.loop"))
    let repo = FakeReaderRepository()
    let model = ReaderModel(
        bookId: "atomic-habits",
        chapterNumber: 1,
        variantFamily: .emh,
        repository: repo,
        preferences: prefs
    )
    model.onContinueToNextChapter = {}
    // Trigger the overlay in a task after view appears.
    return ReaderView(readerModel: model)
        .task {
            try? await Task.sleep(for: .seconds(1))
            model.notifyLoopComplete()
        }
}

#Preview("Reader — error state") {
    let prefs = AppPreferences(defaults: UserDefaults(suiteName: "preview.reader.err"))
    ReaderView(readerModel: ReaderModel(
        bookId: "atomic-habits",
        chapterNumber: 1,
        variantFamily: .emh,
        repository: FakeReaderRepository(
            chapterResponse: .failure(URLError(.notConnectedToInternet))
        ),
        preferences: prefs
    ))
}
#endif
