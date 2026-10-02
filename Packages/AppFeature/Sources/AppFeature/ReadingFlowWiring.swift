import Foundation
import Observation
import AIFeature
import CoreKit
import Models
import Persistence
import ReaderFeature

// MARK: - The reading flow's one sheet

/// What the reading flow presents over the reader.
///
/// One `.sheet(item:)` over this enum, never one `.sheet` modifier per
/// destination: SwiftUI presents only one of several sheets attached to the same
/// view, and an item binding cannot race the way `sheet(isPresented:)` does
/// (CL-122). At most one sheet is up at a time by construction.
enum ReadingFlowSheet: Identifiable {
    /// The chapter's quiz, opened from the chapter-end "Take the quiz".
    case quiz(QuizContext)
    /// The chapter's Apply sheet, opened from the chapter-end Reflect (W2-SURFACES).
    case apply(ChapterApplyRequest)

    var id: UUID {
        switch self {
        case .quiz(let context): context.id
        case .apply(let request): request.id
        }
    }
}

// MARK: - Building a chapter's reader

/// Everything a chapter's `ReaderModel` is built from. One value per reading
/// flow, so the reader for chapter M is built exactly like the reader for N.
struct ReadingFlowReaderFactory {
    let bookId: String
    let variantFamily: VariantFamily
    let readerRepository: any ReaderRepository
    let annotationRepository: (any AnnotationRepository)?
    let preferences: AppPreferences
    let store: KeyValueStore
    let workPermit: SessionWorkPermit
    let reachability: ReachabilityService
    let analytics: any AnalyticsClient
    /// Production leaves this `nil` and reads `reachability`; tests pin it.
    var connectivityCheck: (@Sendable () -> Bool)?

    @MainActor
    func makeReader(chapter: Int) -> ReaderModel {
        ReaderModel(
            bookId: bookId,
            chapterNumber: chapter,
            variantFamily: variantFamily,
            repository: readerRepository,
            preferences: preferences,
            // The reader is a fullScreenCover: the app-level offline banner is
            // not on screen behind it, so the reader reads the shared
            // reachability service itself and mounts its own treatment.
            reachability: reachability,
            store: store,
            workPermit: workPermit,
            annotationRepository: annotationRepository,
            analytics: analytics,
            connectivityCheck: connectivityCheck
        )
    }
}

// MARK: - The flow

/// The state behind the reader cover: which chapter is on screen, the one
/// sheet over it, and the navigation between chapters (CL-011, CL-034, CL-012).
///
/// `ReadingFlowView` renders it and nothing else decides anything, so the
/// production composition is what the AppFeature tests drive.
///
/// Every chapter gets a fresh `ReaderModel` (its `chapterNumber` is a `let`),
/// and `ReadingFlowView` gives each one a fresh view identity, so a switch never
/// leaves the previous chapter's model under a live view.
@Observable
@MainActor
final class ReadingFlowModel {

    /// The reader for the chapter on screen.
    private(set) var reader: ReaderModel

    /// The sheet over the reader, if any.
    var sheet: ReadingFlowSheet?

    @ObservationIgnored private let factory: ReadingFlowReaderFactory
    /// Whether the session's chapter sheets exist; without them Reflect is not drawn.
    @ObservationIgnored let chapterApplyAvailable: Bool
    /// The narration player the cover's environment carries; `nil` offers no Listen.
    @ObservationIgnored private(set) var audio: AudioPlayerModel?
    @ObservationIgnored private(set) var onNarrationNeedsPro: @MainActor () -> Void = {}
    @ObservationIgnored private let onDismiss: () -> Void
    @ObservationIgnored private let onQuizPassed: () -> Void
    /// Tells the host which chapter is on screen after a switch (invariant 4).
    @ObservationIgnored private let onChapterChange: (Int) -> Void

    init(
        chapter: Int,
        factory: ReadingFlowReaderFactory,
        chapterApplyAvailable: Bool,
        onDismiss: @escaping () -> Void,
        onQuizPassed: @escaping () -> Void,
        onChapterChange: @escaping (Int) -> Void = { _ in }
    ) {
        self.factory = factory
        self.chapterApplyAvailable = chapterApplyAvailable
        self.onDismiss = onDismiss
        self.onQuizPassed = onQuizPassed
        self.onChapterChange = onChapterChange
        self.reader = factory.makeReader(chapter: chapter)
        ReadingFlowWiring.wire(reader, in: self)
    }

    /// Closes the reader: the toolbar's "Done", and nothing else.
    func close() {
        onDismiss()
    }

    // MARK: Navigation (the NAV path)

    /// Replaces the chapter on screen with `number`, inside the presented reader.
    ///
    /// Next, Previous, every contents row (compact sheet and iPad sidebar), the
    /// quiz's Continue and Chapter Complete's Continue all come through here.
    /// Gating is not decided here: the contents only ask for chapters the server
    /// unlocked (`ChapterNavModel.isLocked`/`canGoNext`), and the server gates the
    /// open itself — a `403 chapter_locked` lands in the reader's failure state.
    func open(chapter number: Int) {
        let leaving = reader
        guard number != leaving.chapterNumber else { return }
        // Commit chapter N exactly as closing the reader would — its position, its
        // reading time (once, under N's chapterId), its forward cursor PATCH and the
        // end of its session — before chapter M's reader even exists. The old
        // view's own `onDisappear` makes the same call later (it is idempotent),
        // but its timing relative to the new view's `.task` is not guaranteed, so
        // it is not what this relies on.
        leaving.onDisappear()
        let arriving = factory.makeReader(chapter: number)
        ReadingFlowWiring.wire(arriving, in: self)
        reader = arriving
        onChapterChange(number)
    }

    /// The chapter after the one on screen, when the reader's manifest lists it.
    ///
    /// `nil` on the last chapter and while the manifest is unknown: the server
    /// unlocks N + 1 even past the last chapter (`_lib/quiz-session.ts:317-320`),
    /// so an unlock never proves a next chapter exists.
    var nextChapterInManifest: Int? {
        reader.navModel?.nextChapterInManifest
    }

    // MARK: Quiz

    /// The callbacks `QuizView` gets for `context`.
    struct QuizCallbacks {
        let onContinue: () -> Void
        let onQuizPassed: () -> Void
    }

    /// Continue dismisses the quiz and opens the next chapter through the NAV path
    /// when the manifest lists one; otherwise the reader stays on N. It never
    /// closes the reader. Both QuizFeature paths that call it are reachable only
    /// from a server-confirmed pass.
    ///
    /// A server-graded pass raises Chapter Complete on the reader for that chapter
    /// and keeps the host's own pass effect (the review prompt).
    func quizCallbacks(for context: QuizContext) -> QuizCallbacks {
        QuizCallbacks(
            onContinue: { [weak self] in
                guard let self else { return }
                self.sheet = nil
                guard self.reader.chapterNumber == context.chapterNumber,
                      let next = self.nextChapterInManifest else { return }
                self.open(chapter: next)
            },
            onQuizPassed: { [weak self] in
                guard let self else { return }
                self.raiseLoopCompletion(forChapter: context.chapterNumber)
                self.onQuizPassed()
            }
        )
    }

    /// Chapter Complete, for the chapter the quiz was taken on, and only that one.
    /// Its "Continue to Next Chapter" exists only when the manifest lists a next
    /// chapter, and takes the NAV path; "Stay Here" leaves the reader on N.
    private func raiseLoopCompletion(forChapter number: Int) {
        let passed = reader
        guard passed.chapterNumber == number else { return }
        passed.onContinueToNextChapter = nextChapterInManifest.map { next in
            { [weak self] in self?.open(chapter: next) }
        }
        passed.notifyLoopComplete()
    }

    // MARK: Narration

    /// Re-wires Listen on the chapter on screen when the player or its entitlement
    /// changes, and remembers both for every chapter opened after.
    func updateNarration(audio: AudioPlayerModel?, onNeedsPro: @escaping @MainActor () -> Void) {
        self.audio = audio
        self.onNarrationNeedsPro = onNeedsPro
        ReadingFlowView.wireNarration(readerModel: reader, audio: audio, onNeedsPro: onNeedsPro)
    }
}

// MARK: - Wiring one chapter's reader

/// Composes every reader hook the host owns, for one `ReaderModel`.
///
/// The same call wires the reader the flow opened with and every reader a
/// chapter switch creates, so chapter M is wired exactly like N.
enum ReadingFlowWiring {

    @MainActor
    static func wire(_ reader: ReaderModel, in flow: ReadingFlowModel) {
        // Chapter end → quiz. Read when tapped, from the reader it belongs to.
        reader.onTakeQuiz = { [weak reader, weak flow] in
            guard let reader, let flow, case .loaded(let controls) = reader.phase else { return }
            flow.sheet = .quiz(QuizContext(
                bookId: reader.bookId,
                chapterNumber: reader.chapterNumber,
                toneKey: controls.selectedTone
            ))
        }
        // Chapter end → Reflect (W2-SURFACES' gate and destination, unchanged).
        ReadingFlowView.wireReflect(readerModel: reader, available: flow.chapterApplyAvailable) { [weak flow] in
            flow?.sheet = .apply($0)
        }
        // Chapter end → Listen (W1-AUDIO-DOWNLOADS' predicate, unchanged).
        ReadingFlowView.wireNarration(readerModel: reader, audio: flow.audio, onNeedsPro: flow.onNarrationNeedsPro)
        // Next, Previous and the contents (compact sheet and iPad sidebar).
        reader.onNavigateToChapter = { [weak flow] number in
            flow?.open(chapter: number)
        }
        // A server-graded pass: re-read the unlock from the side-effect-free
        // `GET /book/me/progress`, so Next and the next contents row enable from
        // server data (invariant 9).
        reader.onLoopComplete = { [weak reader] in
            reader?.refreshServerProgress()
        }
    }
}
