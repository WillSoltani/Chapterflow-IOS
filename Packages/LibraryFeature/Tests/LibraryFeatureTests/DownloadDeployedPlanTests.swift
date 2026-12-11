import CoreKit
import Foundation
import Fixtures
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import LibraryFeature

// W1-AUDIO-DOWNLOADS target D (CL-002, CL-019): the DOWNLOAD consumer of
// `GET …/audio?mode=plan` decodes the body the deployed route sends.
//
// Each chapter's body is the deployed shape, served as RAW BYTES
// (`.success(Data(json.utf8))`, never `setStub(<Encodable>)`, which would
// round-trip the client model). Deployed source, backend `ef6f6a7ee`:
//   audio/route.ts:549 `new NextResponse(JSON.stringify(result.plan), …)` — the
//     body IS the plan, with no `{ plan }` envelope;
//   audio-narration-core.ts:537-561 — `AudioPlan { version, bookId,
//     chapterNumber, tone, variant, expiresAt, segments }`, each segment
//     `{ segmentId, type, url, contentLength, durationSeconds?, text?,
//     rangeSupported }`;
//   audio-narration-core.ts:639-667 — body segments carry no `text`, and
//     `segmentId` repeats across chapters ("summary") over per-chapter objects.
@MainActor
@Suite("Download — deployed plan contract")
struct DownloadDeployedPlanTests {

    static let bookId = "deployed-plan-book"
    static let account = "account-a"

    /// The deployed body for one chapter, whitespace-free as the route emits it.
    static func deployedPlanBody(chapter: Int) -> String {
        let base = "https://content.example.s3.us-east-1.amazonaws.com/book-content"
        return """
        {"version":1,"bookId":"\(bookId)","chapterNumber":\(chapter),"tone":"direct","variant":"medium","expiresAt":"2026-09-26T18:00:00.000Z","segments":[{"segmentId":"greeting-user-evening","type":"userGreeting","url":"\(base)/audio-segments/names/u1-evening.mp3?X-Amz-Expires=21600&X-Amz-Signature=abc","contentLength":40213,"durationSeconds":2.5,"text":"Good evening, Ada.","rangeSupported":true},{"segmentId":"chapter-number-\(chapter)","type":"chapterNumber","url":"\(base)/audio-segments/chapter-numbers/\(chapter).mp3?X-Amz-Signature=ghi","contentLength":30001,"text":"Chapter \(chapter).","rangeSupported":true},{"segmentId":"summary","type":"summary","url":"\(base)/audio/\(bookId)/\(chapter)/direct/medium/summary.mp3?X-Amz-Signature=jkl","contentLength":2400000,"durationSeconds":150,"rangeSupported":true}]}
        """
    }

    struct Stack {
        let manager: DownloadManager
        let resources: AccountPersistenceResources
        let api: MockAPIClient
        let manifest: BookManifest
    }

    /// A chapter body as the deployed chapter route sends it: the chapter plus
    /// the reader's `progress`, whose `unlockedThroughChapterNumber` is the
    /// server's statement of which chapters this account may fetch
    /// (`content-service.ts:211-243`; every 200 carries it, `route.ts:17-93`).
    static func chapterResponse(number: Int, unlockedThrough: Int) throws -> ChapterResponse {
        let base = try OfflineAudioHarness.chapterResponse(number: number)
        return ChapterResponse(
            chapter: base.chapter,
            progress: BookProgress(
                currentChapterNumber: 1,
                unlockedThroughChapterNumber: unlockedThrough,
                completedChapters: Array(1..<max(1, unlockedThrough)),
                bestScoreByChapter: [:],
                preferredVariant: nil,
                progressRev: nil
            )
        )
    }

    /// Stubs one chapter's chapter, quiz and plan routes. A chapter past the
    /// unlocked boundary answers 403 on the chapter and quiz routes, as
    /// `content-service.ts:235, :268` (`chapter_locked`) do. Its plan stays
    /// servable here although the audio route now runs the same access check
    /// (`audio/route.ts:278-286` at backend `220cc8ae`): a run that asked past
    /// the boundary would then be shown by the request log, not by a refusal.
    static func stubChapter(
        _ number: Int,
        unlockedThrough: Int,
        api: MockAPIClient,
        plan: MockAPIClient.Stub? = nil
    ) async throws {
        let path = "/book/books/\(bookId)/chapters/\(number)"
        if number <= unlockedThrough {
            let chapter = try chapterResponse(number: number, unlockedThrough: unlockedThrough)
            try await api.setStub(chapter, for: path)
            // The quiz route carries the same `progress` (`quiz/route.ts:141`).
            try await api.setStub(
                QuizResponse(quiz: Fixtures.quizSession.quiz, progress: chapter.progress),
                for: "\(path)/quiz"
            )
        } else {
            await api.setStub(.failure(.forbidden), for: path)
            await api.setStub(.failure(.forbidden), for: "\(path)/quiz")
        }
        await api.setStub(plan ?? .success(Data(deployedPlanBody(chapter: number).utf8)), for: "\(path)/audio")
    }

    static func makeStack(
        namespace: String,
        chapters: [Int] = [1, 2],
        unlockedThrough: Int = 2,
        plan: MockAPIClient.Stub? = nil,
        segmentDownloader: WritingSegmentDownloader = WritingSegmentDownloader(),
        availableCapacity: (@Sendable () -> Int64?)? = nil
    ) async throws -> Stack {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "DownloadDeployedPlanTests-\(UUID().uuidString)")
        let resources = try await InMemoryAccountPersistenceLoader(root: root)
            .load(storageNamespace: namespace)
        let defaults = UserDefaults(suiteName: UUID().uuidString) ?? .standard
        let preferences = AppPreferences(defaults: defaults, keyPrefix: "\(namespace).")
        preferences.downloadOverWifiOnly = false
        preferences.downloadStorageLimitGB = 0

        let api = MockAPIClient()
        let manifest = BookManifest(
            bookId: bookId,
            title: "Deployed Plan Book",
            author: "Tester",
            categories: [],
            tags: [],
            cover: nil,
            variantFamily: .unknown(""),
            chapters: chapters.map { number in
                BookManifestChapter(
                    chapterId: "ch-\(number)",
                    number: number,
                    title: "Chapter \(number)",
                    readingTimeMinutes: 5,
                    chapterKey: nil,
                    quizKey: nil
                )
            }
        )
        try await api.setStub(manifest, for: "/book/books/\(bookId)")
        for number in chapters {
            try await stubChapter(number, unlockedThrough: unlockedThrough, api: api, plan: plan)
        }
        let manager = DownloadManager(
            resources: resources,
            apiClient: api,
            preferences: preferences,
            segmentSession: segmentDownloader,
            downloadOperation: nil,
            isOnWifi: { true },
            availableCapacity: availableCapacity
        )
        return Stack(manager: manager, resources: resources, api: api, manifest: manifest)
    }

    /// Runs one download to its end and reports how it ended.
    static func run(_ stack: Stack) async -> (completed: Bool, failure: String?) {
        var failure: String?
        var completed = false
        for await event in await stack.manager.downloadBook(bookId: bookId, userId: account) {
            if case .failed(let message) = event.phase { failure = message }
            if case .complete = event.phase { completed = true }
        }
        return (completed, failure)
    }

    /// The paths requested since `mark` (an index into `recordedEndpoints`).
    static func paths(_ stack: Stack, since mark: Int = 0) async -> [String] {
        await stack.api.recordedEndpoints.dropFirst(mark).map(\.path)
    }

    @Test("a two-chapter download decodes the deployed plan body and completes")
    func audioPhaseDecodesDeployedBody() async throws {
        let stack = try await Self.makeStack(namespace: "deployed-plan-\(UUID().uuidString)")

        var failure: String?
        var completed = false
        for await event in await stack.manager.downloadBook(bookId: Self.bookId, userId: Self.account) {
            if case .failed(let message) = event.phase { failure = message }
            if case .complete = event.phase { completed = true }
        }
        #expect(failure == nil, "the audio phase failed: \(failure ?? "")")
        #expect(completed)

        // Both chapters' plan records are written — the only thing that makes
        // the stored audio playable with no connection.
        let fileStore = stack.resources.downloadFileStore
        for chapter in [1, 2] {
            let key = DownloadedAudioPlanFile.key(bookId: Self.bookId, chapterNumber: chapter)
            #expect(fileStore.exists(key), "chapter \(chapter) has no plan record")
        }

        // Every audio request was the plan GET, one per chapter.
        let planRequests = await stack.api.recordedEndpoints.filter { $0.path.hasSuffix("/audio") }
        #expect(planRequests.count == 2)
        #expect(planRequests.allSatisfy { $0.query == [URLQueryItem(name: "mode", value: "plan")] })

        await stack.manager.cancelAll()
    }
}

// MARK: - V. A Free account's download (CL-002 consequence, invariant 28)

extension DownloadDeployedPlanTests {

    /// The plan route answers 403 `pro_required` to a non-Pro account
    /// (`audio/route.ts:256-259` at backend `220cc8ae`). Until the W8 deploy guarantees that code, a
    /// bare `.forbidden` on the plan GET is still read as that refusal (this
    /// test; the typed reason is the next one). A download is still the book's text
    /// and quizzes: it completes without narration after that ONE refusal.
    @Test("a non-Pro download completes with chapters and quizzes, no narration, and one plan GET")
    func nonProDownloadCompletesWithoutNarration() async throws {
        let stack = try await Self.makeStack(
            namespace: "deployed-plan-free-\(UUID().uuidString)",
            plan: .failure(.forbidden)
        )

        let outcome = await Self.run(stack)
        #expect(outcome.failure == nil, "a Free user's download failed: \(outcome.failure ?? "")")
        #expect(outcome.completed)

        let paths = await Self.paths(stack)
        #expect(paths.filter { $0.hasSuffix("/audio") }.count == 1, "more than one plan GET after the 403")
        for chapter in [1, 2] {
            #expect(paths.contains("/book/books/\(Self.bookId)/chapters/\(chapter)"))
            #expect(paths.contains("/book/books/\(Self.bookId)/chapters/\(chapter)/quiz"))
        }
        #expect(await stack.manager.isDownloaded(bookId: Self.bookId, userId: Self.account))

        // No surface may offer this book's narration offline: nothing the
        // player could play from the device exists for either chapter.
        let store = DownloadedAudioPlanStore(fileStore: stack.resources.downloadFileStore)
        for chapter in [1, 2] {
            if case .playable = store.availability(bookId: Self.bookId, chapterNumber: chapter) {
                Issue.record("chapter \(chapter) claims narration is available offline")
            }
        }
        await stack.manager.cancelAll()
    }

    /// The same refusal as the server sends it once the W8 deploy guarantees the
    /// code: 403 `pro_required` (`audio/route.ts:385-388` at backend `f6c776d`),
    /// which `ErrorEnvelope` maps to the typed reason (V5-19). The download still
    /// completes with text and quizzes after that ONE plan GET.
    @Test("a typed pro_required plan refusal completes the download with text and quizzes")
    func typedProRequiredPlanRefusalCompletesWithTextAndQuizzes() async throws {
        let stack = try await Self.makeStack(
            namespace: "deployed-plan-free-typed-\(UUID().uuidString)",
            plan: .failure(.server(
                code: "pro_required",
                message: "Audio mode requires a Pro subscription",
                requestId: "req-typed4xx000000001",
                refusal: .forbidden
            ))
        )

        let outcome = await Self.run(stack)
        #expect(outcome.failure == nil, "a typed pro_required failed the download: \(outcome.failure ?? "")")
        #expect(outcome.completed)

        let paths = await Self.paths(stack)
        #expect(paths.filter { $0.hasSuffix("/audio") }.count == 1, "more than one plan GET after the typed 403")
        for chapter in [1, 2] {
            #expect(paths.contains("/book/books/\(Self.bookId)/chapters/\(chapter)"))
            #expect(paths.contains("/book/books/\(Self.bookId)/chapters/\(chapter)/quiz"))
        }
        #expect(await stack.manager.isDownloaded(bookId: Self.bookId, userId: Self.account))

        let store = DownloadedAudioPlanStore(fileStore: stack.resources.downloadFileStore)
        for chapter in [1, 2] {
            if case .playable = store.availability(bookId: Self.bookId, chapterNumber: chapter) {
                Issue.record("chapter \(chapter) claims narration is available offline")
            }
        }
        await stack.manager.cancelAll()
    }
}

// MARK: - U. The unlocked boundary (CR2-…-02, invariant 27)

@MainActor
@Suite("Download — only the chapters the server has unlocked")
struct DownloadUnlockedChaptersTests {

    private typealias Plan = DownloadDeployedPlanTests
    private static var book: String { Plan.bookId }

    private static func requestedChapterNumbers(_ paths: [String]) -> Set<Int> {
        Set(paths.compactMap { path in
            let parts = path.split(separator: "/")
            guard let index = parts.firstIndex(of: "chapters"), index + 1 < parts.count else { return nil }
            return Int(parts[index + 1])
        })
    }

    @Test("a book with locked chapters downloads its unlocked chapters and completes")
    func downloadStopsAtUnlockedBoundaryAndCompletes() async throws {
        let stack = try await Plan.makeStack(
            namespace: "unlocked-boundary-\(UUID().uuidString)",
            chapters: [1, 2, 3, 4],
            unlockedThrough: 2
        )

        let outcome = await Plan.run(stack)
        #expect(outcome.failure == nil, "the run failed at the locked boundary: \(outcome.failure ?? "")")
        #expect(outcome.completed)

        // Nothing past the server's boundary is ever requested — chapter, quiz
        // or plan (a plan GET there is refused 403 `chapter_locked` by the
        // route's access check, `audio/route.ts:278-286` at backend `220cc8ae`,
        // which would fail the run).
        let requested = Self.requestedChapterNumbers(await Plan.paths(stack))
        #expect(requested == [1, 2], "requested chapters \(requested.sorted())")

        // Every surface that says "downloaded" can say which chapters it covers.
        let coverage = await stack.manager.downloadCoverage(bookId: Self.book, userId: Plan.account)
        #expect(coverage == DownloadChapterCoverage(coveredChapterCount: 2, bookChapterCount: 4, includesNarration: true))
        guard case .measured(let rows) = await stack.manager.readStoredDownloads(userId: Plan.account)
        else { Issue.record("the inventory could not be read"); return }
        #expect(rows.first?.coveredChapterCount == 2)
        await stack.manager.cancelAll()
    }

    @Test("a later run fetches only the chapters unlocked since the last one")
    func newlyUnlockedChaptersExtendOnlyTheNewOnes() async throws {
        let stack = try await Plan.makeStack(
            namespace: "unlocked-extend-\(UUID().uuidString)",
            chapters: [1, 2, 3, 4],
            unlockedThrough: 2
        )
        let first = await Plan.run(stack)
        #expect(first.failure == nil, "the first run failed: \(first.failure ?? "")")

        // The reader passes chapter 2's quiz and opens chapter 3 online: the
        // server now reports chapters 1-4 unlocked, and the reader writes that
        // report where it writes every chapter response's progress
        // (`LiveReaderRepository.cacheProgress`).
        for number in [1, 2, 3, 4] {
            try await Plan.stubChapter(number, unlockedThrough: 4, api: stack.api)
        }
        let context = ModelContext(stack.resources.controller.container)
        context.insert(try CachedProgress.from(
            try Plan.chapterResponse(number: 3, unlockedThrough: 4).progress,
            userId: Plan.account,
            bookId: Self.book
        ))
        try context.save()

        let mark = await stack.api.recordedEndpoints.count
        let second = await Plan.run(stack)
        #expect(second.failure == nil, "the extending run failed: \(second.failure ?? "")")
        #expect(second.completed)

        let paths = await Plan.paths(stack, since: mark)
        #expect(Self.requestedChapterNumbers(paths) == [3, 4], "second run requested \(paths)")
        await stack.manager.cancelAll()
    }

    /// The reviewer's path: a new book downloads as chapter 1 of 3, the reader
    /// passes quiz 1 (the server unlocks chapter 2), the quiz's Continue
    /// closes the reader, and the user taps Update on Book Detail. Nothing
    /// wrote `CachedProgress` — only a reader CHAPTER fetch does — and every
    /// chapter the run knows of is stored, so the run itself must ask.
    @Test("Update after an unlock elsewhere fetches the newly unlocked chapter with no cached report")
    func updateAfterUnlockWithNoCachedReportFetchesNewChapter() async throws {
        let stack = try await Plan.makeStack(
            namespace: "unlocked-update-\(UUID().uuidString)",
            chapters: [1, 2, 3],
            unlockedThrough: 1
        )
        let first = await Plan.run(stack)
        #expect(first.failure == nil, "the first run failed: \(first.failure ?? "")")
        #expect(await stack.manager.downloadCoverage(bookId: Self.book, userId: Plan.account)?
            .coveredChapterCount == 1)

        for number in [1, 2, 3] {
            try await Plan.stubChapter(number, unlockedThrough: 2, api: stack.api)
        }
        let mark = await stack.api.recordedEndpoints.count
        let second = await Plan.run(stack)
        #expect(second.failure == nil, "the Update run failed: \(second.failure ?? "")")
        #expect(second.completed)

        let paths = await Plan.paths(stack, since: mark)
        let chapterOne = "/book/books/\(Self.book)/chapters/1"
        // One question about chapter 1 (the freshest route: its quiz), no
        // re-download of it, and nothing past the new boundary.
        #expect(paths.filter { $0.hasPrefix(chapterOne + "/") || $0 == chapterOne } == [chapterOne + "/quiz"],
                "Update run asked about chapter 1: \(paths)")
        #expect(Self.requestedChapterNumbers(paths) == [1, 2], "Update run requested \(paths)")
        let coverage = await stack.manager.downloadCoverage(bookId: Self.book, userId: Plan.account)
        #expect(coverage?.coveredChapterCount == 2, "Update did not extend the download: \(String(describing: coverage))")
        await stack.manager.cancelAll()
    }

    @Test("Update with nothing newly unlocked asks once and requests nothing past the boundary")
    func updateWithNoNewUnlockAsksOnceAndStaysAtBoundary() async throws {
        let stack = try await Plan.makeStack(
            namespace: "unlocked-update-none-\(UUID().uuidString)",
            chapters: [1, 2, 3],
            unlockedThrough: 1
        )
        _ = await Plan.run(stack)
        let mark = await stack.api.recordedEndpoints.count
        let second = await Plan.run(stack)
        #expect(second.failure == nil, "the Update run failed: \(second.failure ?? "")")
        #expect(second.completed)

        let chapterPaths = await Plan.paths(stack, since: mark).filter { $0.contains("/chapters/") }
        #expect(chapterPaths == ["/book/books/\(Self.book)/chapters/1/quiz"], "Update run sent \(chapterPaths)")
        #expect(await stack.manager.downloadCoverage(bookId: Self.book, userId: Plan.account)?
            .coveredChapterCount == 1)
        await stack.manager.cancelAll()
    }
}

// MARK: - K. A stored chapter costs no plan GET (CL-083, invariant 16)

@MainActor
@Suite("Download — no billable plan GET for a chapter already stored")
struct DownloadPlanFetchTests {

    private typealias Plan = DownloadDeployedPlanTests

    @Test("the background resume pass sends no plan GET for a fully stored chapter")
    func resumeSkipsPlanForFullyStoredChapter() async throws {
        let stack = try await Plan.makeStack(namespace: "plan-skip-\(UUID().uuidString)")
        let first = await Plan.run(stack)
        #expect(first.failure == nil, "the first run failed: \(first.failure ?? "")")

        // An app kill leaves the record `.downloading`; the processing lane's
        // resume pass is what picks it up.
        let bg = BackgroundStore(modelContainer: stack.resources.controller.container)
        try await bg.upsertBookDownload(
            bookId: Plan.bookId, userId: Plan.account, title: "Deployed Plan Book", chapterCount: 2
        )

        let mark = await stack.api.recordedEndpoints.count
        await stack.manager.resumeInterruptedDownloads(userId: Plan.account)
        let planGETs = await Plan.paths(stack, since: mark).filter { $0.hasSuffix("/audio") }
        #expect(planGETs.isEmpty, "the resume pass re-requested stored plans: \(planGETs)")
        #expect(await stack.manager.isDownloaded(bookId: Plan.bookId, userId: Plan.account))
        await stack.manager.cancelAll()
    }
}

// MARK: - N. Wi-Fi only, decided from the path, on every transfer path (CL-022)

@MainActor
@Suite("Download — Wi-Fi only on every transfer path")
struct DownloadNetworkPolicyTests {

    private static func path(
        satisfied: Bool = true, wifi: Bool = false, cellular: Bool = false, expensive: Bool = false
    ) -> DownloadPathSnapshot {
        DownloadPathSnapshot(isSatisfied: satisfied, usesWiFi: wifi, usesCellular: cellular, isExpensive: expensive)
    }

    /// The PRODUCTION rule over path snapshots — including paths this machine
    /// is never on. The retired `getifaddrs` check passed any interface named
    /// `en*`, which a phone has on cellular too.
    @Test("Wi-Fi only refuses cellular, expensive, unsatisfied and unknown paths")
    func refusesExpensiveOrCellularPath() {
        #expect(DownloadNetworkPolicy.permitsWifiOnlyTransfer(Self.path(wifi: true)))
        #expect(!DownloadNetworkPolicy.permitsWifiOnlyTransfer(Self.path(cellular: true)))
        #expect(!DownloadNetworkPolicy.permitsWifiOnlyTransfer(Self.path(cellular: true, expensive: true)))
        // A personal hotspot: Wi-Fi, but metered.
        #expect(!DownloadNetworkPolicy.permitsWifiOnlyTransfer(Self.path(wifi: true, expensive: true)))
        #expect(!DownloadNetworkPolicy.permitsWifiOnlyTransfer(Self.path(satisfied: false, wifi: true)))
        #expect(!DownloadNetworkPolicy.permitsWifiOnlyTransfer(Self.path()))   // wired / other
        #expect(!DownloadNetworkPolicy.permitsWifiOnlyTransfer(nil))           // unknown is not Wi-Fi
    }

    /// The processing lane's next-chapter prefetch had no Wi-Fi check at all.
    @Test("the background prefetch transfers nothing when Wi-Fi only refuses the path")
    func backgroundPrefetchHonorsWifiOnly() async throws {
        // The positive control first: the same seeded book DOES prefetch when
        // the policy allows it, so the refusal below is the policy's doing.
        let allowed = try await Self.prefetchRequests(wifiOnly: true, pathPermitted: true)
        #expect(allowed.contains("/book/books/\(Self.bookId)/chapters/3"), "control: \(allowed)")

        let refused = try await Self.prefetchRequests(wifiOnly: true, pathPermitted: false)
        #expect(refused.isEmpty, "the prefetch requested \(refused) on a refused path")
    }

    /// A transfer already in flight when the device leaves Wi-Fi must not
    /// continue on cellular: the constraint rides on the task's request.
    @Test("segment transfers may not use cellular or expensive paths when Wi-Fi only")
    func segmentSessionDisallowsExpensiveWhenWifiOnly() async throws {
        for wifiOnly in [true, false] {
            let queue = OperationQueue()
            queue.isSuspended = true   // no delegate callback can end the task under us
            let session = SegmentDownloadSession(
                accountNamespace: "wifi-only-\(UUID().uuidString)",
                configurationFactory: { _ in .ephemeral },
                delegateQueue: queue
            )
            let destination = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            let tag = SegmentTaskTag(
                account: session.sessionIdentifier, fileKey: "k", storageId: "s", bookId: "b", chapterNumber: 1
            )
            let transfer = Task {
                try? await session.download(
                    from: URL(string: "https://example.invalid/seg.mp3")!,
                    to: destination, tag: tag, wifiOnly: wifiOnly
                )
            }
            await waitUntil(timeout: .seconds(10)) { !session.pendingRequestsForTesting.isEmpty }
            let request = try #require(session.pendingRequestsForTesting.first)
            #expect(request.allowsCellularAccess == !wifiOnly)
            #expect(request.allowsExpensiveNetworkAccess == !wifiOnly)
            queue.isSuspended = false
            await session.invalidate()
            _ = await transfer.value
        }
    }

    // MARK: - Prefetch harness

    private static let bookId = "prefetch-book"
    private static let account = "account-a"

    /// A three-chapter book the reader is on chapter 2 of, unlocked through 3;
    /// returns the requests one prefetch pass makes.
    private static func prefetchRequests(wifiOnly: Bool, pathPermitted: Bool) async throws -> [String] {
        let root = FileManager.default.temporaryDirectory.appending(path: "Prefetch-\(UUID().uuidString)")
        let resources = try await InMemoryAccountPersistenceLoader(root: root)
            .load(storageNamespace: "prefetch-\(UUID().uuidString)")
        let preferences = AppPreferences(
            defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard, keyPrefix: "p."
        )
        preferences.downloadOverWifiOnly = wifiOnly
        let manifest = BookManifest(
            bookId: bookId, title: "Prefetch Book", author: "Tester", categories: [], tags: [],
            cover: nil, variantFamily: .unknown(""),
            chapters: (1...3).map {
                BookManifestChapter(
                    chapterId: "ch-ah-\($0)", number: $0, title: "Chapter \($0)",
                    readingTimeMinutes: 5, chapterKey: nil, quizKey: nil
                )
            }
        )
        let context = ModelContext(resources.controller.container)
        context.insert(try CachedManifest.from(manifest, userId: account))
        context.insert(CachedBookState(
            rowId: "\(account):\(bookId)", userId: account, bookId: bookId,
            dataJSON: #"{"state":{"currentChapterId":"ch-ah-2","completedChapterIds":["ch-ah-1"],"#
                + #""unlockedChapterIds":["ch-ah-1","ch-ah-2","ch-ah-3"],"chapterScores":{},"#
                + #""chapterCompletedAt":{},"lastReadChapterId":"ch-ah-2","lastOpenedAt":"2024-01-16T09:00:00.000Z"}}"#
        ))
        context.insert(try CachedProgress.from(
            try DownloadDeployedPlanTests.chapterResponse(number: 2, unlockedThrough: 3).progress,
            userId: account, bookId: bookId
        ))
        try context.save()

        let api = MockAPIClient()
        try await api.setStub(
            DownloadDeployedPlanTests.chapterResponse(number: 3, unlockedThrough: 3),
            for: "/book/books/\(bookId)/chapters/3"
        )
        try await api.setStub(Fixtures.quizSession, for: "/book/books/\(bookId)/chapters/3/quiz")
        let manager = DownloadManager(
            resources: resources, apiClient: api, preferences: preferences,
            segmentSession: WritingSegmentDownloader(), downloadOperation: nil,
            isOnWifi: { pathPermitted }
        )
        await manager.prefetchNextChapters(userId: account)
        return await api.recordedEndpoints.map(\.path)
    }
}
