import AIFeature
import AuthKit
import CoreKit
import Foundation
import Models
import Networking
import Persistence
import QuizFeature
import ReaderFeature
import SwiftUI
import Testing
@testable import AppFeature

// CL-017, CL-016, CL-082 and the reader depth hook (W2-AI-ASK's CL-124 residual).
//
// The chapter-end Ask, the long-press "Ask about this" and the toolbar's depth
// hint had no production assignment: `ReaderModel.onAsk`,
// `onAskAboutSelection` and `fetchDepthRecommendation` were never set by a host,
// and `jumpToCitation(blockIndex:)` had no caller. These tests drive the
// production composition the reader cover renders (`ReadingFlowModel` +
// `ReadingFlowWiring`) with the session-shaped inputs `AppRootView` passes,
// against `FakeReaderRepository`, `FakeAnnotationRepository` and
// `FakeAIRepository` (no test-declared repository conformer).
//
// `ReaderView` calls `load()` from its `.task`; with no view here, the tests call
// it for the reader on screen, as the view would.

@MainActor
@Suite("Reading flow Ask, citations and depth hook (CL-017, CL-016, CL-082)", .serialized)
struct ReadingFlowAskTests {

    private static let bookId = "atomic-habits"

    /// Six distinct key takeaways, so a passage can sit several blocks below
    /// the reading line.
    private static let takeaways = [
        "Habits are the compound interest of self-improvement.",
        "Goals are good for setting a direction, but systems are best for making progress.",
        "You do not rise to the level of your goals; you fall to the level of your systems.",
        "Every action you take is a vote for the type of person you wish to become.",
        "Environment is the invisible hand that shapes human behaviour.",
        "The most practical way to change who you are is to change what you do.",
    ]

    private static func chapterResponse(_ number: Int, unlockedThrough: Int) -> ChapterResponse {
        let points = takeaways.map { text in
            #"{"point":{"gentle":"\#(text)","direct":"\#(text)","competitive":"\#(text)"},"moreDetails":null}"#
        }.joined(separator: ",")
        let body = "Body of chapter \(number)."
        let json = """
        {
            "chapter": {
                "chapterId": "ch-\(number)", "number": \(number), "title": "Chapter \(number) title",
                "readingTimeMinutes": 10, "activeVariant": "medium",
                "availableVariants": ["easy", "medium", "hard"],
                "content": {
                    "chapterBreakdown": { "gentle": "\(body)", "direct": "\(body)", "competitive": "\(body)" },
                    "keyTakeaways": [\(points)]
                },
                "contentVariants": {},
                "examples": []
            },
            "progress": {
                "currentChapterNumber": \(number), "unlockedThroughChapterNumber": \(unlockedThrough),
                "completedChapters": [], "bestScoreByChapter": {}
            }
        }
        """
        // swiftlint:disable:next force_try
        return try! JSONDecoder.chapterFlow.decode(ChapterResponse.self, from: Data(json.utf8))
    }

    private static func manifest(chapters: Int) -> BookManifest {
        BookManifest(
            bookId: bookId, title: "Atomic Habits", author: "James Clear", categories: [], tags: [],
            cover: Cover(emoji: "📘", color: "#000000"), variantFamily: .emh, status: "published",
            latestVersion: 1, currentPublishedVersion: 1, updatedAt: "2026-01-01T00:00:00Z",
            chapters: (1...chapters).map {
                BookManifestChapter(
                    chapterId: "ch-\($0)", number: $0, title: "Chapter \($0) title",
                    readingTimeMinutes: 10, chapterKey: nil, quizKey: nil
                )
            },
            totalReadingTimeMinutes: nil, chapterCount: chapters
        )
    }

    private static func repository(chapters: Int = 2, unlockedThrough: Int = 2) -> FakeReaderRepository {
        let repo = FakeReaderRepository()
        repo.manifestResponse = .success(manifest(chapters: chapters))
        for n in 1...chapters {
            repo.chapterResponsesByNumber[n] = .success(chapterResponse(n, unlockedThrough: unlockedThrough))
        }
        return repo
    }

    /// A fake AI repository whose consent namespace has never been granted.
    private static func aiRepository(depth: DepthRecommendation? = FakeAIRepository.sampleDepthRecommendation) -> FakeAIRepository {
        FakeAIRepository(depth: depth, accountID: "u-reader", consentNamespace: "reader-ask-\(UUID().uuidString)")
    }

    private static func makeFlow(
        _ repo: FakeReaderRepository,
        chapter: Int = 1,
        destinations: ReadingFlowDestinations,
        chapterApplyAvailable: Bool = false,
        onDismiss: @escaping () -> Void = {},
        onChapterChange: @escaping (Int) -> Void = { _ in }
    ) -> ReadingFlowModel {
        let suite = "ReadingFlowAskTests.\(UUID().uuidString)"
        let factory = ReadingFlowReaderFactory(
            bookId: bookId,
            variantFamily: .emh,
            readerRepository: repo,
            annotationRepository: FakeAnnotationRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "k."),
            store: KeyValueStore(defaults: UserDefaults(suiteName: suite + ".kv")!),
            workPermit: SessionWorkPermit(),
            reachability: ReachabilityService(),
            analytics: NoopAnalyticsClient(),
            connectivityCheck: { true }
        )
        return ReadingFlowModel(
            chapter: chapter,
            factory: factory,
            chapterApplyAvailable: chapterApplyAvailable,
            destinations: destinations,
            onDismiss: onDismiss,
            onQuizPassed: {},
            onChapterChange: onChapterChange
        )
    }

    /// Bounded wall-clock poll (~3 s, never a hang); the caller asserts the result.
    private static func settle(_ condition: @MainActor () async -> Bool) async -> Bool {
        for _ in 0..<3_000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await condition()
    }

    /// What `ReaderView.task` does for the reader on screen; returns its controls.
    private static func show(_ flow: ReadingFlowModel) async throws -> ReaderControlsModel {
        let reader = flow.reader
        reader.load()
        #expect(await settle { reader.navModel != nil && reader.annotationModel != nil },
                "chapter \(reader.chapterNumber) never loaded")
        guard case .loaded(let controls) = reader.phase else {
            Issue.record("chapter \(reader.chapterNumber) is not loaded")
            throw CancellationError()
        }
        return controls
    }

    private static func presentedAsk(_ flow: ReadingFlowModel) -> ReadingFlowAsk? {
        if case .ask(let ask) = flow.sheet { return ask }
        return nil
    }

    // MARK: - H: the passage Ask quotes the passage into the editable question

    @Test("the passage Ask opens Ask with the passage quoted in the editable question, within the cap, and sends nothing",
          .timeLimit(.minutes(1)))
    func passageAskPresentsAskWithThePassageQuotedInTheEditableQuestion() async throws {
        let ai = Self.aiRepository()
        let flow = Self.makeFlow(Self.repository(), destinations: ReadingFlowDestinations(aiRepository: ai))
        _ = try await Self.show(flow)
        let annotations = try #require(flow.reader.annotationModel)
        let menuItem = try #require(annotations.onAskAboutSelection, "the long-press Ask item is withdrawn although Ask exists")

        // The production long-press path: AnnotatedBlock → AnnotationModel → ReaderModel → host.
        let passage = Self.takeaways[0]
        menuItem(passage)
        let ask = try #require(Self.presentedAsk(flow), "Ask about this presented nothing")
        let model = ask.model
        #expect(model.bookId == Self.bookId)
        #expect(model.bookTitle == "Atomic Habits")
        #expect(model.chapterCount == 2)
        #expect(ask.chapterNumber == 1)
        #expect(model.chapterNumber == 1, "the passage Ask does not send the chapter on screen")
        #expect(model.inputText == "\u{201C}\(passage)\u{201D}\n\n", "the passage is not quoted into the question")
        // OD-31: no second field the reader cannot see, and no grounding claim.
        #expect(model.selectionContext == nil)
        // Nothing has been sent.
        #expect(model.phase == .idle)
        #expect(model.askingQuestion == nil)
        #expect(model.messages.isEmpty)

        // Sending goes through the OD-09 gate: no consent, so the disclosure
        // comes up first and still nothing is sent.
        model.inputText += "Why does this compound?"
        await model.sendQuestion()
        #expect(model.isDisclosurePresented, "the reader Ask skipped the consent gate")
        #expect(model.askingQuestion == nil)
        #expect(model.messages.isEmpty)
    }

    @Test("a passage longer than the quote budget is clipped, visibly marked, and leaves room for the question",
          .timeLimit(.minutes(1)))
    func longPassageIsClippedVisiblyWithinTheCap() async throws {
        let flow = Self.makeFlow(Self.repository(), destinations: ReadingFlowDestinations(aiRepository: Self.aiRepository()))
        _ = try await Self.show(flow)
        let longPassage = String(repeating: "Small habits compound into remarkable results over time. ", count: 20)
        flow.reader.annotationModel?.askAbout(longPassage)
        let model = try #require(Self.presentedAsk(flow)?.model)

        let text = model.inputText
        #expect(text.hasPrefix("\u{201C}Small habits compound"))
        #expect(text.contains("[\u{2026}]\u{201D}"), "a clipped quote is not marked as clipped: \(text)")
        #expect(text.utf16.count <= ReadingFlowPassageQuote.quoteBudget)
        #expect(AskTheBookModel.maxQuestionLength - text.utf16.count >= 200, "no room is left for the question")
        #expect(model.selectionContext == nil)
        #expect(model.phase == .idle)
        #expect(model.messages.isEmpty)
    }

    // MARK: - I: every drawn chapter-end action is wired, on N and on M

    @Test("every chapter-end action is drawn exactly when it opens its destination, on chapter N and after a switch to M",
          .timeLimit(.minutes(1)))
    func productionComposedReaderHasEveryDrawnChapterEndActionWired() async throws {
        let audioRepository = FakeAudioRepository(
            plan: .makeFake(bookId: Self.bookId, chapterNumber: 1, segmentDurations: [])
        )
        let suite = "ReadingFlowAskTests.player.\(UUID().uuidString)"
        let audio = AudioPlayerModel(
            player: AudioPlayer(repository: audioRepository),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "p."),
            offersListen: { true }
        )
        let flow = Self.makeFlow(
            Self.repository(),
            destinations: ReadingFlowDestinations(aiRepository: Self.aiRepository()),
            chapterApplyAvailable: true
        )
        flow.updateNarration(audio: audio) {}

        for expected in [1, 2] {
            _ = try await Self.show(flow)
            let reader = flow.reader
            #expect(reader.chapterNumber == expected)

            // Ask: drawn, and opens Ask for this book on this chapter.
            let onAsk = try #require(reader.onAsk, "chapter \(expected): Ask is not wired")
            onAsk()
            let ask = try #require(Self.presentedAsk(flow), "chapter \(expected): Ask opened nothing")
            #expect(ask.model.bookId == Self.bookId)
            #expect(ask.chapterNumber == expected)
            #expect(ask.model.chapterNumber == expected, "chapter \(expected): Ask does not send the chapter on screen")
            #expect(ask.passage == nil)
            #expect(ask.model.inputText.isEmpty)
            flow.sheet = nil

            // Listen (W1-AUDIO-DOWNLOADS' predicate): plays this chapter.
            let onListen = try #require(reader.onListen, "chapter \(expected): Listen is not wired")
            onListen()
            #expect(await Self.settle {
                await audioRepository.planFetchHistory.contains { $0.chapterNumber == expected }
            }, "chapter \(expected): Listen made no request for this chapter")

            // Reflect (W2-SURFACES' gate): opens this chapter's sheet.
            let onReflect = try #require(reader.onReflect, "chapter \(expected): Reflect is not wired")
            onReflect()
            guard case .apply(let request) = flow.sheet else {
                Issue.record("chapter \(expected): Reflect opened nothing")
                return
            }
            #expect(request.chapterNumber == expected)
            flow.sheet = nil

            if expected == 1 { reader.navModel?.goToNextChapter() }
        }
        await audio.stopForSessionBoundary()

        // Without an Ask destination Ask is absent everywhere, while Listen and
        // Reflect keep following their own owners' predicates.
        let bare = Self.makeFlow(Self.repository(), destinations: ReadingFlowDestinations(), chapterApplyAvailable: true)
        _ = try await Self.show(bare)
        #expect(bare.reader.onAsk == nil, "Ask is drawn with no Ask destination")
        #expect(bare.reader.onAskAboutSelection == nil)
        #expect(bare.reader.annotationModel?.onAskAboutSelection == nil, "the long-press Ask is drawn with no destination")
        #expect(bare.reader.onListen == nil, "Listen is drawn with no player")
        #expect(bare.reader.onReflect != nil)
    }

    // MARK: - K: a citation moves the same reader

    @Test("a same-chapter citation with a resolvable passage jumps and washes; otherwise it stays at chapter level",
          .timeLimit(.minutes(1)))
    func sameChapterCitationWithResolvableSnippetJumpsAndWashes() async throws {
        var dismissed = 0
        let flow = Self.makeFlow(
            Self.repository(),
            destinations: ReadingFlowDestinations(aiRepository: Self.aiRepository()),
            onDismiss: { dismissed += 1 }
        )
        let controls = try await Self.show(flow)
        let reader = flow.reader
        let passage = Self.takeaways[5]
        let target = try #require(ReaderCitationResolver.blockIndex(for: passage, in: controls.blocks))
        #expect(target > 2, "the fixture must put the passage beyond a paragraph of the reading line")

        reader.annotationModel?.askAbout(passage)
        let ask = try #require(Self.presentedAsk(flow))
        ask.model.jumpToChapter(1)  // a citation chip for the chapter on screen

        #expect(flow.sheet == nil, "the Ask sheet stayed up over the jump")
        #expect(flow.reader === reader, "a same-chapter citation replaced the reader")
        #expect(controls.pendingScrollAnchor == target, "the jump did not carry the reader to the passage")
        #expect(controls.citationWash.isWashing == false, "the wash was painted before the reader landed")
        controls.reportVisibleTopBlock(target)  // the column's measured landing
        #expect(controls.citationWash.blockIndex == target, "the landed passage is not washed")
        #expect(dismissed == 0)

        // The chapter-end Ask carries no passage: its chip claims no block.
        controls.clearCitationWash()
        controls.clearPendingAnchor()
        flow.reader.onAsk?()
        try #require(Self.presentedAsk(flow)).model.jumpToChapter(1)
        #expect(flow.sheet == nil)
        #expect(flow.reader === reader)
        #expect(controls.pendingScrollAnchor == nil, "a chapter-level citation moved the reader")
        controls.reportVisibleTopBlock(0)
        #expect(controls.citationWash.isWashing == false, "a chapter-level citation washed a block")

        // A passage that matches no single block is chapter-level too
        // ("you" is in three of the takeaways).
        flow.reader.annotationModel?.askAbout("you")
        try #require(Self.presentedAsk(flow)).model.jumpToChapter(1)
        #expect(controls.pendingScrollAnchor == nil, "an ambiguous passage moved the reader")
        #expect(controls.citationWash.isWashing == false)
    }

    @Test("a citation for another chapter closes Ask first and navigates the same reader",
          .timeLimit(.minutes(1)))
    func otherChapterCitationNavigatesTheSameReader() async throws {
        var dismissed = 0
        var sheetUpAtSwitch: [Bool] = []
        weak var weakFlow: ReadingFlowModel?
        let flow = Self.makeFlow(
            Self.repository(),
            destinations: ReadingFlowDestinations(aiRepository: Self.aiRepository()),
            onDismiss: { dismissed += 1 },
            onChapterChange: { _ in sheetUpAtSwitch.append(weakFlow?.sheet != nil) }
        )
        weakFlow = flow
        _ = try await Self.show(flow)

        flow.reader.annotationModel?.askAbout(Self.takeaways[5])
        try #require(Self.presentedAsk(flow)).model.jumpToChapter(2)

        #expect(flow.reader.chapterNumber == 2, "a chapter-2 citation left the reader on chapter 1")
        #expect(flow.sheet == nil)
        #expect(sheetUpAtSwitch == [false], "the reader moved under the open Ask sheet")
        #expect(dismissed == 0, "a citation closed the reader")
        let controls = try await Self.show(flow)
        #expect(controls.resolvedChapter.title == "Chapter 2 title")
        // Chapter level: chapter 2 opens with no wash and no passage claim.
        #expect(controls.citationWash.isWashing == false)
    }

    // MARK: - X: the depth hook reaches the session's AI repository

    /// Records the book ids the reader's depth fetch was asked for.
    private final class DepthCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []
        func record(_ id: String) { lock.withLock { ids.append(id) } }
        var all: [String] { lock.withLock { ids } }
    }

    @Test("the production reader's depth hint comes from the session's AI repository, and only when confident",
          .timeLimit(.minutes(1)))
    func productionReaderWiresDepthRecommendationFromTheSessionRepository() async throws {
        // The production composition with the session repository (a fake): a
        // confident server answer for a variant the chapter has shows the hint.
        var destinations = ReadingFlowDestinations(
            aiRepository: Self.aiRepository(depth: DepthRecommendation(recommendedDepth: .hard, confidence: 0.9))
        )
        let fetch = try #require(destinations.depthRecommendation, "no depth fetch from the session repository")
        let calls = DepthCalls()
        destinations.depthRecommendation = { id in
            calls.record(id)
            return try await fetch(id)
        }
        let flow = Self.makeFlow(Self.repository(), destinations: destinations)
        #expect(flow.reader.fetchDepthRecommendation != nil, "the reader's depth hook is not wired")
        let controls = try await Self.show(flow)
        #expect(await Self.settle { controls.recommendedVariant == .hard },
                "the server's confident recommendation never reached the toolbar")
        #expect(calls.all == [Self.bookId])

        // The chapter a switch opens is wired the same way.
        flow.reader.navModel?.goToNextChapter()
        #expect(flow.reader.fetchDepthRecommendation != nil)

        // A low-confidence answer shows no hint; nor does a failed fetch.
        for depth in [FakeAIRepository.lowConfidenceDepthRecommendation, nil] {
            let quiet = Self.makeFlow(Self.repository(), destinations: ReadingFlowDestinations(aiRepository: Self.aiRepository(depth: depth)))
            let quietControls = try await Self.show(quiet)
            try await Task.sleep(for: .milliseconds(100))
            #expect(quietControls.recommendedVariant == nil, "an unconfirmed recommendation shows a hint")
        }
    }

    // MARK: - S: the reader's Ask can save to the Notebook (W3-NOTEBOOK invariant 22)

    // `canSaveToNotebook` is `modelContext != nil`, and `presentAsk` passes no
    // context: the store reaches the reader's Ask only as its destination
    // repository's `historyContainer`, the same path Book Detail's Ask takes.
    // These pin each link of that path, so dropping any one of them withdraws
    // "Save to Notebook" from the reader with a red test.

    /// The production account graph (`DefaultSessionScopeFactory`), built but
    /// never activated, so nothing reaches a network.
    private static func productionGraph(root: URL) async throws -> SessionPrivateGraph {
        let config = makeTestValidatedConfig()
        let subject = "reader-ask-store-\(UUID().uuidString)"
        let identity = try #require(SessionIdentity(subject: subject, username: "Reader", email: nil, source: .cognitoUserPool))
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: StoredTokens(
                idToken: "id-\(subject)", accessToken: "access-\(subject)",
                refreshToken: "refresh-\(subject)", expiresAt: Date().addingTimeInterval(3_600)
            )),
            refresher: StubTokenRefresher(),
            hermeticIdentity: identity
        )
        let factory = DefaultSessionScopeFactory(
            config: config,
            apiClientFactory: LiveAPIClientFactory(
                config: config.value, session: URLSession(configuration: .ephemeral), observer: NoopAPIClientObserver()
            ),
            session: session,
            persistenceLoader: InMemoryAccountPersistenceLoader(root: root),
            reachability: ReachabilityService(),
            backgroundBroker: SessionBackgroundWorkBroker()
        )
        let scope = try await factory.make(context: AccountContext(identity: identity, config: config))
        return try #require(scope.graph)
    }

    @Test("the reader's Ask offers Save to Notebook exactly when its destination repository carries an account store",
          .timeLimit(.minutes(1)))
    func readerAskOffersSaveToNotebookOnlyWithTheRepositoryStore() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reader-ask-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try await Self.productionGraph(root: root).persistence.controller.container
        let stored = FakeAIRepository(accountID: "u-reader", consentNamespace: "reader-ask-\(UUID().uuidString)", historyContainer: container)

        let flow = Self.makeFlow(Self.repository(), destinations: ReadingFlowDestinations(aiRepository: stored))
        _ = try await Self.show(flow)
        flow.reader.onAsk?()
        let chapterEnd = try #require(Self.presentedAsk(flow)?.model, "the chapter-end Ask presented nothing")
        #expect(chapterEnd.canSaveToNotebook, "the reader's Ask has no store, so Save to Notebook is withdrawn")
        #expect(chapterEnd.historyContainer === container, "the reader's Ask keeps its thread outside the repository's store")
        // Dismiss the chapter-end Ask first, so only a passage Ask can satisfy what follows.
        flow.sheet = nil
        flow.reader.annotationModel?.askAbout(Self.takeaways[0])
        let passageAsk = try #require(Self.presentedAsk(flow), "Ask about this presented nothing")
        #expect(passageAsk.passage == Self.takeaways[0], "the presented Ask is not the passage Ask")
        #expect(passageAsk.model !== chapterEnd, "the passage Ask reused the chapter-end model")
        #expect(passageAsk.model.canSaveToNotebook, "the passage Ask has no store")
        #expect(passageAsk.model.historyContainer === container, "the passage Ask keeps its thread outside the repository's store")

        // Control: a repository with no store offers nothing it cannot keep.
        let bare = Self.makeFlow(Self.repository(), destinations: ReadingFlowDestinations(aiRepository: Self.aiRepository()))
        _ = try await Self.show(bare)
        bare.reader.onAsk?()
        let unstored = try #require(Self.presentedAsk(bare)?.model)
        #expect(!unstored.canSaveToNotebook, "Save to Notebook is offered with nowhere to journal the note")
        #expect(unstored.historyContainer == nil)
    }

    @Test("the production session's AI repository carries the account's own store, so the reader's Ask built from it can save to the Notebook",
          .timeLimit(.minutes(1)))
    func productionSessionRepositoryThreadsTheAccountStoreIntoTheReaderAsk() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-reader-ask-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let graph = try await Self.productionGraph(root: root)
        let container = graph.persistence.controller.container
        #expect(graph.aiRepository.historyContainer === container,
                "SessionScope builds the AI repository without the account's store")

        let flow = Self.makeFlow(Self.repository(), destinations: ReadingFlowDestinations(aiRepository: graph.aiRepository))
        _ = try await Self.show(flow)
        flow.reader.onAsk?()
        let model = try #require(Self.presentedAsk(flow)?.model, "the chapter-end Ask presented nothing")
        #expect(model.canSaveToNotebook, "the production reader's Ask does not offer Save to Notebook")
        #expect(model.historyContainer === container, "the production reader's Ask keeps its thread outside the account store")
    }

    @Test("AppRootView gives the reader the session coordinator's AI repository, which is the active graph's")
    func appRootViewPassesTheSessionRepositoryToTheReader() throws {
        func source(_ name: String) throws -> String {
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Sources/AppFeature/\(name)")
            return try String(contentsOf: url, encoding: .utf8)
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.hasPrefix("//") }
                .joined(separator: "\n")
        }
        #expect(try source("AppRootView.swift").contains(
            "destinations: ReadingFlowDestinations(aiRepository: model.sessionCoordinator.aiRepository)"
        ), "the reader cover is not given the session's AI repository")
        #expect(try source("SessionCoordinator.swift").contains(
            "var aiRepository: any AIRepository { requiredGraph.aiRepository }"
        ), "the coordinator's AI repository is not the active graph's")
    }
}

// Chapter end → Reflect → save: the reflections part is ONE row of the chapter
// sheet's `List`, and a `List` row whose buttons keep the automatic style fires
// every one of them for a tap on any. Save then also ran Cancel, which closed the
// composer before the save read it, and nothing was sent
// (`SocialSurfacesJourneyTests.testChapterEndReflectSavesAndReadsBack`, red at the
// wave base). The host hands the sheet a part whose buttons are borderless.
@MainActor
@Suite("Reading flow reflections part is a safe List row")
struct ReadingFlowReflectionsRowTests {

    /// Whether the reflected tree holds a value whose type name contains `name`.
    private func contains(_ name: String, in value: Any, depth: Int = 0) -> Bool {
        if String(reflecting: type(of: value)).contains(name) { return true }
        guard depth < 40 else { return false }
        return Mirror(reflecting: value).children.contains { contains(name, in: $0.value, depth: depth + 1) }
    }

    @Test("the host gives the chapter sheet a reflections part with borderless buttons, and no part when there is none")
    func reflectionsPartButtonsAreHitTestedOneByOne() throws {
        var built: [String] = []
        let part: ReadingFlowView.ReflectionsPartBuilder = { bookId, chapterNumber, examples in
            built.append("\(bookId):\(chapterNumber):\(examples.count)")
            return AnyView(Text("part"))
        }
        let rowSafe = try #require(ReadingFlowView.reflectionsAsOneListRow(part))
        let view = rowSafe("atomic-habits", 3, [])
        #expect(built == ["atomic-habits:3:0"], "the part is built for the chapter it was asked for")
        #expect(contains("BorderlessButtonStyle", in: view), "the part's buttons keep the automatic style inside the List row")
        #expect(!contains("BorderlessButtonStyle", in: part("atomic-habits", 3, [])), "the probe would pass on any part")
        #expect(ReadingFlowView.reflectionsAsOneListRow(nil) == nil, "a session without the part gets none")
    }

    /// The reader cover exactly as `AppRootView` builds it, with `reflections` as given.
    private func readingFlowView(reflections: ReadingFlowView.ReflectionsPartBuilder?) -> ReadingFlowView {
        let suite = "ReadingFlowReflectionsRowTests.\(UUID().uuidString)"
        return ReadingFlowView(
            flow: ReadingFlow(bookId: "atomic-habits", chapterNumber: 3, variantFamily: .emh),
            readerRepository: FakeReaderRepository(),
            quizRepository: FakeQuizRepository(),
            annotationRepository: nil,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "rf."),
            store: KeyValueStore(defaults: UserDefaults(suiteName: suite + ".kv")!),
            workPermit: SessionWorkPermit(),
            reachability: ReachabilityService(),
            backgroundTask: NoReadingBackgroundTime(),
            onDismiss: {},
            reflections: reflections
        )
    }

    // The helper above is only half of the fix: the Apply sheet is built from
    // what the reader cover holds, so a cover that kept the part it was handed
    // would give the sheet the raw part again with the helper still green.
    @Test("the reader cover AppRootView builds holds only the borderless reflections part, never the raw one")
    func readerCoverHandsTheSheetTheRowSafePart() throws {
        var built: [String] = []
        let part: ReadingFlowView.ReflectionsPartBuilder = { bookId, chapterNumber, examples in
            built.append("\(bookId):\(chapterNumber):\(examples.count)")
            return AnyView(Text("part"))
        }
        let cover = readingFlowView(reflections: part)
        let held = try #require(cover.reflections, "the cover dropped the reflections part it was given")
        let view = held("atomic-habits", 3, [])
        #expect(built == ["atomic-habits:3:0"], "the cover's part is not the one AppRootView passed")
        #expect(contains("BorderlessButtonStyle", in: view),
                "the cover holds the raw part, so the Apply sheet's List row fires every button for one tap")
        #expect(readingFlowView(reflections: nil).reflections == nil, "a cover given no part invents one")
    }
}
