import CoreKit
import Models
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

// MARK: - Test double

/// A `BookDetailRepository` whose per-lane behaviour can be reprogrammed between
/// fetches, so refresh-failure retention can be exercised deterministically.
actor ProgrammableDetailRepository: BookDetailRepository {
    private let manifestStub: BookManifest
    private let stateStub: BookStateGetResponse?
    private let entitlementStub: EntitlementResponse
    private var manifestError: AppError?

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

    func getBook(id: String) async throws -> BookManifest {
        if let manifestError { throw manifestError }
        return manifestStub
    }

    func getBookState(id: String) async throws -> BookStateGetResponse {
        guard let stateStub else { throw AppError.notFound }
        return stateStub
    }

    func startBook(id: String) async throws -> BookStateResponse {
        throw AppError.notFound
    }

    func getEntitlements() async throws -> EntitlementResponse {
        entitlementStub
    }
}
