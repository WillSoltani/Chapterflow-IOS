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

        deinit {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
    }

    @Test("a commit through the shipping store is in the suite afterwards")
    func commitReachesTheSuite() throws {
        let suite = HermeticSuite()
        let item = StagedRowFixture.item()

        #expect(commitToOutbox(item, into: suite.storage) == .committed)

        let rows = try suite.rows()
        #expect(rows.count == 1)
        #expect(rows[0] == item)
    }

    /// The key is spelled `extension.outbox` on both sides of the App Group.
    /// The reader above asserts the shipping store writes THAT key and not
    /// another one — a row under a different key is a row the app never drains.
    @Test("the row is written under the key the main app drains")
    func rowIsWrittenUnderTheSharedKey() throws {
        let suite = HermeticSuite()

        #expect(commitToOutbox(StagedRowFixture.item(), into: suite.storage) == .committed)

        let defaults = try #require(UserDefaults(suiteName: suite.name))
        #expect(defaults.data(forKey: "extension.outbox") != nil)
    }

    @Test("a repeated capture is recognised across two opens of the suite")
    func repeatedCaptureIsRecognisedAcrossOpens() throws {
        let suite = HermeticSuite()
        let item = StagedRowFixture.item()

        #expect(commitToOutbox(item, into: suite.storage) == .committed)
        // A fresh store over the same suite: the second tap in a second launch
        // of the extension.
        #expect(commitToOutbox(item, into: AppGroupOutboxStorage(suiteName: suite.name))
                == .alreadyCommitted)
        #expect(try suite.rows().count == 1)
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
