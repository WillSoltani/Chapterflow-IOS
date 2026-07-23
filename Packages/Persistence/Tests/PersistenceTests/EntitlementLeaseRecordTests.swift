import Foundation
import Testing
@testable import Persistence

@Suite("EntitlementLeaseStore — persistence, isolation, corruption")
struct EntitlementLeaseRecordTests {

    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: UUID().uuidString) ?? .standard
    }

    @Test("round-trips lastVerifiedAt and highWaterMark")
    func roundTrip() {
        let store = EntitlementLeaseStore(store: KeyValueStore(defaults: freshDefaults()))
        let verified = Date(timeIntervalSince1970: 1_700_000_000)
        let mark = verified.addingTimeInterval(3600)
        store.save(EntitlementLeaseRecord(lastVerifiedAt: verified, highWaterMark: mark))

        let loaded = store.load()
        #expect(loaded?.lastVerifiedAt == verified)
        #expect(loaded?.highWaterMark == mark)
    }

    @Test("absent record reads back nil")
    func absentIsNil() {
        let store = EntitlementLeaseStore(store: KeyValueStore(defaults: freshDefaults()))
        #expect(store.load() == nil)
    }

    @Test("account A lease is never visible to account B (keyPrefix isolation)")
    func accountIsolation() {
        // Same underlying defaults, different account-scoped prefixes.
        let defaults = freshDefaults()
        let accountA = EntitlementLeaseStore(
            store: KeyValueStore(defaults: defaults, keyPrefix: "account.AAA.")
        )
        let accountB = EntitlementLeaseStore(
            store: KeyValueStore(defaults: defaults, keyPrefix: "account.BBB.")
        )

        let verified = Date(timeIntervalSince1970: 1_700_000_000)
        accountA.save(EntitlementLeaseRecord(lastVerifiedAt: verified, highWaterMark: verified))

        // B — a different account — must not observe A's lease at all.
        #expect(accountB.load() == nil)
        #expect(accountA.load()?.lastVerifiedAt == verified)
    }

    @Test("corrupt record reads back nil (fail-closed input)")
    func corruptIsNil() {
        let defaults = freshDefaults()
        let store = EntitlementLeaseStore(store: KeyValueStore(defaults: defaults))
        // Write undecodable bytes directly under the storage key.
        defaults.set(Data([0x00, 0x01, 0xFF, 0x7A]), forKey: EntitlementLeaseStore.storageKey)
        #expect(store.load() == nil)
    }

    @Test("save does not delete a prior record when degrading (retains cache)")
    func saveRetainsRecord() {
        let store = EntitlementLeaseStore(store: KeyValueStore(defaults: freshDefaults()))
        let verified = Date(timeIntervalSince1970: 1_700_000_000)
        store.save(EntitlementLeaseRecord(lastVerifiedAt: verified, highWaterMark: verified))
        // Advance only the high-water mark (as an offline degrade would); the
        // server-authority timestamp is retained for revalidation.
        var advanced = store.load() ?? EntitlementLeaseRecord()
        advanced.highWaterMark = verified.addingTimeInterval(9 * 24 * 3600)
        store.save(advanced)

        let loaded = store.load()
        #expect(loaded?.lastVerifiedAt == verified)
        #expect(loaded?.highWaterMark == verified.addingTimeInterval(9 * 24 * 3600))
    }
}
