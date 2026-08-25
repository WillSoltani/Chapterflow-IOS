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
