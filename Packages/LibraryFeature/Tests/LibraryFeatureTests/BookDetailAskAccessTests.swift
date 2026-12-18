import Testing
import Foundation
import CoreKit
import Models
import Fixtures
import AIFeature
@testable import LibraryFeature

/// W8-IOS-SERVER-PARITY (V8-01, red-team B): Book Detail hides Ask only where the
/// server's refusal is known.
///
/// The Ask route (`~/cf-wt/backend-integration` @ `220cc8ae`,
/// `app/app/api/book/books/[bookId]/ask/route.ts:113-125`) answers 403
/// `book_not_accessible` unless `entitlement.plan === "PRO"` or the book id is in
/// `unlockedBookIds` (`_lib/initial-chapter-content-core.ts:42-44`): the plan alone,
/// whatever `proStatus` says. A started book is unlocked on the server. So the refusal
/// is known only for a freshly verified Free plan on a book neither unlocked nor started;
/// every unknown (entitlement loading, unavailable, leased, an unknown plan; a reading
/// state not yet known) offers Ask, and a refusal that still arrives is the sheet's job.
@MainActor
@Suite("Book Detail Ask access")
struct BookDetailAskAccessTests {

    static let bookId = "b-atomic-habits"

    static func entitlement(
        _ plan: Entitlement.Plan,
        proStatus: String? = nil,
        unlocked: [String] = [],
        freeStarts: Int = 0
    ) -> Entitlement {
        Entitlement(
            plan: plan, proStatus: proStatus, proSource: nil,
            freeBookSlots: freeStarts, unlockedBookIds: unlocked,
            unlockedBooksCount: unlocked.count, remainingFreeStarts: freeStarts,
            currentPeriodEnd: nil, cancelAtPeriodEnd: nil,
            licenseKey: nil, licenseExpiresAt: nil
        )
    }

    static func model() -> BookDetailModel {
        BookDetailModel(bookId: bookId, repository: FakeBookDetailRepository(
            manifest: Fixtures.bookManifest,
            entitlement: BookDetailModelTests.freeLockedEntitlement()
        ))
    }

    static var started: BookDetailPrivateState {
        .started(state: BookDetailModelTests.inProgressState.state, applicationStates: [:])
    }

    static let failure = UserFacingError(category: .connection)

    static func repository(_ entitlement: EntitlementResponse, _ state: BookStateGetResponse) -> FakeBookDetailRepository {
        FakeBookDetailRepository(manifest: Fixtures.bookManifest, state: state, entitlement: entitlement)
    }

    /// One row of the access table: what the screen knows, and whether Ask is offered.
    struct AccessRow {
        let name: String
        let entitlement: BookDetailEntitlementState
        let reading: BookDetailPrivateState
        let offered: Bool

        init(_ name: String, _ entitlement: BookDetailEntitlementState, _ reading: BookDetailPrivateState, _ offered: Bool) {
            self.name = name
            self.entitlement = entitlement
            self.reading = reading
            self.offered = offered
        }
    }

    @Test("Ask is hidden only for a verified Free plan on a book neither unlocked nor started")
    func askIsHiddenOnlyWhenTheRefusalIsKnown() {
        let free = Self.entitlement(.free)
        let rows: [AccessRow] = [
            AccessRow("Free, not unlocked, not started: the server will refuse", .available(free), .notStarted, false),
            AccessRow("entitlement loading", .loading, .notStarted, true),
            AccessRow("entitlement unavailable", .unavailable(Self.failure), .notStarted, true),
            AccessRow("no entitlement needed (guest)", .notRequired, .notStarted, true),
            AccessRow("a leased copy is the last verified, not the current, plan", .leased(free, Self.failure), .notStarted, true),
            AccessRow("Free, book unlocked", .available(Self.entitlement(.free, unlocked: [Self.bookId])), .notStarted, true),
            AccessRow("Free, another book unlocked", .available(Self.entitlement(.free, unlocked: ["b-other"])), .notStarted, false),
            AccessRow("Free, a free start left: still not unlocked", .available(Self.entitlement(.free, freeStarts: 1)), .notStarted, false),
            AccessRow("Free, book started", .available(free), Self.started, true),
            AccessRow("Free, reading state loading", .available(free), .loading, true),
            AccessRow("Free, reading state unavailable", .available(free), .unavailable(Self.failure), true),
            AccessRow("Free, reading state not readable", .available(free), .compatibilityUnknown, true),
            AccessRow("PRO plan, status canceled: the server reads the plan", .available(Self.entitlement(.pro, proStatus: "canceled")), .notStarted, true),
            AccessRow("PRO plan, no status", .available(Self.entitlement(.pro)), .notStarted, true),
            AccessRow("PRO plan, active", .available(Self.entitlement(.pro, proStatus: "active")), .notStarted, true),
            AccessRow("an unknown plan is not a known Free", .available(Self.entitlement(.unknown("TEAM"))), .notStarted, true),
        ]
        for row in rows {
            let model = Self.model()
            model.entitlementState = row.entitlement
            model.privateState = row.reading
            #expect(model.offersAskForAccess == row.offered, "\(row.name)")
        }
    }

    @Test("a start the server confirmed offers Ask before the reading state catches up")
    func aConfirmedStartOffersAsk() async {
        let model = BookDetailModel(bookId: Self.bookId, repository: FakeBookDetailRepository(
            manifest: Fixtures.bookManifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.freeWithSlotEntitlement()
        ))
        await model.fetch()
        #expect(!model.offersAskForAccess, "Free with a slot, not unlocked, not started")

        await model.performPrimaryAction()

        #expect(model.isStartConfirmed)
        #expect(model.offersAskForAccess, "the server has the book now")
    }

    @Test("the sheet's way forward follows Book Detail's primary action")
    func askRouteFollowsThePrimaryAction() async {
        let cases: [(FakeBookDetailRepository, AskAccessRoute.Kind?)] = [
            (Self.repository(BookDetailModelTests.freeWithSlotEntitlement(), BookDetailModelTests.notStartedState), .start),
            (Self.repository(BookDetailModelTests.freeLockedEntitlement(), BookDetailModelTests.notStartedState), .unlock),
            (Self.repository(BookDetailModelTests.proEntitlement(), BookDetailModelTests.inProgressState), nil),
        ]
        for (repository, kind) in cases {
            let model = BookDetailModel(bookId: Self.bookId, repository: repository)
            await model.fetch()
            #expect(model.askAccessKind == kind, "\(model.primaryAction)")
        }

        // Unknown entitlement: the action is disabled, so the sheet offers no button.
        let unknown = Self.model()
        unknown.entitlementState = .unavailable(Self.failure)
        unknown.privateState = .notStarted
        #expect(unknown.askAccessKind == nil)
    }

    @Test("the hand-off runs the primary action only while it is still the one offered")
    func theHandOffRunsOnlyTheOfferedAction() async {
        let model = BookDetailModel(bookId: Self.bookId, repository: FakeBookDetailRepository(
            manifest: Fixtures.bookManifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.freeLockedEntitlement()
        ))
        await model.fetch()
        var paywalls = 0
        model.onShowPaywall = { paywalls += 1 }

        await model.performAskHandOff(.start)
        #expect(paywalls == 0, "a start route no longer offered does nothing")
        #expect(!model.isStartConfirmed)

        await model.performAskHandOff(.unlock)
        #expect(paywalls == 1, "Unlock Book opens the paywall once")

        let startable = BookDetailModel(bookId: Self.bookId, repository: FakeBookDetailRepository(
            manifest: Fixtures.bookManifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.freeWithSlotEntitlement()
        ))
        await startable.fetch()
        var opened: [Int] = []
        startable.onOpenReader = { _, chapter, _ in opened.append(chapter) }

        await startable.performAskHandOff(.start)

        #expect(startable.isStartConfirmed, "Start Reading starts the book on the server")
        #expect(opened.count == 1)
    }
}
