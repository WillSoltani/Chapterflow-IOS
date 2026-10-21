import SwiftUI
import AIFeature
import EngagementFeature
import LibraryFeature
import Models
import Persistence
import ReaderFeature
import QuizFeature
import CoreKit

// MARK: - Reading context (Identifiable so .fullScreenCover(item:) works)

/// The parameters needed to open a reading session.
struct ReadingFlow: Identifiable, Equatable {
    let id: UUID
    let bookId: String
    let chapterNumber: Int
    let variantFamily: VariantFamily

    init(id: UUID = UUID(), bookId: String, chapterNumber: Int, variantFamily: VariantFamily) {
        self.id = id
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.variantFamily = variantFamily
    }

    /// This flow, naming `chapter` as the one on screen. Same `id`, so the reader
    /// cover is not re-presented by an in-reader chapter switch; a different value,
    /// so the Handoff dedupe (`AppRootView.presentHandoffIfReady`) compares against
    /// the chapter actually on screen.
    func showing(chapter: Int) -> ReadingFlow {
        ReadingFlow(id: id, bookId: bookId, chapterNumber: chapter, variantFamily: variantFamily)
    }

    static func == (lhs: ReadingFlow, rhs: ReadingFlow) -> Bool {
        lhs.bookId == rhs.bookId
            && lhs.chapterNumber == rhs.chapterNumber
            && lhs.variantFamily == rhs.variantFamily
    }
}

// MARK: - Quiz context

/// The parameters needed to show the quiz for a chapter.
struct QuizContext: Identifiable {
    let id = UUID()
    let bookId: String
    let chapterNumber: Int
    let toneKey: ToneKey?
}

// MARK: - ReadingFlowView

/// Hosts the full reading session: a NavigationStack with the reader for the
/// chapter on screen, and the one sheet over it (the quiz, the chapter's Apply
/// sheet, Ask, or the book's reading preferences).
///
/// Presented as a `.fullScreenCover` from `AppRootView` so that it sits on
/// top of the tab shell without disturbing the library navigation stack.
///
/// Everything it decides lives in ``ReadingFlowModel`` (the chapter on screen,
/// chapter navigation, the quiz's Continue, Chapter Complete) and
/// ``ReadingFlowWiring`` (the reader's hooks); this view renders them.
///
/// It also carries narration (CL-021): a Listen control for the chapter on
/// screen and an in-reader transport. The cover hides the root mini-player, so
/// without its own transport a listener who started a chapter here could not
/// see, pause or stop it until they left the reader.
struct ReadingFlowView: View {
    @State private var flow: ReadingFlowModel
    /// Injected by `AppRootView` on this view inside the reader's
    /// `.fullScreenCover` content (a presentation does not inherit an environment
    /// value set on views nested inside its own modifier). Optional so a host
    /// without a player (a preview) offers no narration rather than crashing.
    @Environment(AudioPlayerModel.self) private var audioPlayer: AudioPlayerModel?
    @State private var narrationNeedsPro = false

    private let quizRepository: any QuizRepository
    private let workPermit: SessionWorkPermit
    /// The session's chapter sheets; `nil` without an active scope, and then
    /// the Reflect CTA is not drawn (invariant 21).
    private let chapterApply: ChapterApplyEntry?
    /// The chapter sheet's reflections part — W2-SOCIAL-SURFACES' builder,
    /// passed by `AppRootView` (WAVE_PLAN wiring[2]), held ONLY in its
    /// ``reflectionsAsOneListRow(_:)`` form: the init wraps it, so the sheet
    /// cannot be handed the raw part whose buttons all fire on one tap. `nil`
    /// without an active matching scope, or from a caller that passes none: the
    /// sheet then draws no reflections part.
    let reflections: ReflectionsPartBuilder?

    @MainActor
    init(
        flow: ReadingFlow,
        readerRepository: any ReaderRepository,
        quizRepository: any QuizRepository,
        annotationRepository: (any AnnotationRepository)?,
        preferences: AppPreferences,
        store: KeyValueStore,
        workPermit: SessionWorkPermit,
        reachability: ReachabilityService,
        backgroundTask: any ReadingBackgroundTask,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        onDismiss: @escaping () -> Void,
        onQuizPassed: @escaping () -> Void = {},
        onChapterChange: @escaping (Int) -> Void = { _ in },
        destinations: ReadingFlowDestinations = ReadingFlowDestinations(),
        chapterApply: ChapterApplyEntry? = nil,
        reflections: (@MainActor (_ bookId: String, _ chapterNumber: Int, _ examples: [ResolvedExample]) -> AnyView)? = nil
    ) {
        _flow = State(initialValue: ReadingFlowModel(
            chapter: flow.chapterNumber,
            factory: ReadingFlowReaderFactory(
                bookId: flow.bookId,
                variantFamily: flow.variantFamily,
                readerRepository: readerRepository,
                annotationRepository: annotationRepository,
                preferences: preferences,
                store: store,
                workPermit: workPermit,
                reachability: reachability,
                analytics: analytics,
                backgroundTask: backgroundTask
            ),
            chapterApplyAvailable: chapterApply != nil,
            destinations: destinations,
            onDismiss: onDismiss,
            onQuizPassed: onQuizPassed,
            onChapterChange: onChapterChange
        ))
        self.quizRepository = quizRepository
        self.workPermit = workPermit
        self.chapterApply = chapterApply
        self.reflections = Self.reflectionsAsOneListRow(reflections)
    }

    var body: some View {
        NavigationStack {
            // A fresh view identity per chapter: `ReaderView` holds its model in
            // `@State`, so a new model under the same identity would never load.
            ReaderView(readerModel: flow.reader)
                .id(ObjectIdentifier(flow.reader))
                .navigationBarBackButtonHidden(true)
                .toolbar {
                    #if os(iOS)
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") {
                            flow.close()
                        }
                        .accessibilityLabel("Close reader")
                    }
                    ToolbarItem(placement: .topBarTrailing) { listenControl }
                    #else
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") {
                            flow.close()
                        }
                        .accessibilityLabel("Close reader")
                    }
                    ToolbarItem(placement: .primaryAction) { listenControl }
                    #endif
                }
                .safeAreaInset(edge: .bottom) { narrationTransport }
        }
        .sheet(item: $flow.sheet) { sheet in
            switch sheet {
            case .quiz(let context):
                let callbacks = flow.quizCallbacks(for: context)
                QuizView(
                    bookId: context.bookId,
                    chapterNumber: context.chapterNumber,
                    tone: context.toneKey,
                    repository: quizRepository,
                    workPermit: workPermit,
                    onContinue: callbacks.onContinue,
                    onQuizPassed: callbacks.onQuizPassed,
                    nextChapterExists: flow.nextChapterInManifest != nil
                )
            case .apply(let request):
                if let chapterApply {
                    ChapterApplyHostView(
                        request: request,
                        entry: chapterApply,
                        reflections: reflections
                    )
                }
            case .ask(let ask):
                AskTheBookSheet(model: ask.model)
            case .preferences(let preferences):
                BookPreferencesSheet(model: preferences.model)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        }
        .task { wireNarrationEntry() }
        // The entitlement is refreshed after the reader may already be open, so
        // the chapter-end Listen follows the predicate rather than a snapshot.
        .onChange(of: audioPlayer?.offersListen) { wireNarrationEntry() }
        .alert("Narration needs ChapterFlow Pro", isPresented: $narrationNeedsPro) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Listening to chapters is part of ChapterFlow Pro.")
        }
        // Advertise the reading session for Continuity Handoff — the chapter on
        // screen, which a chapter switch replaces (invariant 4).
        // Sets webpageURL so non-iOS devices (e.g. Mac without the app) can open
        // the web equivalent in Safari.
        .userActivity(HandoffActivityType.reading) { activity in
            let readerModel = flow.reader
            let bookId = readerModel.bookId
            let chapter = readerModel.chapterNumber
            let variantRaw = readerModel.variantFamily.rawValue
            activity.isEligibleForHandoff = true
            activity.isEligibleForSearch = false
            activity.title = "Reading Chapter \(chapter)"
            activity.userInfo = [
                HandoffKeys.bookId: bookId,
                HandoffKeys.chapterNumber: chapter,
                HandoffKeys.variantFamily: variantRaw,
            ]
            activity.webpageURL = URL(
                string: "https://\(DeepLink.webAppDomain)/book/\(bookId)/chapter/\(chapter)"
            )
        }
    }

    /// The reflections part, made safe to be ONE row of the chapter sheet's `List`.
    ///
    /// The sheet hosts the whole part in a single `List` row, and the part holds
    /// several buttons (Write a reflection, Cancel, Save reflection, Try again).
    /// A `List` row whose buttons keep the automatic style answers a tap on any
    /// of them by firing them all: Save also ran Cancel, which closed the composer
    /// before the save read it, so nothing was ever sent (found by
    /// `SocialSurfacesJourneyTests.testChapterEndReflectSavesAndReadsBack`, and
    /// reproduced at the wave base). Borderless buttons are hit-tested one by one.
    static func reflectionsAsOneListRow(_ reflections: ReflectionsPartBuilder?) -> ReflectionsPartBuilder? {
        guard let build = reflections else { return nil }
        let rowSafe: ReflectionsPartBuilder = { bookId, chapterNumber, examples in
            let part: AnyView = build(bookId, chapterNumber, examples)
            return AnyView(part.buttonStyle(.borderless))
        }
        return rowSafe
    }

    /// The chapter sheet's reflections-part builder type (`SessionCoordinator.socialReflectionsPartBuilder`).
    typealias ReflectionsPartBuilder = @MainActor (_ bookId: String, _ chapterNumber: Int, _ examples: [ResolvedExample]) -> AnyView

    // MARK: - Wiring

    /// The chapter-end Reflect CTA (CL-044, invariant 21): opens the Apply sheet
    /// for the chapter the reader has loaded. Assigned only with an active
    /// scope's chapter sheets; otherwise `onReflect` stays `nil` and
    /// `ChapterEndCTA` draws no Reflect. Called by ``ReadingFlowWiring`` for
    /// every chapter's reader.
    @MainActor
    static func wireReflect(
        readerModel: ReaderModel,
        available: Bool,
        open: @escaping @MainActor (ChapterApplyRequest) -> Void
    ) {
        guard available else {
            readerModel.onReflect = nil
            return
        }
        readerModel.onReflect = { [weak readerModel] in
            // Read when tapped: a reader that moved on applies the chapter on screen.
            guard let readerModel, case .loaded(let controls) = readerModel.phase else { return }
            open(ChapterApplyRequest(
                bookId: readerModel.bookId,
                chapterNumber: readerModel.chapterNumber,
                examples: controls.resolvedChapter.examples
            ))
        }
    }

    // MARK: - Narration (CL-021)
    //
    // Everything that connects this reader to narration is below. Each chapter's
    // reader is wired by ``ReadingFlowWiring`` with the player held by
    // ``ReadingFlowModel/updateNarration(audio:onNeedsPro:)``. Both Listen
    // controls — the toolbar's and `ChapterEndCTA`'s (`ReaderModel.onListen`) —
    // go through ``startNarration(of:with:onNeedsPro:)`` and therefore through
    // `AudioPlayerModel.play(bookId:chapterNumber:…)`, and both are offered by
    // one predicate, `AudioPlayerModel.offersListen` (invariant 12).

    /// The toolbar's Listen control, offered only when narration is.
    @ViewBuilder
    private var listenControl: some View {
        if let audioPlayer, audioPlayer.offersListen {
            Button {
                Self.startNarration(of: flow.reader, with: audioPlayer) { narrationNeedsPro = true }
            } label: {
                Label("Listen", systemImage: "headphones")
            }
            .accessibilityLabel("Listen to this chapter")
            .accessibilityIdentifier("reader.listen")
        }
    }

    /// The in-reader transport: the same mini-player the tab shell shows, which
    /// the cover hides. It appears whenever the player is not idle — loading,
    /// playing, paused or failed — and opens Now Playing when tapped.
    @ViewBuilder
    private var narrationTransport: some View {
        if let audioPlayer {
            MiniPlayerBar()
                .environment(audioPlayer)
                .accessibilityIdentifier("reader.audioTransport")
        }
    }

    @MainActor
    private func wireNarrationEntry() {
        flow.updateNarration(audio: audioPlayer) { narrationNeedsPro = true }
    }

    /// Assigns `ReaderModel.onListen` when narration is offered, and withdraws
    /// it when it is not, so `ChapterEndCTA` draws Listen exactly when the
    /// toolbar does. An unconfirmed entitlement is not Pro: nothing is offered.
    @MainActor
    static func wireNarration(
        readerModel: ReaderModel,
        audio: AudioPlayerModel?,
        onNeedsPro: @escaping @MainActor () -> Void
    ) {
        guard let audio, audio.offersListen else {
            readerModel.onListen = nil
            return
        }
        readerModel.onListen = { [weak readerModel, weak audio] in
            guard let readerModel, let audio else { return }
            startNarration(of: readerModel, with: audio, onNeedsPro: onNeedsPro)
        }
    }

    /// Starts narration of the chapter on screen — read when tapped, so a
    /// reader that moved on to the next chapter narrates that one.
    ///
    /// Re-asks the predicate: a control drawn a moment before the entitlement
    /// changed must not send a billable plan request the server will refuse,
    /// and must say why instead of failing with a generic error (invariant 11).
    @MainActor
    static func startNarration(
        of readerModel: ReaderModel,
        with audio: AudioPlayerModel,
        onNeedsPro: @escaping @MainActor () -> Void
    ) {
        guard audio.offersListen else {
            onNeedsPro()
            return
        }
        let bookId = readerModel.bookId
        let chapterNumber = readerModel.chapterNumber
        Task { await audio.play(bookId: bookId, chapterNumber: chapterNumber) }
    }
}
