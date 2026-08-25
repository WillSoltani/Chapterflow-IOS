import Foundation
import Testing
@testable import Persistence

/// The store the main app's outbox opens when nobody hands it one.
///
/// Everything else about a capture — the wire shape, the attribution, the
/// refusals, the bounds — is a property of the row and of the writer, and is
/// proved over the storage seam so that it holds on any host. This suite is
/// where the remaining question is asked, once and in one place: does a commit
/// through a REAL App Group `UserDefaults` suite put the row in that suite,
/// under the key the app drains, and read it back?
///
/// A host can fail to answer it (see ``HostPreferencesDomain``). When it does,
/// the tests that need a kept write say so and skip, and
/// ``commitClaimsOnlyWhatTheHostKept`` still runs — a gate that can silence
/// tests is paired with one that holds either way.
@Suite("App Group outbox storage")
struct AppGroupOutboxStorageTests {

    /// A `UserDefaults` suite that belongs to one test and is removed after it,
    /// so nothing here can reach the developer's real `group.com.chapterflow`.
    private struct HermeticSuite: ~Copyable {
        let name: String
        let outbox: ExtensionOutbox

        init(_ label: String = #function) {
            name = "test.outboxsuite.\(label.prefix(while: { $0 != "(" }))-\(UUID().uuidString)"
            outbox = ExtensionOutbox(suiteName: name)
        }

        /// This suite, right now, can be written and read back.
        func hostKeepsAWrite() -> Bool {
            HostPreferencesDomain.sentinelRoundTrips(inSuiteNamed: name)
        }

        deinit {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
    }

    private func capture() -> PendingExtensionItem {
        PendingExtensionItem(
            id: "capture-1",
            kind: .text,
            text: "the paragraph the reader kept",
            userNote: "why this matters",
            sourceTitle: "An article",
            sourceURL: "https://example.com/article",
            createdAt: Date(timeIntervalSinceReferenceDate: 760_000_000),
            attribution: .account(fingerprint: AccountFingerprint.of(accountSubject: "subject-a"))
        )
    }

    @Test("a commit through a real App Group suite is in that suite afterwards",
          .enabled(if: HostPreferencesDomain.canPersist, HostPreferencesDomain.cannotPersist))
    func commitReachesTheSuite() throws {
        let suite = HermeticSuite()
        let hostKeepsAWrite = suite.hostKeepsAWrite()
        try #require(hostKeepsAWrite, HostPreferencesDomain.cannotPersist)
        let row = capture()

        #expect(suite.outbox.commit(row) == .committed)

        // Read straight out of the suite, under the key the app drains — a row
        // under a different key is a row the app never sees.
        let defaults = try #require(UserDefaults(suiteName: suite.name))
        let data = try #require(defaults.data(forKey: ExtensionOutbox.outboxKey))
        #expect(try JSONDecoder().decode([PendingExtensionItem].self, from: data) == [row])
    }

    @Test("a second commit over the same real suite is recognised as the same capture",
          .enabled(if: HostPreferencesDomain.canPersist, HostPreferencesDomain.cannotPersist))
    func repeatedCaptureIsRecognisedAcrossOpens() throws {
        let suite = HermeticSuite()
        let hostKeepsAWrite = suite.hostKeepsAWrite()
        try #require(hostKeepsAWrite, HostPreferencesDomain.cannotPersist)
        let row = capture()

        #expect(suite.outbox.commit(row) == .committed)
        // A fresh outbox over the same suite: the app, or the extension, opened
        // again.
        #expect(ExtensionOutbox(suiteName: suite.name).commit(row) == .alreadyCommitted)
        #expect(ExtensionOutbox(suiteName: suite.name).readAll() == [row])
    }

    /// A retry of one capture through the real suite, on EITHER kind of host.
    ///
    /// Ungated for the same reason as the test below it. A commit takes the
    /// write before it can confirm it, so by the time an attempt refuses, the
    /// row is already in this process's view of the suite — and on a host that
    /// would not keep the write, only this process's view. A retry that reads
    /// that row as a save reports one no other process will ever find.
    @Test("a retry over the real suite claims only what this host kept")
    func retryClaimsOnlyWhatTheHostKept() {
        let suite = HermeticSuite()
        let hostKeepsAWrite = suite.hostKeepsAWrite()
        let row = capture()

        let first = suite.outbox.commit(row)
        // The same capture, offered again: a second tap, a "Try Again".
        let retry = suite.outbox.commit(row)

        if hostKeepsAWrite {
            #expect(first == .committed)
            #expect(retry == .alreadyCommitted)
            #expect(suite.outbox.readAll() == [row])
        } else {
            #expect(first == .notCommitted(.notReadableBack))
            #expect(
                retry == .notCommitted(.notReadableBack),
                """
                This host did not keep the write, so the first attempt correctly \
                refused and the row it had set is visible only here. The retry \
                returned \(retry): a save reported for a capture no other process \
                can read.
                """
            )
            #expect(retry != .alreadyCommitted, "a retry claimed a save this host cannot keep")
            #expect(retry != .committed, "a retry claimed a save this host cannot keep")
        }
    }

    /// What a commit through the real suite is allowed to claim on EITHER kind
    /// of host.
    ///
    /// Ungated on purpose. This is the fail-closed half of the guarantee:
    /// `committed` only where the host reported the write persisted, and a
    /// refusal — never a claimed save — where it did not. A writer that dropped
    /// its `writeOutboxData` check, or that confirmed on the write's return
    /// value instead of on a re-read, claims a save here for a row no other
    /// process can see.
    @Test("the outbox claims a save only where this host kept the write")
    func commitClaimsOnlyWhatTheHostKept() {
        let suite = HermeticSuite()
        let hostKeepsAWrite = suite.hostKeepsAWrite()

        let outcome = suite.outbox.commit(capture())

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
                suite, so the row is not in the shared defaults another process \
                reads. The outbox returned \(outcome); anything but a refusal \
                reports a save for a capture that was not kept.
                """
            )
            #expect(outcome != .committed, "claimed a save this host could not keep")
        }
    }
}
