import Foundation
import Observation
import AIFeature
import CoreKit
import LibraryFeature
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
    /// Ask the Book, from the chapter-end Ask or a passage's "Ask about this".
    case ask(ReadingFlowAsk)
    /// The book's reading preferences, from the toolbar.
    case preferences(ReadingFlowPreferences)

    var id: UUID {
        switch self {
        case .quiz(let context): context.id
        case .apply(let request): request.id
        case .ask(let ask): ask.id
        case .preferences(let preferences): preferences.id
        }
    }
}

/// A reader-presented Ask: the same `AskTheBookModel` Book Detail presents, so
/// the OD-09 consent gate inside it decides before anything is sent.
struct ReadingFlowAsk: Identifiable {
    let id = UUID()
    let model: AskTheBookModel
    /// The chapter on screen when Ask opened.
    let chapterNumber: Int
    /// The passage the reader asked about, unclipped, or `nil` for the
    /// chapter-end Ask. The only snippet a citation can honestly resolve (OD-10).
    let passage: String?
}

/// The book's preferences sheet, opened from the reader's toolbar.
struct ReadingFlowPreferences: Identifiable {
    let id = UUID()
    let model: BookPreferencesModel
}

// MARK: - What the reader can open beyond the chapter

/// The destinations a reading flow offers besides the chapter itself. One value
/// from `AppRootView`, so the reader cover gets them in one argument.
struct ReadingFlowDestinations {
    /// Ask's one destination: the session's AI repository. `nil` offers Ask
    /// nowhere in the reader (``ReadingFlowModel/offersAsk``).
    var askRepository: (any AIRepository)?
    /// The toolbar's depth hint: the side-effect-free
    /// `GET /book/me/books/{bookId}/depth-recommendation`, through the session's
    /// AI repository. A closure, so a test can observe what the reader asks.
    var depthRecommendation: (@Sendable (String) async throws -> DepthRecommendation)?
    /// The served kill switches, read when a chapter's reader is wired (OD-19).
    /// Production reads the config the app holds; a test passes its own.
    var featureFlags: @MainActor () -> FeatureFlags

    init(
        aiRepository: (any AIRepository)? = nil,
        featureFlags: @escaping @MainActor () -> FeatureFlags = { RemoteKillSwitches.current }
    ) {
        self.askRepository = aiRepository
        if let aiRepository {
            self.depthRecommendation = { @Sendable bookId in
                try await aiRepository.depthRecommendation(bookId: bookId)
            }
        } else {
            self.depthRecommendation = nil
        }
        self.featureFlags = featureFlags
    }
}

/// The question a passage Ask opens with (OD-31): the passage quoted, then room
/// for the reader's own question. The deployed route reads no passage, so the
/// passage reaches it only inside `question`, which the reader sees and edits
/// before sending.
enum ReadingFlowPassageQuote {
    /// UTF-16 units the quote may take (the route counts JavaScript `.length`).
    /// Leaves 200 of the 500-character question cap for the reader's question.
    static let quoteBudget = 300
    /// Ends a clipped quote, so the cut is visible in the text the reader sends.
    static let clippedMark = " [\u{2026}]"

    static func prefill(_ passage: String) -> String {
        let flat = passage.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flat.isEmpty else { return "" }
        let open = "\u{201C}", close = "\u{201D}\n\n"
        let frame = open.utf16.count + close.utf16.count
        if flat.utf16.count + frame <= quoteBudget { return open + flat + close }
        let room = quoteBudget - frame - clippedMark.utf16.count
        var kept = ""
        var used = 0
        for character in flat {
            let width = String(character).utf16.count
            guard used + width <= room else { break }
            kept.append(character)
            used += width
        }
        // End on a word when one ends near the cut.
        if let space = kept.lastIndex(of: " "), kept.distance(from: space, to: kept.endIndex) <= 40 {
            kept = String(kept[..<space])
        }
        return open + kept + clippedMark + close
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
    /// The background-task assertion every chapter's reader commits its reading
    /// time under when the app leaves the foreground (CL-018); `nil` gives none.
    var backgroundTask: (any ReadingBackgroundTask)?

    @MainActor
    func makeReader(chapter: Int) -> ReaderModel {
        let reader = ReaderModel(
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
        if let backgroundTask { reader.readingBackgroundTask = backgroundTask }
        return reader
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
    ///
    /// Closing the preferences sheet (Done or a swipe; both clear this) applies
    /// what it saved to the open chapter, at the same reading position.
    var sheet: ReadingFlowSheet? {
        didSet {
            guard case .preferences(let closing) = oldValue, sheet?.id != closing.id else { return }
            adoptSavedBookPreferences()
        }
    }

    @ObservationIgnored private let factory: ReadingFlowReaderFactory
    @ObservationIgnored let destinations: ReadingFlowDestinations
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
        destinations: ReadingFlowDestinations = ReadingFlowDestinations(),
        onDismiss: @escaping () -> Void,
        onQuizPassed: @escaping () -> Void,
        onChapterChange: @escaping (Int) -> Void = { _ in }
    ) {
        self.factory = factory
        self.destinations = destinations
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

    // MARK: Ask (CL-017, CL-016, CL-082)

    /// Whether the reader offers Ask at all — the chapter-end Ask and the
    /// passage "Ask about this" alike. The one predicate: an Ask destination,
    /// and the served `ai_tutor` kill switch not false (OD-19).
    var offersAsk: Bool {
        RemoteKillSwitches.offersAsk(
            hasDestination: destinations.askRepository != nil,
            flags: destinations.featureFlags()
        )
    }

    /// Presents Ask for the chapter `reader` shows, with `passage` quoted into
    /// the editable question (OD-31). Nothing is sent: the reader taps Send, and
    /// the model's consent gate decides first (OD-09).
    func presentAsk(from reader: ReaderModel, passage: String?) {
        guard reader === self.reader, let repository = destinations.askRepository else { return }
        let manifest = reader.navModel?.manifest
        let model = AskTheBookModel(
            bookId: reader.bookId,
            bookTitle: manifest?.title,
            repository: repository,
            chapterCount: manifest?.chapterCount
                ?? manifest.flatMap { $0.chapters.isEmpty ? nil : $0.chapters.count },
            chapterNumber: reader.chapterNumber
        )
        if let passage { model.inputText = ReadingFlowPassageQuote.prefill(passage) }
        let chapter = reader.chapterNumber
        model.onJumpToChapter = { [weak self] cited in
            self?.followCitation(toChapter: cited, askedFrom: chapter, passage: passage)
        }
        sheet = .ask(ReadingFlowAsk(model: model, chapterNumber: chapter, passage: passage))
    }

    /// A citation chip tapped in the reader's Ask: closes Ask first, then moves
    /// this same reader. Another chapter opens through the NAV path. The chapter
    /// on screen jumps to the asked-about passage, washed, only when that passage
    /// resolves to exactly one block; otherwise the reader stays on the chapter
    /// with no wash and claims no passage. Citations are chapter numbers parsed
    /// from the answer's text (`AskCitations`); the stream carries no snippet.
    func followCitation(toChapter cited: Int, askedFrom chapter: Int, passage: String?) {
        sheet = nil
        guard cited == reader.chapterNumber else {
            open(chapter: cited)
            return
        }
        guard cited == chapter, let passage,
              case .loaded(let controls) = reader.phase,
              let block = ReaderCitationResolver.blockIndex(for: passage, in: controls.blocks) else { return }
        controls.jumpToCitation(blockIndex: block)
    }

    // MARK: Book preferences (CL-081)

    /// Presents the book's preferences sheet with the inputs Book Detail gives it.
    func presentBookPreferences(for reader: ReaderModel) {
        guard reader === self.reader else { return }
        sheet = .preferences(ReadingFlowPreferences(model: BookPreferencesModel(
            bookId: reader.bookId,
            variantFamily: reader.variantFamily,
            store: factory.store,
            preferences: factory.preferences
        )))
    }

    private func adoptSavedBookPreferences() {
        guard case .loaded(let controls) = reader.phase else { return }
        controls.adoptSavedBookPreferences()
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
        // Chapter end → Ask, and the passage "Ask about this" (OD-31): drawn only
        // while there is an Ask destination; nil withdraws both.
        if flow.offersAsk {
            reader.onAsk = { [weak reader, weak flow] in
                guard let reader else { return }
                flow?.presentAsk(from: reader, passage: nil)
            }
            reader.onAskAboutSelection = { [weak reader, weak flow] passage in
                guard let reader else { return }
                flow?.presentAsk(from: reader, passage: passage)
            }
        } else {
            reader.onAsk = nil
            reader.onAskAboutSelection = nil
        }
        // The toolbar's "Book reading preferences".
        reader.onShowBookPreferences = { [weak reader, weak flow] in
            guard let reader else { return }
            flow?.presentBookPreferences(for: reader)
        }
        // The toolbar's "Recommended" hint: the reader shows only a confident,
        // server-answered recommendation for a variant this chapter has.
        reader.fetchDepthRecommendation = flow.destinations.depthRecommendation
        // A server-graded pass: re-read the unlock from the side-effect-free
        // `GET /book/me/progress`, so Next and the next contents row enable from
        // server data (invariant 9).
        reader.onLoopComplete = { [weak reader] in
            reader?.refreshServerProgress()
        }
    }
}
