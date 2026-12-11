import CoreKit
import Foundation
import Fixtures
import Models
import Networking
import Persistence
import Testing
@testable import LibraryFeature

// W8-IOS-SERVER-PARITY V8-03, red-team targets E, F and G: a whole-book download
// meets the plan route's refusals and still finishes with every chapter's text
// and quizzes and every clip it was allowed to plan.
//
// Wire facts, read at backend `220cc8ae` (deployed in production `e8ed5bbd6`),
// `app/app/api/book/books/[bookId]/chapters/[chapterNumber]/audio/route.ts`:
//   :256-259  403 `pro_required` (unchanged here, `DownloadDeployedPlanTests`);
//   :278-286  the chapter-access check (403 `book_not_started` / `chapter_locked`);
//   :307-310  404 `no_audio` for a chapter with no summary text, before any reservation;
//   :313-322  one unit of the reader's daily generation allowance is reserved before
//             narration is generated: `AUDIO_GENERATION_DAILY_LIMIT = 20` a UTC day
//             (`audio-generation-limit-core.ts:8`), SHARED with listening;
//   :454      that 429 propagates out of the plan build, as `_lib/http.ts:443-448`
//             throws it: `rate_limited`, "You've reached today's limit for new
//             chapter audio. Try again tomorrow.", with no `Retry-After`;
//   :470-471  a failed plan build answers its own status: `_lib/audio-narration-core.ts`
//             :732, :751 503 `tts_unavailable`, :779 404 `no_audio`.
// `ErrorEnvelope.swift` maps those answers to `.notFound` (404), a DAILY
// `.rateLimited` (429 `rate_limited` with no header) and an unrefused `.server`
// (503 `tts_unavailable`, any other 5xx). The stubs below are exactly those
// values. Every answer is canned on `MockAPIClient`: nothing here reaches any
// server, and no test calls an audio endpoint (the plan route is billable).
@MainActor
@Suite("Download — narration plan refusals (V8-03)")
struct DownloadAudioCapTests {

    typealias Plan = DownloadDeployedPlanTests

    nonisolated static let dailyCap = AppError.rateLimited(
        retryAfter: nil,
        envelope: .init(
            code: "rate_limited",
            message: "You've reached today's limit for new chapter audio. Try again tomorrow.",
            requestId: "req-audio-cap-1"
        ),
        scope: .daily
    )

    nonisolated static let notReady = AppError.server(
        code: "tts_unavailable",
        message: "Chapter audio is not ready yet. Try again in a moment.",
        requestId: "req-tts-1"
    )

    static func planPath(_ chapter: Int) -> String {
        "/book/books/\(Plan.bookId)/chapters/\(chapter)/audio"
    }

    /// The plan requests sent since `mark`, in order.
    static func planRequests(_ stack: Plan.Stack, since mark: Int = 0) async -> [String] {
        await Plan.paths(stack, since: mark).filter { $0.hasSuffix("/audio") }
    }

    static func deployedPlan(_ chapter: Int) -> MockAPIClient.Stub {
        .success(Data(Plan.deployedPlanBody(chapter: chapter).utf8))
    }

    /// The storage ids of the clips a chapter's deployed plan names.
    static func clipIds(chapter: Int) throws -> [String] {
        let plan = try JSONCoding.decoder.decode(
            AudioNarrationPlan.self, from: Data(Plan.deployedPlanBody(chapter: chapter).utf8)
        )
        return plan.segments.compactMap { DownloadedSegmentIdentity.storageId(for: $0) }
    }

    static func isPlayable(_ stack: Plan.Stack, chapter: Int) -> Bool {
        let store = DownloadedAudioPlanStore(fileStore: stack.resources.downloadFileStore)
        if case .playable = store.availability(bookId: Plan.bookId, chapterNumber: chapter) { return true }
        return false
    }

    static func coverage(_ stack: Plan.Stack) async -> DownloadChapterCoverage? {
        await stack.manager.downloadCoverage(bookId: Plan.bookId, userId: Plan.account)
    }

    /// Book Detail over the stack's manager, as the screen reads it.
    static func bookDetailState(_ stack: Plan.Stack) async -> DownloadButtonState {
        let model = BookDetailModel(
            bookId: Plan.bookId,
            repository: FakeBookDetailRepository(
                manifest: stack.manifest,
                state: BookDetailModelTests.inProgressState,
                entitlement: BookDetailModelTests.proEntitlement()
            ),
            downloadManager: stack.manager,
            accountID: Plan.account
        )
        await model.refreshDownloadState()
        return model.downloadState
    }

    // MARK: - E. The daily cap stops plan requests and keeps the book

    @Test("a daily-cap answer stops plan requests for the run, and the book still downloads")
    func dailyCapStopsPlanRequestsAndKeepsTheBook() async throws {
        let stack = try await Plan.makeStack(
            namespace: "audio-cap-\(UUID().uuidString)", chapters: [1, 2, 3], unlockedThrough: 3
        )
        await stack.api.setStub(.failure(Self.dailyCap), for: Self.planPath(2))

        let outcome = await Plan.run(stack)
        #expect(outcome.failure == nil, "the daily cap failed the download: \(outcome.failure ?? "")")
        #expect(outcome.completed)
        #expect(await stack.manager.isDownloaded(bookId: Plan.bookId, userId: Plan.account))

        // Every chapter's text and quiz, whatever the narration answered.
        let paths = await Plan.paths(stack)
        for chapter in [1, 2, 3] {
            #expect(paths.contains("/book/books/\(Plan.bookId)/chapters/\(chapter)"))
            #expect(paths.contains("/book/books/\(Plan.bookId)/chapters/\(chapter)/quiz"))
        }
        // Zero plan requests after the 429: chapter 3 is not asked for.
        #expect(await Self.planRequests(stack) == [Self.planPath(1), Self.planPath(2)])

        // Chapter one's clips, planned before the cap, are kept and playable.
        let fileStore = stack.resources.downloadFileStore
        let clips = try Self.clipIds(chapter: 1)
        #expect(clips.count == 3)
        for id in clips {
            #expect(fileStore.exists(CachedDownloadedSegment.fileStoreKey(segmentId: id)), "clip \(id) not stored")
        }
        #expect(Self.isPlayable(stack, chapter: 1))
        #expect(!Self.isPlayable(stack, chapter: 2))
        await stack.manager.cancelAll()
    }

    // MARK: - F. Pending narration is reported, and a later run fetches only it

    @Test("narration the cap held back is reported as pending, and Update asks only for it")
    func pendingNarrationIsReportedAndRetried() async throws {
        let stack = try await Plan.makeStack(
            namespace: "audio-pending-\(UUID().uuidString)", chapters: [1, 2, 3], unlockedThrough: 3
        )
        await stack.api.setStub(.failure(Self.dailyCap), for: Self.planPath(2))
        let first = await Plan.run(stack)
        #expect(first.failure == nil, "the first run failed: \(first.failure ?? "")")

        let pending = await Self.coverage(stack)
        #expect(pending?.narrationPending == true, "coverage: \(String(describing: pending))")
        #expect(pending?.includesNarration == true)
        #expect(await Self.bookDetailState(stack) == .downloadedNarrationPending)
        // The Downloads list never calls it "Text only": that would be a claim
        // about narration the server is still to send.
        guard case .measured(let rows) = await stack.manager.readStoredDownloads(userId: Plan.account) else {
            Issue.record("the inventory could not be read"); return
        }
        #expect(rows.first?.includesNarration != false)

        // The server's day rolls over. Update asks only for the chapters still
        // missing narration; chapter 1's stored plan costs no request.
        await stack.api.setStub(Self.deployedPlan(2), for: Self.planPath(2))
        let mark = await stack.api.recordedEndpoints.count
        let second = await Plan.run(stack)
        #expect(second.failure == nil, "the Update run failed: \(second.failure ?? "")")
        #expect(second.completed)
        #expect(await Self.planRequests(stack, since: mark) == [Self.planPath(2), Self.planPath(3)])
        #expect(await Self.coverage(stack)?.narrationPending == false)
        #expect(await Self.bookDetailState(stack) == .downloaded)
        for chapter in [1, 2, 3] { #expect(Self.isPlayable(stack, chapter: chapter)) }
        await stack.manager.cancelAll()
    }

    // MARK: - G. No audio is remembered; not ready is skipped for the run

    @Test("a chapter with no audio is remembered, not asked again, and its marker is reclaimed")
    func noAudioIsRememberedAndReclaimed() async throws {
        let stack = try await Plan.makeStack(namespace: "audio-none-\(UUID().uuidString)")
        await stack.api.setStub(.failure(.notFound), for: Self.planPath(2))

        let first = await Plan.run(stack)
        #expect(first.failure == nil, "a 404 failed the download: \(first.failure ?? "")")
        #expect(first.completed)
        let fileStore = stack.resources.downloadFileStore
        let marker = DownloadedAudioPlanFile.noAudioKey(bookId: Plan.bookId, chapterNumber: 2)
        #expect(fileStore.exists(marker), "the 404 was not remembered")
        // Nothing is still to come: the chapter has no narration to send.
        #expect(await Self.coverage(stack)?.narrationPending == false)
        #expect(await Self.bookDetailState(stack) == .downloaded)

        let mark = await stack.api.recordedEndpoints.count
        let second = await Plan.run(stack)
        #expect(second.failure == nil)
        #expect(await Self.planRequests(stack, since: mark).isEmpty, "the remembered 404 was asked again")

        try await stack.manager.deleteBookDownload(bookId: Plan.bookId, userId: Plan.account)
        #expect(!fileStore.exists(marker), "delete left the no-audio marker behind")
        #expect(DownloadedAudioPlanFile.keys(bookId: Plan.bookId, in: fileStore).isEmpty)
        await stack.manager.cancelAll()
    }

    @Test(
        "a chapter whose audio is not ready is skipped for this run only",
        arguments: [
            DownloadAudioCapTests.notReady,
            AppError.server(code: "internal_error", message: "Something went wrong.", requestId: "req-500-1"),
        ]
    )
    func notReadyChapterIsSkippedForTheRun(answer: AppError) async throws {
        let stack = try await Plan.makeStack(
            namespace: "audio-not-ready-\(UUID().uuidString)", chapters: [1, 2, 3], unlockedThrough: 3
        )
        await stack.api.setStub(.failure(answer), for: Self.planPath(2))

        let first = await Plan.run(stack)
        #expect(first.failure == nil, "a 5xx failed the download: \(first.failure ?? "")")
        #expect(first.completed)
        // A 5xx is about that chapter: the run keeps asking for the next one.
        #expect(await Self.planRequests(stack) == [1, 2, 3].map(Self.planPath))
        #expect(Self.isPlayable(stack, chapter: 1))
        #expect(Self.isPlayable(stack, chapter: 3))
        #expect(!stack.resources.downloadFileStore.exists(
            DownloadedAudioPlanFile.noAudioKey(bookId: Plan.bookId, chapterNumber: 2)
        ), "a chapter that was not ready was remembered as having no audio")
        #expect(await Self.coverage(stack)?.narrationPending == true)

        await stack.api.setStub(Self.deployedPlan(2), for: Self.planPath(2))
        let mark = await stack.api.recordedEndpoints.count
        let second = await Plan.run(stack)
        #expect(second.failure == nil)
        #expect(await Self.planRequests(stack, since: mark) == [Self.planPath(2)])
        #expect(await Self.coverage(stack)?.narrationPending == false)
        await stack.manager.cancelAll()
    }

    // MARK: - What still fails the run, as at the base (invariant 5)

    @Test(
        "transport, decoding and a typed chapter refusal on a plan request still fail the run",
        arguments: [
            AppError.offline,
            AppError.decoding(DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad plan"))),
            AppError.server(code: "chapter_locked", message: "Locked.", requestId: "req-403-1", refusal: .forbidden),
            AppError.server(code: "book_not_started", message: "Start.", requestId: "req-403-2", refusal: .forbidden),
        ]
    )
    func otherPlanFailuresStillFailTheRun(answer: AppError) async throws {
        let stack = try await Plan.makeStack(namespace: "audio-rethrow-\(UUID().uuidString)")
        await stack.api.setStub(.failure(answer), for: Self.planPath(2))

        let outcome = await Plan.run(stack)
        #expect(outcome.failure != nil, "\(answer) on a plan request was swallowed")
        #expect(!outcome.completed)
        #expect(!(await stack.manager.isDownloaded(bookId: Plan.bookId, userId: Plan.account)))
        await stack.manager.cancelAll()
    }

    // Red-team target F, second half: only a plan refusal is the server's word
    // about narration. A clip transfer that fails ends the run with ITS OWN
    // error, at once: no later clip is requested, and no generic "incomplete"
    // from the integrity check after the loop stands in for the real cause.
    @Test("a failed clip transfer fails the run with its own error and requests no further clip")
    func segmentTransferFailureStillFailsTheRun() async throws {
        // Two chapters plan five distinct clips (the greeting is shared); the
        // second transfer fails.
        let downloader = FailingSegmentDownloader(failingCall: 2)
        let stack = try await Plan.makeStack(
            namespace: "audio-transfer-\(UUID().uuidString)", segmentDownloader: downloader
        )

        let outcome = await Plan.run(stack)
        #expect(outcome.failure == FailingSegmentDownloader.TransferFailure().errorDescription)
        #expect(!outcome.completed)
        #expect(await downloader.requestCount == 2, "clips were still requested after a transfer failed")
        #expect(!(await stack.manager.isDownloaded(bookId: Plan.bookId, userId: Plan.account)))
        await stack.manager.cancelAll()
    }
}

/// A clip transfer that fails on its `failingCall`-th request with an error of
/// its own and stores the bytes on every other request.
actor FailingSegmentDownloader: SegmentDownloading {
    struct TransferFailure: LocalizedError {
        var errorDescription: String? { "The test's clip transfer failed." }
    }

    nonisolated let sessionIdentifier = "test.failing.segment.session"
    private let failingCall: Int
    private(set) var requestCount = 0

    init(failingCall: Int) {
        self.failingCall = failingCall
    }

    func download(from url: URL, to destination: URL) async throws {
        requestCount += 1
        if requestCount == failingCall { throw TransferFailure() }
        try Data(repeating: 0xAB, count: 4096).write(to: destination, options: .atomic)
    }

    func cancelAll() async {}
    func invalidate() async {}
}
