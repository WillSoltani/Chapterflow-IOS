import SwiftUI
import AIFeature
import EngagementFeature
import Models
import Persistence
import ReaderFeature
import QuizFeature
import CoreKit

// MARK: - Reading context (Identifiable so .fullScreenCover(item:) works)

/// The parameters needed to open a reading session.
struct ReadingFlow: Identifiable, Equatable {
    let id = UUID()
    let bookId: String
    let chapterNumber: Int
    let variantFamily: VariantFamily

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

/// Hosts the full reading session: a NavigationStack with ReaderView and
/// a sheet-based QuizView wired to the reader's chapter-end CTA.
///
/// Presented as a `.fullScreenCover` from `AppRootView` so that it sits on
/// top of the tab shell without disturbing the library navigation stack.
///
/// It also carries narration (CL-021): a Listen control for the chapter on
/// screen and an in-reader transport. The cover hides the root mini-player, so
/// without its own transport a listener who started a chapter here could not
/// see, pause or stop it until they left the reader.
struct ReadingFlowView: View {
    @State private var readerModel: ReaderModel
    @State private var quizContext: QuizContext?
    /// Injected by `AppRootView` on this view inside the reader's
    /// `.fullScreenCover` content (a presentation does not inherit an environment
    /// value set on views nested inside its own modifier). Optional so a host
    /// without a player (a preview) offers no narration rather than crashing.
    @Environment(AudioPlayerModel.self) private var audioPlayer: AudioPlayerModel?
    @State private var narrationNeedsPro = false
    /// The chapter the Reflect CTA asked to apply, presenting its sheet.
    @State private var applyRequest: ChapterApplyRequest?

    private let quizRepository: any QuizRepository
    private let workPermit: SessionWorkPermit
    private let onDismiss: () -> Void
    private let onQuizPassed: () -> Void
    /// The session's chapter sheets; `nil` without an active scope, and then
    /// the Reflect CTA is not drawn (invariant 21).
    private let chapterApply: ChapterApplyEntry?
    /// The chapter sheet's reflections part — W2-SOCIAL-SURFACES' builder,
    /// passed by `AppRootView` (WAVE_PLAN wiring[2]). `nil` without an active
    /// matching scope, or from a caller that passes none: the sheet then
    /// draws no reflections part.
    let reflections: (@MainActor (_ bookId: String, _ chapterNumber: Int, _ examples: [ResolvedExample]) -> AnyView)?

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
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        onDismiss: @escaping () -> Void,
        onQuizPassed: @escaping () -> Void = {},
        chapterApply: ChapterApplyEntry? = nil,
        reflections: (@MainActor (_ bookId: String, _ chapterNumber: Int, _ examples: [ResolvedExample]) -> AnyView)? = nil
    ) {
        _readerModel = State(initialValue: ReaderModel(
            bookId: flow.bookId,
            chapterNumber: flow.chapterNumber,
            variantFamily: flow.variantFamily,
            repository: readerRepository,
            preferences: preferences,
            // The reader is a fullScreenCover: the app-level offline banner is
            // not on screen behind it, so the reader reads the shared
            // reachability service itself and mounts its own treatment.
            reachability: reachability,
            store: store,
            workPermit: workPermit,
            annotationRepository: annotationRepository,
            analytics: analytics
        ))
        self.quizRepository = quizRepository
        self.workPermit = workPermit
        self.onDismiss = onDismiss
        self.onQuizPassed = onQuizPassed
        self.chapterApply = chapterApply
        self.reflections = reflections
    }

    var body: some View {
        NavigationStack {
            ReaderView(readerModel: readerModel)
                .navigationBarBackButtonHidden(true)
                .toolbar {
                    #if os(iOS)
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") {
                            onDismiss()
                        }
                        .accessibilityLabel("Close reader")
                    }
                    ToolbarItem(placement: .topBarTrailing) { listenControl }
                    #else
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") {
                            onDismiss()
                        }
                        .accessibilityLabel("Close reader")
                    }
                    ToolbarItem(placement: .primaryAction) { listenControl }
                    #endif
                }
                .safeAreaInset(edge: .bottom) { narrationTransport }
        }
        .sheet(item: $quizContext) { ctx in
            QuizView(
                bookId: ctx.bookId,
                chapterNumber: ctx.chapterNumber,
                tone: ctx.toneKey,
                repository: quizRepository,
                workPermit: workPermit,
                onContinue: {
                    quizContext = nil
                    onDismiss()
                },
                onQuizPassed: onQuizPassed
            )
        }
        .sheet(item: $applyRequest) { request in
            if let chapterApply {
                ChapterApplyHostView(request: request, entry: chapterApply, reflections: reflections)
            }
        }
        .task {
            wireQuizCTA()
            wireReflectCTA()
            wireNarrationEntry()
        }
        // The entitlement is refreshed after the reader may already be open, so
        // the chapter-end Listen follows the predicate rather than a snapshot.
        .onChange(of: audioPlayer?.offersListen) { wireNarrationEntry() }
        .alert("Narration needs ChapterFlow Pro", isPresented: $narrationNeedsPro) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Listening to chapters is part of ChapterFlow Pro.")
        }
        // Advertise the reading session for Continuity Handoff.
        // Sets webpageURL so non-iOS devices (e.g. Mac without the app) can open
        // the web equivalent in Safari.
        .userActivity(HandoffActivityType.reading) { activity in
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

    // MARK: - Wiring

    @MainActor
    private func wireQuizCTA() {
        let rm = readerModel
        readerModel.onTakeQuiz = {
            guard case .loaded(let controls) = rm.phase else { return }
            quizContext = QuizContext(
                bookId: rm.bookId,
                chapterNumber: rm.chapterNumber,
                toneKey: controls.selectedTone
            )
        }
    }

    /// The chapter-end Reflect CTA (CL-044, invariant 21): opens the Apply sheet
    /// for the chapter the reader has loaded. Assigned only with an active
    /// scope's chapter sheets; otherwise `onReflect` stays `nil` and
    /// `ChapterEndCTA` draws no Reflect.
    @MainActor
    private func wireReflectCTA() {
        Self.wireReflect(readerModel: readerModel, available: chapterApply != nil) { applyRequest = $0 }
    }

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
    // Everything that connects this reader to narration is below, so a later
    // rewiring of this host (W3-READER-LOOP) moves one block. Both Listen
    // controls — the toolbar's and `ChapterEndCTA`'s (`ReaderModel.onListen`) —
    // go through ``startNarration(of:with:onNeedsPro:)`` and therefore through
    // `AudioPlayerModel.play(bookId:chapterNumber:…)`, and both are offered by
    // one predicate, `AudioPlayerModel.offersListen` (invariant 12).

    /// The toolbar's Listen control, offered only when narration is.
    @ViewBuilder
    private var listenControl: some View {
        if let audioPlayer, audioPlayer.offersListen {
            Button {
                Self.startNarration(of: readerModel, with: audioPlayer) { narrationNeedsPro = true }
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
        Self.wireNarration(readerModel: readerModel, audio: audioPlayer) { narrationNeedsPro = true }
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
