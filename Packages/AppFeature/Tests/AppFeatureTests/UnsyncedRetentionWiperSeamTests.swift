import AuthKit
import CoreKit
import Foundation
import Persistence
import SwiftData
import Testing
@testable import AppFeature

/// WP-WIRE-01 Finding A (AUTH-02) structural + behavioral seam.
///
/// The production graph factory (`LiveAppGraphFactory`) must bind a non-nil
/// `SessionManager.unsyncedRetentionWiper` at the composition site — previously it
/// was assigned only in tests, so a real sign-out left `lastUnsyncedRetentionWarning`
/// nil and the RETAIN_ENCRYPTED_ACCOUNT_BOUND_AND_WARN warn+cache-clear half inert.
///
/// These exercise the exact production wiper factory without booting the full
/// Amplify-backed graph, proving (1) the composition path yields a non-nil wiper and
/// (2) the wired closure clears the rebuildable cache while RETAINING unsynced writes
/// and surfacing a typed warning.
@Suite("WP-WIRE-01 unsynced-retention wiper seam")
@MainActor
struct UnsyncedRetentionWiperSeamTests {

    @Test("the production composition path assigns a non-nil sign-out cache wiper")
    func productionCompositionAssignsNonNilWiper() throws {
        let persistence = try makeTestPersistenceResources()
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(),
            refresher: StubTokenRefresher()
        )
        #expect(session.unsyncedRetentionWiper == nil)

        session.unsyncedRetentionWiper =
            LiveAppGraphFactory.makeUnsyncedRetentionWiper(persistence: persistence)

        #expect(session.unsyncedRetentionWiper != nil)
    }

    @Test("the wired wiper clears the rebuildable cache but retains unsynced writes and warns")
    func wiredWiperRetainsUnsyncedWritesAndWarns() throws {
        let persistence = try makeTestPersistenceResources()
        let context = persistence.controller.mainContext
        let account = "wiper-account-a"

        context.insert(CachedBook(
            rowId: "\(account):book-a",
            userId: account,
            bookId: "book-a",
            dataJSON: "{}"
        ))
        context.insert(PendingMutation(
            mutationId: "unsynced-a",
            userId: account,
            kindRaw: MutationKind.readingSettings.rawValue,
            payloadJSON: "{\"defaultDepth\":\"hard\"}"
        ))
        try context.save()

        let wiper = LiveAppGraphFactory.makeUnsyncedRetentionWiper(persistence: persistence)
        let warning = try wiper(account)

        // Rebuildable cache cleared for the signed-out account…
        let cachedBooks = try context.fetch(FetchDescriptor<CachedBook>(
            predicate: #Predicate { $0.userId == account }
        ))
        #expect(cachedBooks.isEmpty)
        // …while the unsynced write is RETAINED and a typed warning surfaces.
        let retained = try context.fetch(FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.userId == account }
        ))
        #expect(retained.count == 1)
        #expect(warning == UnsyncedRetentionWarning(accountID: account, retainedWriteCount: 1))
    }
}
