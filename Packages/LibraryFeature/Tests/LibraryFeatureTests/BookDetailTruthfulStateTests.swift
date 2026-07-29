import CoreKit
import Foundation
import Models
import Persistence
import Testing
@testable import LibraryFeature

/// Book Detail must tell the truth about reading state and never dead-end
/// (WP-LIB-DETAIL-01, findings CF-012 / CF2-028).
@MainActor
@Suite("Book Detail — truthful state (WP-LIB-DETAIL-01)")
struct BookDetailTruthfulStateTests {

    // MARK: - Fixtures

    static var chapterIds: [String] {
        BookDetailModelTests.manifest.chapters.map(\.chapterId)
    }

    /// Every chapter completed and unlocked — the book is finished.
    static var completedState: BookStateGetResponse {
        BookStateGetResponse(
            stateStatus: .started,
            state: BookUserBookState(
                currentChapterId: nil,
                completedChapterIds: chapterIds,
                unlockedChapterIds: chapterIds,
                chapterScores: [:],
                chapterCompletedAt: [:],
                lastReadChapterId: chapterIds.last,
                lastOpenedAt: nil
            ),
            applicationStates: [:]
        )
    }

    /// A finished book the reader has begun again: every chapter is still marked
    /// complete (completion is monotonic on the server), but the resume target has
    /// moved back into the book — chapter 3.
    static var rereadInProgressState: BookStateGetResponse {
        BookStateGetResponse(
            stateStatus: .started,
            state: BookUserBookState(
                currentChapterId: chapterIds[2],
                completedChapterIds: chapterIds,
                unlockedChapterIds: chapterIds,
                chapterScores: [:],
                chapterCompletedAt: [:],
                lastReadChapterId: chapterIds[2],
                lastOpenedAt: nil
            ),
            applicationStates: [:]
        )
    }

    /// Started, mid-book: chapter 2 is the resume target.
    static var midBookState: BookStateGetResponse {
        BookStateGetResponse(
            stateStatus: .started,
            state: BookUserBookState(
                currentChapterId: chapterIds[1],
                completedChapterIds: [chapterIds[0]],
                unlockedChapterIds: Array(chapterIds.prefix(2)),
                chapterScores: [:],
                chapterCompletedAt: [:],
                lastReadChapterId: chapterIds[1],
                lastOpenedAt: nil
            ),
            applicationStates: [:]
        )
    }

    // MARK: - Primary action truth

    @Test("a fully completed book does not offer Continue")
    func completedBookIsNotContinue() async {
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: Self.completedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)

        await model.fetch()

        #expect(
            model.primaryAction != .continueReading,
            "a finished book must not offer Continue — there is nothing left to continue to"
        )
    }

    @Test("a started, unfinished book continues at the server's resume target")
    func startedBookContinuesAtResumeTarget() async {
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: Self.midBookState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)

        await model.fetch()

        #expect(model.primaryAction == .continueReading)
        #expect(model.currentChapterNumber == 2)
    }

    @Test("an unloaded model never flashes a Start or Continue label")
    func unloadedActionIsDisabled() async {
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: Self.midBookState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)

        #expect(model.primaryAction == .disabled)
    }

    @Test("re-reading a finished book opens the first chapter, not the last one read")
    func rereadOpensTheFirstChapter() async {
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: Self.completedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)
        var opened: OpenedReader?
        model.onOpenReader = { OpenedReader.capture(&opened, $0, $1, $2) }

        await model.fetch()
        #expect(model.primaryAction == .reread)
        #expect(model.currentChapterNumber == 5, "the raw resume target is still the last chapter")
        #expect(model.primaryActionChapterNumber == 1)

        await model.performPrimaryAction()

        #expect(opened?.bookId == "b-atomic-habits")
        #expect(opened?.chapterNumber == 1)
    }

    @Test("once a re-read is under way the action resumes at the live position again")
    func rereadIsAOneShotNotAPermanentMode() async {
        // Completion never un-sets on the server, so it cannot be the signal for
        // "offer a re-read" — that would pin this screen to chapter 1 forever and
        // make the reader's real position unreachable from here.
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: Self.completedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)
        var opened: OpenedReader?
        model.onOpenReader = { OpenedReader.capture(&opened, $0, $1, $2) }

        await model.fetch()
        #expect(model.primaryAction == .reread)
        #expect(model.primaryActionChapterNumber == 1)

        await model.performPrimaryAction()
        #expect(opened?.chapterNumber == 1, "the re-read starts at the beginning")

        // The reader begins again and advances: the server's resume target moves
        // off the end of the book.
        await repo.setState(Self.rereadInProgressState)
        await model.fetch()

        #expect(model.isBookComplete, "every chapter is still complete on the server")
        #expect(
            model.primaryAction == .continueReading,
            "a re-read under way must resume, not restart"
        )
        #expect(model.primaryActionChapterNumber == 3)

        await model.performPrimaryAction()
        #expect(
            opened?.chapterNumber == 3,
            "the live re-read position must stay reachable from this screen"
        )
    }

    // MARK: - Entitlement gating

    @Test("a gated book routes to the paywall instead of the reader")
    func gatedBookRoutesToPaywall() async {
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.freeLockedEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)
        var paywallShown = 0
        var readerOpened = 0
        model.onShowPaywall = { paywallShown += 1 }
        model.onOpenReader = { _, _, _ in readerOpened += 1 }

        await model.fetch()
        #expect(model.primaryAction == .showPaywall)

        await model.performPrimaryAction()

        #expect(paywallShown == 1)
        #expect(readerOpened == 0, "a gated book must never reach the reader")
        #expect(model.startError == nil)
    }

    @Test("a gate with no route surfaces a failure instead of swallowing the tap")
    func gateWithoutRouteIsNotSilent() async {
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.freeLockedEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)

        await model.fetch()
        #expect(model.primaryAction == .showPaywall)

        await model.performPrimaryAction()

        #expect(model.startError != nil, "an unroutable gate must not be a silent no-op")
        #expect(model.startError?.recovery == UserFacingError.Recovery.none)
        #expect(
            model.isPrimaryActionRouteUnavailable,
            "an unroutable gate is not retryable: the notice renders the way out"
        )
    }

    @Test("an entitled user starts the book and opens the reader")
    func entitledUserOpensTheReader() async {
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.freeWithSlotEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)
        var opened: OpenedReader?
        model.onOpenReader = { OpenedReader.capture(&opened, $0, $1, $2) }

        await model.fetch()
        #expect(model.primaryAction == .startReading)

        await model.performPrimaryAction()

        #expect(opened?.chapterNumber == 1)
        #expect(model.startError == nil)
        #expect(!model.isStarting)
    }

    @Test("a started book continues while the entitlement lane is unavailable")
    func startedBookContinuesWithoutEntitlement() async {
        // Not a lease case: the server-authoritative reading state already says
        // this book was started, so an entitlement outage must not lock the reader.
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: Self.midBookState,
            entitlement: BookDetailModelTests.proEntitlement(),
            entitlementError: .offline
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)
        var opened: OpenedReader?
        model.onOpenReader = { OpenedReader.capture(&opened, $0, $1, $2) }

        await model.fetch()
        #expect(model.primaryAction == .continueReading)

        await model.performPrimaryAction()
        #expect(opened?.chapterNumber == 2)
    }

    // MARK: - Cached content retention (AGENTS §15)

    @Test("a transient metadata refresh failure keeps the cached book detail")
    func refreshFailureKeepsCachedDetail() async {
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: Self.midBookState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)

        await model.fetch()
        #expect(model.manifest != nil)

        await repo.failManifest(with: .offline)
        await model.fetch()

        #expect(model.manifest != nil, "cached metadata must survive a transient refresh failure")
        if case .error = model.loadState {
            Issue.record("a transient refresh failure replaced the cached book detail with a full-screen error")
        }
        #expect(model.metadataError?.category == .connection, "the staleness must still be admitted")

        // The metadata lane retries on its own without disturbing the others.
        await repo.failManifest(with: nil)
        await model.retryMetadata()
        #expect(model.metadataError == nil)
        #expect(model.primaryAction == .continueReading)
    }

    @Test("a transient reading-state refresh failure keeps the confirmed progress")
    func privateStateRefreshFailureKeepsConfirmedProgress() async {
        // Returning from the reader re-runs the screen's `.task { await fetch() }`
        // over a model that already holds server-confirmed progress. A blip on
        // that refresh must not throw the progress away (AGENTS §15).
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: Self.midBookState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)

        await model.fetch()
        #expect(model.primaryAction == .continueReading)
        let chapter = try? #require(BookDetailModelTests.manifest.chapters.first)

        await repo.failState(with: .offline)
        await model.fetch()

        #expect(model.bookState != nil, "confirmed reading state must survive a refresh blip")
        #expect(
            model.primaryAction == .continueReading,
            "a transient failure must not degrade a live control to Reading Status Unavailable"
        )
        #expect(
            model.hasAuthoritativeStartedState,
            "the chapter list must stay interactive instead of collapsing to a dead outline"
        )
        #expect(model.currentChapterNumber == 2, "the resume target must not be lost")
        if let chapter {
            #expect(model.isCompleted(chapter), "completion ticks must not be lost")
            #expect(model.isUnlocked(chapter), "unlock state must not be lost")
        }
        #expect(
            model.privateStateRefreshError?.category == .connection,
            "the staleness must still be admitted, not hidden"
        )

        // …and the lane recovers on its own, so the notice is not a dead label.
        await repo.failState(with: nil)
        await model.retryPrivateState()
        #expect(model.privateStateRefreshError == nil)
        #expect(model.primaryAction == .continueReading)
    }

    @Test("a first-load reading-state failure is still an explicit unavailable lane")
    func firstLoadPrivateStateFailureIsExplicit() async {
        // The retention rule must not swallow a lane that never had anything.
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: Self.midBookState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        await repo.failState(with: .offline)
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)

        await model.fetch()

        #expect(model.privateStateRefreshError == nil, "nothing was confirmed, so nothing is stale")
        #expect(model.primaryAction == .disabled)
        if case .unavailable = model.privateState { } else {
            Issue.record("expected an explicitly unavailable reading-state lane")
        }
        #expect(model.manifest != nil, "the failing lane must not blank public metadata")
    }

    @Test("the first load still shows a full error state when nothing is cached")
    func firstLoadFailureShowsErrorState() async {
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: Self.midBookState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        await repo.failManifest(with: .offline)
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)

        await model.fetch()

        guard case .error(let error) = model.loadState else {
            Issue.record("expected a full error state with nothing to show")
            return
        }
        #expect(error.category == .connection)
        #expect(error.recovery == .retry)
    }

    // MARK: - Missing / deleted book

    @Test("a deleted book ends in a terminal state with a back path, not an endless retry")
    func deletedBookIsTerminal() async {
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            entitlement: BookDetailModelTests.proEntitlement(),
            error: .notFound
        )
        let model = BookDetailModel(bookId: "b-deleted", repository: repo)

        await model.fetch()

        guard case .error(let error) = model.loadState else {
            Issue.record("a missing book must surface the designed error state")
            return
        }
        #expect(error.category == .contentUnavailable)
        #expect(
            error.recovery == .none,
            "a book that no longer exists must offer a way out, not an endless retry"
        )
    }
}

// MARK: - Test support

/// An injectable wall clock the tests move by hand, so the ENT-02 lease is
/// evaluated deterministically with no sleeps.
@MainActor
final class MutableClock {
    var now: Date
    init(_ now: Date) { self.now = now }
}

/// What the reader route was asked to open.
struct OpenedReader: Equatable {
    let bookId: String
    let chapterNumber: Int
    let variantFamily: VariantFamily

    static func capture(
        _ slot: inout OpenedReader?,
        _ bookId: String,
        _ chapterNumber: Int,
        _ variantFamily: VariantFamily
    ) {
        slot = OpenedReader(
            bookId: bookId,
            chapterNumber: chapterNumber,
            variantFamily: variantFamily
        )
    }
}

// MARK: - Test double

/// A `BookDetailRepository` whose per-lane behaviour can be reprogrammed between
/// fetches, so refresh-failure retention can be exercised deterministically.
actor ProgrammableDetailRepository: BookDetailRepository {
    private let manifestStub: BookManifest
    private var stateStub: BookStateGetResponse?
    private let entitlementStub: EntitlementResponse
    private var manifestError: AppError?
    private var entitlementError: AppError?
    private var stateError: AppError?
    private var startError: AppError?

    init(
        manifest: BookManifest,
        state: BookStateGetResponse? = nil,
        entitlement: EntitlementResponse
    ) {
        self.manifestStub = manifest
        self.stateStub = state
        self.entitlementStub = entitlement
    }

    func failManifest(with error: AppError?) {
        manifestError = error
    }

    func failEntitlement(with error: AppError?) {
        entitlementError = error
    }

    func failState(with error: AppError?) {
        stateError = error
    }

    func failStart(with error: AppError?) {
        startError = error
    }

    /// Replaces the server-authoritative reading state between fetches.
    func setState(_ state: BookStateGetResponse?) {
        stateStub = state
    }

    func getBook(id: String) async throws -> BookManifest {
        if let manifestError { throw manifestError }
        return manifestStub
    }

    func getBookState(id: String) async throws -> BookStateGetResponse {
        if let stateError { throw stateError }
        guard let stateStub else { throw AppError.notFound }
        return stateStub
    }

    func startBook(id: String) async throws -> BookStateResponse {
        if let startError { throw startError }
        guard let stateStub else { throw AppError.notFound }
        return BookStateResponse(
            state: stateStub.state,
            applicationStates: stateStub.applicationStates
        )
    }

    func getEntitlements() async throws -> EntitlementResponse {
        if let entitlementError { throw entitlementError }
        return entitlementStub
    }
}
