import Foundation
import Testing
@testable import SharedExtensionKit

/// The store the extensions actually ship against.
///
/// The suite above these tests can make a store do things a device does; this
/// one proves the DEFAULT store — the App Group `UserDefaults` suite the Share
/// and Action extensions write through when nobody passes anything — persists a
/// row and reads it back through the same path the writer confirms on. Each
/// test opens a suite of its own, so nothing here can reach the developer's real
/// `group.com.chapterflow` container.
///
/// Whether a preferences domain can be persisted at all is the host's to
/// answer, not this package's: see ``HostPreferencesDomain``. The tests that
/// need a host which keeps a write say so in a trait and re-establish it on
/// their own suite, so a host that cannot keep one reports THAT rather than
/// reporting a writer that refused a save it should have made.
/// ``commitClaimsOnlyWhatTheHostKept`` runs either way, so the gate can never
/// leave the fail-closed guarantee unwatched.
@Suite("App Group outbox storage")
struct AppGroupOutboxStorageTests {

    /// A `UserDefaults` suite that belongs to one test and is removed after it.
    private struct HermeticSuite: ~Copyable {
        let name: String
        let storage: AppGroupOutboxStorage

        init(_ label: String = #function) {
            name = "test.sharedkit.\(label.prefix(while: { $0 != "(" }))-\(UUID().uuidString)"
            storage = AppGroupOutboxStorage(suiteName: name)
        }

        func rows() throws -> [ExtensionItem] {
            let defaults = try #require(UserDefaults(suiteName: name))
            guard let data = defaults.data(forKey: "extension.outbox") else { return [] }
            return try JSONDecoder().decode([ExtensionItem].self, from: data)
        }

        /// This suite, right now, can be written and read back — the precondition
        /// every assertion below about a *confirmed* commit rests on.
        func hostKeepsAWrite() -> Bool {
            HostPreferencesDomain.sentinelRoundTrips(inSuiteNamed: name)
        }

        deinit {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
    }

    @Test("a commit through the shipping store is in the suite afterwards",
          .enabled(if: HostPreferencesDomain.canPersist, HostPreferencesDomain.cannotPersist))
    func commitReachesTheSuite() throws {
        let suite = HermeticSuite()
        let hostKeepsAWrite = suite.hostKeepsAWrite()
        try #require(hostKeepsAWrite, HostPreferencesDomain.cannotPersist)
        let item = StagedRowFixture.item()

        #expect(commitToOutbox(item, into: suite.storage) == .committed)

        let rows = try suite.rows()
        #expect(rows.count == 1)
        #expect(rows[0] == item)
    }

    /// The key is spelled `extension.outbox` on both sides of the App Group.
    /// The reader above asserts the shipping store writes THAT key and not
    /// another one — a row under a different key is a row the app never drains.
    @Test("the row is written under the key the main app drains",
          .enabled(if: HostPreferencesDomain.canPersist, HostPreferencesDomain.cannotPersist))
    func rowIsWrittenUnderTheSharedKey() throws {
        let suite = HermeticSuite()
        let hostKeepsAWrite = suite.hostKeepsAWrite()
        try #require(hostKeepsAWrite, HostPreferencesDomain.cannotPersist)

        #expect(commitToOutbox(StagedRowFixture.item(), into: suite.storage) == .committed)

        let defaults = try #require(UserDefaults(suiteName: suite.name))
        #expect(defaults.data(forKey: "extension.outbox") != nil)
    }

    @Test("a repeated capture is recognised across two opens of the suite",
          .enabled(if: HostPreferencesDomain.canPersist, HostPreferencesDomain.cannotPersist))
    func repeatedCaptureIsRecognisedAcrossOpens() throws {
        let suite = HermeticSuite()
        let hostKeepsAWrite = suite.hostKeepsAWrite()
        try #require(hostKeepsAWrite, HostPreferencesDomain.cannotPersist)
        let item = StagedRowFixture.item()

        #expect(commitToOutbox(item, into: suite.storage) == .committed)
        // A fresh store over the same suite: the second tap in a second launch
        // of the extension.
        #expect(commitToOutbox(item, into: AppGroupOutboxStorage(suiteName: suite.name))
                == .alreadyCommitted)
        #expect(try suite.rows().count == 1)
    }

    /// What the shipping store is allowed to claim on EITHER kind of host.
    ///
    /// Deliberately ungated. The three tests above can be switched off by a host
    /// that cannot keep a preferences write, and a gate that can silence tests
    /// has to be paired with one that still holds when it fires. This is the
    /// fail-closed half of the guarantee: `committed` only where the host
    /// reported the write persisted, and a refusal — never a claimed save —
    /// where it did not. A writer that dropped its `writeOutboxData` check, or
    /// that confirmed on the write's return value instead of on a re-read, tells
    /// a reader "Saved" here for a row the main app will never see, and fails.
    @Test("the shipping store claims a save only where this host kept the write")
    func commitClaimsOnlyWhatTheHostKept() {
        let suite = HermeticSuite()
        let hostKeepsAWrite = suite.hostKeepsAWrite()

        let outcome = commitToOutbox(StagedRowFixture.item(), into: suite.storage)

        if hostKeepsAWrite {
            #expect(
                outcome == .committed,
                "this suite kept a raw sentinel, so the writer had no ground to refuse"
            )
        } else {
            #expect(
                outcome == .notCommitted(.notReadableBack),
                """
                This host did not keep a raw sentinel written straight through the \
                suite, so the row is not in the shared defaults the main app drains. \
                The writer returned \(outcome); anything but a refusal tells the \
                reader "Saved" for a capture that was not kept.
                """
            )
            #expect(outcome != .committed, "claimed a save this host could not keep")
        }
    }

    /// "Try Again" through the store the extensions actually ship.
    ///
    /// A refused attempt can leave a row behind: the write was taken, the
    /// read-back was not the capture, and the reader was correctly told it was
    /// not saved. That state is modelled here by what such an attempt LEAVES —
    /// a row under the capture's id, holding less than the capture, written
    /// straight into the suite rather than through anything under test.
    ///
    /// The retry may not read that row's presence as a save. The difference
    /// between a save and a claim is whether THIS attempt found the whole row
    /// in the store, and the torn row does not confirm; the retry has to put the
    /// capture there and confirm THAT.
    @Test("a retry through the shipping store repairs a torn row rather than claiming it",
          .enabled(if: HostPreferencesDomain.canPersist, HostPreferencesDomain.cannotPersist))
    func retryRepairsATornRowInTheSuite() throws {
        let suite = HermeticSuite()
        let hostKeepsAWrite = suite.hostKeepsAWrite()
        try #require(hostKeepsAWrite, HostPreferencesDomain.cannotPersist)
        let item = StagedRowFixture.item()
        var torn = item
        torn.text = String(item.text.dropLast())
        let defaults = try #require(UserDefaults(suiteName: suite.name))
        defaults.set(try JSONEncoder().encode([torn]), forKey: "extension.outbox")
        try #require(defaults.synchronize(), HostPreferencesDomain.cannotPersist)
        let seeded = try suite.rows()
        try #require(seeded == [torn])

        let outcome = commitToOutbox(item, into: suite.storage)

        #expect(outcome == .alreadyCommitted)
        #expect(
            try suite.rows() == [item],
            """
            The suite held a row under this capture's id that was NOT the capture, and \
            the commit reported on it without putting the capture there. The reader is \
            told "Saved" for a fragment.
            """
        )
    }

    /// "Try Again" through the shipping store, on EITHER kind of host.
    ///
    /// Ungated on purpose, and it is the whole finding: a refused attempt has
    /// already put the row into this process's view of the suite by the time it
    /// refuses, so a retry that answers on the row's presence tells the reader
    /// "Saved" for the capture this writer declined a moment earlier. On a host
    /// that keeps a preferences write the retry is a genuine restage; on a host
    /// that does not, it must still be a refusal, because the main app draining
    /// the App Group will never see that row.
    @Test("a retry through the shipping store never claims what the first attempt refused")
    func retryThroughTheShippingStoreClaimsOnlyWhatTheHostKept() throws {
        let suite = HermeticSuite()
        let hostKeepsAWrite = suite.hostKeepsAWrite()
        let item = StagedRowFixture.item()

        let first = commitToOutbox(item, into: suite.storage)
        // The reader taps "Try Again" on the same capture, same id.
        let retry = commitToOutbox(item, into: suite.storage)

        if hostKeepsAWrite {
            #expect(first == .committed)
            #expect(retry == .alreadyCommitted)
            #expect(try suite.rows() == [item])
        } else {
            #expect(first == .notCommitted(.notReadableBack))
            #expect(
                retry == .notCommitted(.notReadableBack),
                """
                This host did not keep the write, so the first attempt correctly refused \
                — and the row it had already set is visible only to this process. The \
                retry returned \(retry): the reader is told "Saved" for a capture the \
                main app will never find.
                """
            )
            #expect(retry != .alreadyCommitted, "a retry claimed a save this host cannot keep")
            #expect(retry != .committed, "a retry claimed a save this host cannot keep")
        }
    }

    @Test("the store reports a suite it cannot open as unavailable")
    func unopenableSuiteIsUnavailable() {
        // `UserDefaults(suiteName:)` refuses the global domain by name, which is
        // the one reliably unopenable suite: `isAvailable` is false and a commit
        // through it says the shared storage could not be reached rather than
        // claiming a save.
        let storage = AppGroupOutboxStorage(suiteName: UserDefaults.globalDomain)

        #expect(storage.isAvailable == false)
        #expect(commitToOutbox(StagedRowFixture.item(), into: storage)
                == .notCommitted(.sharedStorageUnavailable))
    }
}
