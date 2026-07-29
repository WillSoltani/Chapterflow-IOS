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

    /// A fixed instant to verify entitlement authority at.
    static let verifiedAt = Date(timeIntervalSince1970: 1_800_000_000)

    /// A lease over the injected clock and, optionally, the account-scoped
    /// sidecar the app's entitlement authority persists.
    static func lease(
        clock: MutableClock,
        record: EntitlementLeaseRecord? = nil
    ) -> BookDetailEntitlementLease {
        BookDetailEntitlementLease(
            policy: EntitlementLeasePolicy(),
            loadRecord: { record },
            now: { clock.now }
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

    @Test("an entitlement that was never verified fails closed to the paywall, not a dead end")
    func neverVerifiedEntitlementFailsClosedToThePaywall() async {
        // No authority was ever established on this screen, so the ENT-02 lease
        // has nothing to honor. Access is never granted locally — but the screen
        // must still offer a live route instead of an "Access Unavailable" wall.
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement(),
            entitlementError: .offline
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)
        var paywallShown = 0
        var readerOpened = 0
        model.onShowPaywall = { paywallShown += 1 }
        model.onOpenReader = { _, _, _ in readerOpened += 1 }

        await model.fetch()

        #expect(model.primaryAction == .showPaywall)
        #expect(!model.isEntitlementLeased, "nothing was ever verified, so nothing can be leased")
        #expect(model.manifest != nil, "the gated state must not blank the public metadata")
        if case .unavailable = model.entitlementState { } else {
            Issue.record("expected an explicitly unavailable entitlement lane")
        }

        await model.performPrimaryAction()
        #expect(paywallShown == 1, "an unverifiable entitlement must not dead-end the screen")
        #expect(readerOpened == 0, "access is never granted locally")
    }

    @Test("an entitlement verified moments ago stays usable when the live check fails")
    func honoredLeaseKeepsVerifiedEntitlementUsable() async {
        // ENT-02: previously-granted access is honored while the last
        // server-verified authority is recent. Here it was verified seconds ago.
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)

        await model.fetch()
        #expect(model.primaryAction == .startReading)

        await repo.failEntitlement(with: .offline)
        await model.fetch()

        #expect(
            model.primaryAction == .startReading,
            "an entitled user inside the offline lease window must not be dead-ended"
        )
    }

    @Test("an entitled user inside the ENT-02 offline lease window opens the reader")
    func honoredLeaseWindowOpensTheReader() async {
        let clock = MutableClock(Self.verifiedAt)
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(clock: clock)
        )
        var opened: OpenedReader?
        model.onOpenReader = { OpenedReader.capture(&opened, $0, $1, $2) }

        await model.fetch()
        #expect(model.primaryAction == .startReading)

        // Six days later, offline: still inside the seven-day lease.
        await repo.failEntitlement(with: .offline)
        clock.now = Self.verifiedAt.addingTimeInterval(6 * 24 * 60 * 60)
        await model.fetch()

        #expect(model.isEntitlementLeased, "the lease must honor the last verified authority")
        #expect(model.primaryAction == .startReading)

        await model.performPrimaryAction()
        #expect(opened != nil, "an entitled user inside the lease reaches the reader")
        #expect(model.startError == nil)
    }

    @Test("an expired ENT-02 lease degrades to unentitled and routes to the paywall")
    func expiredLeaseDegradesToThePaywall() async {
        let clock = MutableClock(Self.verifiedAt)
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(clock: clock)
        )
        var paywallShown = 0
        var readerOpened = 0
        model.onShowPaywall = { paywallShown += 1 }
        model.onOpenReader = { _, _, _ in readerOpened += 1 }

        await model.fetch()
        #expect(model.primaryAction == .startReading)

        // Eight days later, still offline: the lease has lapsed.
        await repo.failEntitlement(with: .offline)
        clock.now = Self.verifiedAt.addingTimeInterval(8 * 24 * 60 * 60)
        await model.fetch()

        #expect(!model.isEntitlementLeased, "a lapsed lease must not keep granting access")
        #expect(model.primaryAction == .showPaywall)

        await model.performPrimaryAction()
        #expect(paywallShown == 1, "a lapsed lease routes to the paywall, never a dead end")
        #expect(readerOpened == 0)
    }

    @Test("a backward clock jump cannot revive a lapsed lease")
    func clockRollbackCannotReviveTheLease() async {
        let clock = MutableClock(Self.verifiedAt)
        // The account-scoped sidecar the app's entitlement authority persists
        // already observed an instant well past the lease window.
        let record = EntitlementLeaseRecord(
            lastVerifiedAt: Self.verifiedAt,
            highWaterMark: Self.verifiedAt.addingTimeInterval(30 * 24 * 60 * 60)
        )
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(clock: clock, record: record)
        )

        await model.fetch()
        #expect(model.primaryAction == .startReading)

        // The device clock is wound back to the moment of verification.
        await repo.failEntitlement(with: .offline)
        clock.now = Self.verifiedAt.addingTimeInterval(60)
        await model.fetch()

        #expect(!model.isEntitlementLeased, "the high-water mark must survive a clock rollback")
        #expect(model.primaryAction == .showPaywall)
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
    private let stateStub: BookStateGetResponse?
    private let entitlementStub: EntitlementResponse
    private var manifestError: AppError?
    private var entitlementError: AppError?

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

    func getBook(id: String) async throws -> BookManifest {
        if let manifestError { throw manifestError }
        return manifestStub
    }

    func getBookState(id: String) async throws -> BookStateGetResponse {
        guard let stateStub else { throw AppError.notFound }
        return stateStub
    }

    func startBook(id: String) async throws -> BookStateResponse {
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
