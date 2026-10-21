import CoreKit
import Foundation
import Models
import Persistence
import ReaderFeature
import Testing
@testable import AppFeature

// CL-034 / CL-012 — the quiz's pass "Continue" (VoiceOver: "Continue to the next
// chapter") ran `quizContext = nil; onDismiss()`, which tore the reader down and
// dropped the reader on the tab shell; and `notifyLoopComplete()` had only a
// preview caller, so the Chapter Complete overlay never appeared.
//
// These tests drive the callbacks the reading flow hands `QuizView`
// (`ReadingFlowModel.quizCallbacks(for:)`, the only place `ReadingFlowView`
// gets them). Both QuizFeature paths that call `onContinue` are reachable only
// from a server-confirmed pass (`QuizResultView` pass actions; `QuizView`
// `.continueUnlocked` needs `recorded == .passed && unlockConfirmed`), and
// `onQuizPassed` fires on the appearance of a server-graded passed result.

@MainActor
@Suite("Reading flow quiz continue and loop completion (CL-034, CL-012)", .serialized)
struct ReadingFlowQuizContinueTests {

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

    private static func repository(chapters: Int, unlockedThrough: Int) -> FakeReaderRepository {
        let repo = FakeReaderRepository()
        repo.manifestResponse = .success(manifest(chapters: chapters))
        for n in 1...chapters {
            repo.chapterResponsesByNumber[n] = .success(FakeReaderRepository.makeChapterResponse(
                number: n, chapterId: "ch-\(n)", title: "Chapter \(n) title", unlockedThrough: unlockedThrough
            ))
        }
        return repo
    }

    /// The `GET /book/me/progress` row after passing chapter `passed`
    /// (`_lib/quiz-session.ts:313-320`: N + 1 is unlocked even past the last chapter).
    private static func progressAfterPassing(_ passed: Int) -> BookProgress {
        BookProgress(
            currentChapterNumber: passed + 1,
            unlockedThroughChapterNumber: passed + 1,
            completedChapters: Array(1...passed),
            bestScoreByChapter: [:],
            preferredVariant: nil,
            progressRev: nil
        )
    }

    private final class HostRecord {
        var dismissed = 0
        var quizPassed = 0
    }

    private static func makeFlow(_ repo: FakeReaderRepository, chapter: Int, host: HostRecord) -> ReadingFlowModel {
        let suite = "ReadingFlowQuizContinueTests.\(UUID().uuidString)"
        let factory = ReadingFlowReaderFactory(
            bookId: bookId,
            variantFamily: .emh,
            readerRepository: repo,
            annotationRepository: nil,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "q."),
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
            onDismiss: { host.dismissed += 1 },
            onQuizPassed: { host.quizPassed += 1 }
        )
    }

    private static func settle(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<3_000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    /// Loads the reader on screen, as `ReaderView.task` does, until it is readable.
    private static func show(_ flow: ReadingFlowModel, expectContents: Bool = true) async {
        let reader = flow.reader
        reader.load()
        #expect(await settle {
            guard case .loaded = reader.phase else { return false }
            return !expectContents || reader.navModel != nil
        }, "chapter \(reader.chapterNumber) never became readable")
    }

    /// Taps the chapter-end "Take the quiz" and returns the quiz the flow presented.
    private static func takeQuiz(_ flow: ReadingFlowModel) throws -> QuizContext {
        let takeQuiz = try #require(flow.reader.onTakeQuiz, "the reader host assigned no quiz action")
        takeQuiz()
        guard case .quiz(let context)? = flow.sheet else {
            Issue.record("Take the quiz presented no quiz sheet")
            throw CancellationError()
        }
        #expect(context.chapterNumber == flow.reader.chapterNumber)
        return context
    }

    // MARK: - C: Continue after a pass opens N + 1 inside the reader

    @Test("Continue after a pass dismisses the quiz and opens the next chapter in the same reader, never closing it",
          .timeLimit(.minutes(1)))
    func continueAfterPassOpensNextChapterAndNeverDismisses() async throws {
        let repo = Self.repository(chapters: 3, unlockedThrough: 1)
        repo.bookProgressResponse = .success(Self.progressAfterPassing(1))
        let host = HostRecord()
        let flow = Self.makeFlow(repo, chapter: 1, host: host)
        await Self.show(flow)

        let quiz = flow.quizCallbacks(for: try Self.takeQuiz(flow))
        quiz.onQuizPassed()
        quiz.onContinue()

        #expect(flow.sheet == nil, "Continue left the quiz on screen")
        #expect(host.dismissed == 0, "Continue closed the reader")
        #expect(flow.reader.chapterNumber == 2, "Continue left the reader on chapter 1")
        await Self.show(flow)
        #expect(repo.chapterRequests == [1, 2])
    }

    // MARK: - D: no confirmed next chapter, no navigation

    @Test("on the last chapter, or with no manifest, Continue keeps the reader on N, never navigates, and never dismisses",
          .timeLimit(.minutes(1)))
    func continueOnLastChapterOrUnknownManifestStaysOnN() async throws {
        // Last chapter: the server still reports N + 1 as unlocked.
        let last = Self.repository(chapters: 2, unlockedThrough: 2)
        last.bookProgressResponse = .success(Self.progressAfterPassing(2))
        let host = HostRecord()
        let flow = Self.makeFlow(last, chapter: 2, host: host)
        await Self.show(flow)
        let nav = try #require(flow.reader.navModel)
        let quiz = flow.quizCallbacks(for: try Self.takeQuiz(flow))
        quiz.onQuizPassed()
        #expect(await Self.settle { nav.progress.unlockedThroughChapterNumber == 3 },
                "the server's post-pass progress never reached the contents")
        let onLast = flow.reader
        quiz.onContinue()
        #expect(flow.sheet == nil)
        #expect(flow.reader === onLast, "Continue navigated past the last chapter")
        #expect(host.dismissed == 0, "Continue closed the reader on the last chapter")
        #expect(onLast.isLoopComplete, "the completion state was lost")
        #expect(last.chapterRequests == [2])

        // Unknown manifest: nothing confirms a next chapter.
        let unknown = Self.repository(chapters: 3, unlockedThrough: 2)
        unknown.manifestResponse = .failure(URLError(.notConnectedToInternet))
        unknown.bookProgressResponse = .success(Self.progressAfterPassing(1))
        let host2 = HostRecord()
        let flow2 = Self.makeFlow(unknown, chapter: 1, host: host2)
        await Self.show(flow2, expectContents: false)
        let quiz2 = flow2.quizCallbacks(for: try Self.takeQuiz(flow2))
        quiz2.onQuizPassed()
        let onFirst = flow2.reader
        quiz2.onContinue()
        #expect(flow2.sheet == nil)
        #expect(flow2.reader === onFirst, "Continue navigated with no manifest to confirm a next chapter")
        #expect(host2.dismissed == 0)
        #expect(unknown.chapterRequests == [1])
    }

    // MARK: - E: the Chapter Complete moment

    @Test("a confirmed pass raises Chapter Complete, with its Continue only when a next chapter exists",
          .timeLimit(.minutes(1)))
    func confirmedPassRaisesCompletionWithContinueOnlyWhenNextExists() async throws {
        let repo = Self.repository(chapters: 3, unlockedThrough: 1)
        repo.bookProgressResponse = .success(Self.progressAfterPassing(1))
        let host = HostRecord()
        let flow = Self.makeFlow(repo, chapter: 1, host: host)
        await Self.show(flow)
        let quiz = flow.quizCallbacks(for: try Self.takeQuiz(flow))
        #expect(!flow.reader.isLoopComplete)

        quiz.onQuizPassed()
        #expect(flow.reader.isLoopComplete, "a server-graded pass raised no Chapter Complete")
        #expect(host.quizPassed == 1, "the host's own pass effect (the review prompt) was dropped")
        let continueToNext = try #require(flow.reader.onContinueToNextChapter,
                                          "Chapter Complete offers no Continue although chapter 2 exists")
        // "Stay Here" keeps the reader where it is.
        flow.reader.dismissLoopComplete()
        #expect(flow.reader.chapterNumber == 1)

        // The overlay's Continue takes the navigation path.
        continueToNext()
        #expect(flow.reader.chapterNumber == 2)
        #expect(host.dismissed == 0)

        // The last chapter: Chapter Complete, and no Continue to a chapter that does not exist.
        let lastRepo = Self.repository(chapters: 3, unlockedThrough: 3)
        lastRepo.bookProgressResponse = .success(Self.progressAfterPassing(3))
        let lastFlow = Self.makeFlow(lastRepo, chapter: 3, host: HostRecord())
        await Self.show(lastFlow)
        let lastQuiz = lastFlow.quizCallbacks(for: try Self.takeQuiz(lastFlow))
        lastQuiz.onQuizPassed()
        #expect(lastFlow.reader.isLoopComplete)
        #expect(lastFlow.reader.onContinueToNextChapter == nil,
                "Chapter Complete offers 'Continue to Next Chapter' on the last chapter")
    }

    // MARK: - Invariant 9: Next unlocks from server data after a pass

    @Test("after a pass, Next unlocks from the side-effect-free progress read, never a chapter GET",
          .timeLimit(.minutes(1)))
    func passRefreshesNextFromTheSideEffectFreeProgressRead() async throws {
        let repo = Self.repository(chapters: 3, unlockedThrough: 1)
        repo.bookProgressResponse = .success(Self.progressAfterPassing(1))
        let flow = Self.makeFlow(repo, chapter: 1, host: HostRecord())
        await Self.show(flow)
        let nav = try #require(flow.reader.navModel)
        #expect(!nav.canGoNext, "Next was enabled before the server unlocked chapter 2")

        let quiz = flow.quizCallbacks(for: try Self.takeQuiz(flow))
        quiz.onQuizPassed()
        #expect(await Self.settle { nav.canGoNext }, "Next stayed disabled after the server unlocked chapter 2")
        #expect(repo.bookProgressCalls == 1)
        #expect(repo.chapterRequests == [1], "the refresh sent a chapter GET (an 'open' with server side effects)")
        #expect(flow.reader.isKnowledgeComplete, "the server's completed chapters were not adopted")
    }
}
