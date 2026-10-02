import CoreKit
import Foundation
import Models
import Persistence
import ReaderFeature
import Testing
@testable import AppFeature

// CL-011 — Next, Previous and every unlocked contents row call
// `ChapterNavModel.onNavigateToChapter`, which no production host assigned, so
// all three did nothing. These tests drive the production composition the reader
// cover renders (`ReadingFlowModel` + `ReadingFlowWiring`, the objects
// `ReadingFlowView` holds) against a `FakeReaderRepository` that serves each
// chapter under its own `chapterId`.
//
// `ReaderView` calls `load()` from its `.task`; with no view here, the tests call
// it for the reader on screen, exactly once per chapter, as the view would.

@MainActor
@Suite("Reading flow chapter navigation (CL-011)", .serialized)
struct ReadingFlowNavigationTests {

    private static let bookId = "atomic-habits"

    private static func manifest(chapters: Int) -> BookManifest {
        BookManifest(
            bookId: bookId,
            title: "Atomic Habits",
            author: "James Clear",
            categories: [],
            tags: [],
            cover: Cover(emoji: "📘", color: "#000000"),
            variantFamily: .emh,
            status: "published",
            latestVersion: 1,
            currentPublishedVersion: 1,
            updatedAt: "2026-01-01T00:00:00Z",
            chapters: (1...chapters).map {
                BookManifestChapter(
                    chapterId: "ch-\($0)", number: $0, title: "Chapter \($0) title",
                    readingTimeMinutes: 10, chapterKey: nil, quizKey: nil
                )
            },
            totalReadingTimeMinutes: nil,
            chapterCount: chapters
        )
    }

    /// Every chapter `1...chapters`, each under `ch-<n>`, with the progress the
    /// chapter GET returns beside it.
    private static func repository(chapters: Int, unlockedThrough: Int, current: Int? = nil) -> FakeReaderRepository {
        let repo = FakeReaderRepository()
        repo.manifestResponse = .success(manifest(chapters: chapters))
        for n in 1...chapters {
            repo.chapterResponsesByNumber[n] = .success(FakeReaderRepository.makeChapterResponse(
                number: n, chapterId: "ch-\(n)", title: "Chapter \(n) title",
                unlockedThrough: unlockedThrough, current: current
            ))
        }
        return repo
    }

    private static func makeFlow(
        _ repo: FakeReaderRepository,
        chapter: Int,
        onDismiss: @escaping () -> Void = {},
        onChapterChange: @escaping (Int) -> Void = { _ in }
    ) -> ReadingFlowModel {
        let suite = "ReadingFlowNavigationTests.\(UUID().uuidString)"
        let factory = ReadingFlowReaderFactory(
            bookId: bookId,
            variantFamily: .emh,
            readerRepository: repo,
            annotationRepository: nil,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "n."),
            store: KeyValueStore(defaults: UserDefaults(suiteName: suite + ".kv")!),
            workPermit: SessionWorkPermit(),
            reachability: ReachabilityService(),
            analytics: NoopAnalyticsClient(),
            connectivityCheck: { true }
        )
        return ReadingFlowModel(
            chapter: chapter,
            factory: factory,
            chapterApplyAvailable: false,
            onDismiss: onDismiss,
            onQuizPassed: {},
            onChapterChange: onChapterChange
        )
    }

    /// Bounded wall-clock poll (~3 s, never a hang); the caller asserts the result.
    private static func settle(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<3_000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    /// What `ReaderView.task` does for the reader on screen, then its contents.
    private static func show(_ flow: ReadingFlowModel) async throws -> ChapterNavModel {
        let reader = flow.reader
        reader.load()
        #expect(await settle { reader.navModel != nil }, "chapter \(reader.chapterNumber) never loaded its contents")
        return try #require(reader.navModel)
    }

    private static func title(_ reader: ReaderModel) -> String? {
        guard case .loaded(let controls) = reader.phase else { return nil }
        return controls.resolvedChapter.title
    }

    // MARK: - A: the presented reader opens what Next, Previous and the contents ask for

    @Test("Next, Previous and an unlocked contents row open that chapter in the presented reader; a locked row does nothing",
          .timeLimit(.minutes(1)))
    func productionReaderOpensTheRequestedChapter() async throws {
        let repo = Self.repository(chapters: 3, unlockedThrough: 2)
        var dismissed = 0
        var named: [Int] = []
        let flow = Self.makeFlow(repo, chapter: 1, onDismiss: { dismissed += 1 }, onChapterChange: { named.append($0) })

        var nav = try await Self.show(flow)
        #expect(nav.canGoNext)
        nav.goToNextChapter()
        #expect(flow.reader.chapterNumber == 2, "Next left the reader on chapter 1")
        nav = try await Self.show(flow)
        #expect(Self.title(flow.reader) == "Chapter 2 title")

        nav.goToPreviousChapter()
        #expect(flow.reader.chapterNumber == 1, "Previous left the reader on chapter 2")
        nav = try await Self.show(flow)
        #expect(Self.title(flow.reader) == "Chapter 1 title")

        nav.isToCPresented = true
        nav.navigate(to: 2)  // an unlocked contents row (compact sheet and iPad sidebar both call this)
        #expect(flow.reader.chapterNumber == 2, "an unlocked contents row left the reader on chapter 1")
        nav = try await Self.show(flow)

        // Gating stays server truth: chapter 3 is past `unlockedThroughChapterNumber`.
        let onScreen = flow.reader
        nav.navigate(to: 3)
        nav.goToNextChapter()
        #expect(flow.reader === onScreen, "a locked row or a disabled Next replaced the chapter")

        #expect(dismissed == 0, "navigating closed the reader")
        #expect(repo.chapterRequests == [1, 2, 1, 2])
        // Invariant 4: the host is told which chapter is on screen, every time.
        #expect(named == [2, 1, 2])
    }

    // MARK: - U: leaving chapter N commits N before M starts

    @Test("leaving chapter N reports its time once, under its own chapterId, before chapter M's session starts",
          .timeLimit(.minutes(1)))
    func leavingChapterNReportsItsTimeOnceUnderItsChapterIdBeforeMStarts() async throws {
        // The server cursor is on chapter 1, so finishing chapter 2 owes a forward PATCH.
        let repo = Self.repository(chapters: 2, unlockedThrough: 2, current: 1)
        let flow = Self.makeFlow(repo, chapter: 2)
        let nav = try await Self.show(flow)
        let chapterTwo = flow.reader
        #expect(await Self.settle { repo.sessionEventLog == ["start:ch-2"] })

        // Real, observed reading on chapter 2, ending at its last block.
        try await Task.sleep(for: .milliseconds(40))
        chapterTwo.didScrollToBlock(1, blockCount: 2, chapterId: "ch-2")
        try await Task.sleep(for: .milliseconds(20))

        nav.goToPreviousChapter()
        #expect(flow.reader.chapterNumber == 1)
        _ = try await Self.show(flow)
        #expect(await Self.settle { repo.sessionEventLog.contains("start:ch-1") })

        // Chapter 2's time: reported exactly once, under chapter 2's id, and
        // nothing at all under chapter 1's before its own session started.
        let ends = repo.endSessionCalls
        #expect(ends.count == 1, "chapter 2's session ended \(ends.count) times")
        #expect(ends.first?.chapterId == "ch-2")
        #expect((ends.first?.deltaMs ?? 0) > 0, "chapter 2's measured reading was not reported")
        #expect(repo.readingTimeReports.allSatisfy { $0.chapterId == "ch-2" })
        let log = repo.sessionEventLog
        let endN = try #require(log.firstIndex(of: "end:ch-2"), "chapter 2 was never committed: \(log)")
        let startM = try #require(log.firstIndex(of: "start:ch-1"))
        #expect(endN < startM, "chapter 1 started before chapter 2 was committed: \(log)")

        // Its place and its forward cursor were committed too.
        #expect(repo.loadScrollPosition(bookId: Self.bookId, chapterNumber: 2) == 1)
        #expect(await Self.settle { repo.patchCursorCalls.contains { $0.chapterId == "ch-2" } })

        // The old view's own `onDisappear` arrives late. It reports nothing twice
        // and does not touch chapter 1's open session.
        let reportsBefore = repo.readingTimeReports.count
        chapterTwo.onDisappear()
        try await Task.sleep(for: .milliseconds(50))
        #expect(repo.endSessionCalls.count == 1)
        #expect(repo.readingTimeReports.count == reportsBefore)
        #expect(!repo.sessionEventLog.contains("end:ch-1"))
    }

    // MARK: - The server gates the open itself

    @Test("a 403 chapter_locked on the requested chapter shows the designed failure state, never content",
          .timeLimit(.minutes(1)))
    func lockedChapterOpenShowsTheDesignedFailureState() async throws {
        // The client's copy of the progress says chapter 2 is open; the server disagrees.
        let repo = Self.repository(chapters: 2, unlockedThrough: 2)
        repo.chapterResponsesByNumber[2] = .failure(AppError.server(
            code: "chapter_locked", message: "Chapter is locked.", requestId: nil, refusal: .forbidden
        ))
        let flow = Self.makeFlow(repo, chapter: 1)
        let nav = try await Self.show(flow)
        nav.goToNextChapter()
        let chapterTwo = flow.reader
        #expect(chapterTwo.chapterNumber == 2)
        chapterTwo.load()
        #expect(await Self.settle {
            if case .failed = chapterTwo.phase { return true }
            return false
        })
        guard case .failed(let error) = chapterTwo.phase else {
            Issue.record("chapter 2 is not in the failure state: \(chapterTwo.phase)")
            return
        }
        #expect(error.category == .lockedContent)
        #expect(error.title == "Not Unlocked Yet")
    }

    // MARK: - Invariant 4: what the host says is open

    @Test("the host's reading flow names the chapter on screen and keeps the cover's identity")
    func hostBookkeepingNamesTheChapterOnScreen() {
        let opened = ReadingFlow(bookId: Self.bookId, chapterNumber: 1, variantFamily: .emh)
        let moved = opened.showing(chapter: 2)
        #expect(moved.id == opened.id, "a chapter switch would re-present the reader cover")
        #expect(moved.chapterNumber == 2)
        #expect(moved.bookId == opened.bookId)
        #expect(moved.variantFamily == opened.variantFamily)
        // The Handoff dedupe compares by value: a Handoff for chapter 1 must not
        // be swallowed while chapter 2 is on screen.
        #expect(moved != opened)
        #expect(moved == ReadingFlow(bookId: Self.bookId, chapterNumber: 2, variantFamily: .emh))
    }
}
