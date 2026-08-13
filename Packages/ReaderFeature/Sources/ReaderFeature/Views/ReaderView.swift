import SwiftUI
import CoreKit
import Models
import DesignSystem
import Persistence
#if os(iOS)
import UIKit
#endif

/// The full reader screen: chapter loading, content, progress tracking,
/// position restore, heartbeats, chapter-end CTA, and injected AI/audio hooks.
///
/// Create a `ReaderModel` and pass it to this view. Wire `readerModel.onTakeQuiz`,
/// `readerModel.onListen`, and `readerModel.onAsk` from the host to connect the
/// quiz, audio, and AI flows. Wire `readerModel.onLoopComplete` and
/// `readerModel.onContinueToNextChapter` to handle loop completion.
public struct ReaderView: View {
    @State private var readerModel: ReaderModel
    @State private var didFireEndHaptic = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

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

    private var loadingView: some View {
        VStack(spacing: .cfSpacing16) {
            ProgressView()
                .scaleEffect(1.2)
            Text("Loading chapter…")
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.cfBackground)
        .accessibilityLabel("Loading chapter")
    }

    // MARK: - Error

    /// The designed failure treatment (DESIGN_LANGUAGE_SPEC §State treatments).
    ///
    /// Copy comes from the reviewed ``UserFacingError`` categories — offline reads
    /// say they are offline and offer the way back, and no transport description,
    /// backend message, or URL ever reaches the screen.
    private func errorView(error: UserFacingError) -> some View {
        CFErrorState(
            title: error.title,
            message: error.message,
            systemImage: error.category == .connection ? "wifi.slash" : "exclamationmark.triangle",
            retryLabel: error.recovery == .retry ? "Try Again" : nil,
            retry: error.recovery == .retry ? { readerModel.load() } : nil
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
                TableOfContentsView(
                    model: nav,
                    currentReadPercent: readerModel.readPercent,
                    isSheet: false
                )
                .frame(width: 300)
                .background(Color.cfSecondaryBackground)
                Divider()
            }
            readerContentStack(controlsModel: controlsModel, chapterTitle: chapterTitle, navModel: navModel)
        }
        .animation(reduceMotion ? .none : .spring(duration: 0.35), value: readerModel.showQuizCTA)
        .animation(reduceMotion ? .none : .spring(duration: 0.35), value: readerModel.isLoopComplete)
        .animation(reduceMotion ? .none : .spring(duration: 0.3), value: showPersistentSidebar)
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
        // The whole position, not just the block index. A depth or tone switch
        // rebuilds the chapter under a preserved index, so the same block is a
        // different fraction of the chapter afterwards — an observer of the index
        // alone never fired, and the progress bar and the quiz CTA went on
        // showing a percentage of a chapter length that no longer existed while
        // the scrubber, derived live from the same model, showed the true one.
        .onChange(of: controlsModel.measuredPosition) { _, position in
            readerModel.didScrollToBlock(
                position.blockIndex,
                blockCount: position.blockCount,
                chapterId: controlsModel.resolvedChapter.chapterId
            )
        }
        .onChange(of: readerModel.isAtChapterEnd) { _, atEnd in
            if atEnd, !didFireEndHaptic {
                didFireEndHaptic = true
                hapticTick()
            }
        }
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
        let appearance = ReadingAppearance(preferences: controlsModel.preferences)
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                ReadingProgressBar(
                    readPercent: readerModel.readPercent,
                    timeLeftMinutes: controlsModel.timeLeftMinutes
                )
                // Two-axis completion badges — shown when at least one axis is active.
                if readerModel.isKnowledgeComplete || readerModel.applicationState != .none {
                    HStack {
                        ChapterCompletionBadgesView(
                            isKnowledgeComplete: readerModel.isKnowledgeComplete,
                            applicationState: readerModel.applicationState
                        )
                        Spacer()
                    }
                    .padding(.horizontal, .cfSpacing16)
                    .padding(.vertical, .cfSpacing8)
                    .background(appearance.colors.pageBg)
                }
                ReaderControlSurface(
                    model: controlsModel,
                    annotationModel: readerModel.annotationModel,
                    navModel: navModel
                )
            }
            if readerModel.showQuizCTA && !readerModel.isLoopComplete {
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

    // MARK: - Helpers

    private func hapticTick() {
#if os(iOS)
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.impactOccurred()
#endif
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
