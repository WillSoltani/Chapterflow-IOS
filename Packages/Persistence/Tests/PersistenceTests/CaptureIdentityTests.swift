import Foundation
import os
import Testing
@testable import Persistence

// MARK: - CaptureIdentityTests

/// WP-EXT-01 — the token-free signal that lets a Share or Action capture name
/// the account that made it (D2-EXTENSION-ATTRIBUTION).
///
/// The extensions cannot read this account's tokens and must never guess an
/// account, so the app publishes a one-way fingerprint into the App Group both
/// processes already share. What matters about it is as much when it is NOT
/// there — before a sign-in, after a sign-out, after a deletion — as when it is:
/// absence is the fail-closed state that makes a capture explicitly
/// unattributed instead of quietly somebody's.
@Suite("Capture identity")
struct CaptureIdentityTests {

    private static let subjectA = "cognito-subject-a"
    private static let subjectB = "cognito-subject-b"

    private var fingerprintA: String { AccountFingerprint.of(accountSubject: Self.subjectA) }
    private var fingerprintB: String { AccountFingerprint.of(accountSubject: Self.subjectB) }

    // MARK: - Capture identity (D2-EXTENSION-ATTRIBUTION)

    private func makeIdentityStore() -> (SharedCaptureIdentityStore, UserDefaults) {
        let name = "test.identity.\(UUID().uuidString)"
        return (SharedCaptureIdentityStore(suiteName: name), UserDefaults(suiteName: name)!)
    }

    @Test("the signed-in account is published where an extension can read it")
    func publishedIdentityNamesTheAccount() {
        let (store, defaults) = makeIdentityStore()
        #expect(store.publishedFingerprint() == nil)

        #expect(store.publish(accountSubject: Self.subjectA))

        // What the extension reads is the fingerprint, and nothing else: the
        // App Group is readable by both extensions and the widgets, so the
        // account's subject is not written into it.
        #expect(store.publishedFingerprint() == fingerprintA)
        let raw = defaults.string(forKey: SharedCaptureIdentityStore.fingerprintKey)
        #expect(raw == fingerprintA)
        #expect(raw?.contains(Self.subjectA) == false)
    }

    @Test("signing out takes the published name away")
    func clearingIdentityLeavesNoNameBehind() {
        let (store, defaults) = makeIdentityStore()
        #expect(store.publish(accountSubject: Self.subjectA))

        #expect(store.clear())

        // A fingerprint outliving its session is a name a capture could be
        // stamped with while nobody is signed in.
        #expect(store.publishedFingerprint() == nil)
        #expect(defaults.object(forKey: SharedCaptureIdentityStore.fingerprintKey) == nil)
    }

    @Test("B's sign-in replaces A's name rather than joining it")
    func publishingReplacesThePreviousAccount() {
        let (store, _) = makeIdentityStore()
        #expect(store.publish(accountSubject: Self.subjectA))
        #expect(store.publish(accountSubject: Self.subjectB))
        #expect(store.publishedFingerprint() == fingerprintB)
        #expect(fingerprintA != fingerprintB)
    }

    @Test("a value that is not a fingerprint is not an account")
    func malformedPublishedValueIsNotAnAccount() {
        let (store, defaults) = makeIdentityStore()
        // No subject is not a name: it clears rather than publishing nothing.
        #expect(!store.publish(accountSubject: ""))
        #expect(store.publishedFingerprint() == nil)

        for junk in ["", "not-a-digest", String(repeating: "z", count: 64), fingerprintA.uppercased()] {
            defaults.set(junk, forKey: SharedCaptureIdentityStore.fingerprintKey)
            #expect(store.publishedFingerprint() == nil, "\(junk) was read as an account")
        }
    }

    // MARK: - Capture session windows (V5-02, invariants 4 and 7)

    private struct ClockedStore {
        let store: SharedCaptureIdentityStore
        let defaults: UserDefaults
        let clock: WindowClock
    }

    private func makeClockedStore() -> ClockedStore {
        let name = "test.identity.windows.\(UUID().uuidString)"
        let clock = WindowClock()
        return ClockedStore(
            store: SharedCaptureIdentityStore(suiteName: name, now: { clock.now }),
            defaults: UserDefaults(suiteName: name)!,
            clock: clock
        )
    }

    @Test("publishing opens the account's window, and a relaunch inside the same session keeps it")
    func publishOpensAWindowAndARelaunchKeepsIt() {
        let fixture = makeClockedStore()
        let (store, clock) = (fixture.store, fixture.clock)
        clock.now = Date(timeIntervalSince1970: 1_000)
        #expect(store.publish(accountSubject: Self.subjectA))
        clock.now = Date(timeIntervalSince1970: 2_000)
        // A relaunch of the same session publishes again: the window it is in
        // is the one that opened at 1,000.
        #expect(store.publish(accountSubject: Self.subjectA))
        #expect(store.sessionWindows() == [
            CaptureSessionWindow(fingerprint: fingerprintA, openedAt: Date(timeIntervalSince1970: 1_000), closedAt: nil),
        ])
    }

    @Test("a scope-failure clear never closes the window; only an authoritative end does")
    func clearNeverClosesTheWindow() {
        let fixture = makeClockedStore()
        let (store, clock) = (fixture.store, fixture.clock)
        clock.now = Date(timeIntervalSince1970: 1_000)
        #expect(store.publish(accountSubject: Self.subjectA))
        clock.now = Date(timeIntervalSince1970: 1_500)
        #expect(store.clear())
        #expect(store.sessionWindows()?.first?.closedAt == nil)
        #expect(!store.publish(accountSubject: ""))
        #expect(store.sessionWindows()?.first?.closedAt == nil)

        clock.now = Date(timeIntervalSince1970: 2_000)
        #expect(store.closeSessionWindows())
        #expect(store.sessionWindows() == [
            CaptureSessionWindow(
                fingerprint: fingerprintA,
                openedAt: Date(timeIntervalSince1970: 1_000),
                closedAt: Date(timeIntervalSince1970: 2_000)
            ),
        ])
    }

    @Test("publishing B closes the window still open for A")
    func publishingAnotherAccountClosesTheOpenWindow() {
        let fixture = makeClockedStore()
        let (store, clock) = (fixture.store, fixture.clock)
        clock.now = Date(timeIntervalSince1970: 1_000)
        #expect(store.publish(accountSubject: Self.subjectA))
        #expect(store.clear())
        clock.now = Date(timeIntervalSince1970: 3_000)
        #expect(store.publish(accountSubject: Self.subjectB))
        #expect(store.sessionWindows() == [
            CaptureSessionWindow(
                fingerprint: fingerprintA,
                openedAt: Date(timeIntervalSince1970: 1_000),
                closedAt: Date(timeIntervalSince1970: 3_000)
            ),
            CaptureSessionWindow(fingerprint: fingerprintB, openedAt: Date(timeIntervalSince1970: 3_000), closedAt: nil),
        ])
    }

    @Test("the window record holds fingerprint digests and timestamps, never the subject")
    func windowRecordHoldsOnlyDigestsAndTimestamps() throws {
        let fixture = makeClockedStore()
        let (store, defaults) = (fixture.store, fixture.defaults)
        #expect(store.publish(accountSubject: Self.subjectA))
        #expect(store.closeSessionWindows())
        let data = try #require(defaults.data(forKey: CaptureSessionWindows.key))
        let raw = try #require(String(data: data, encoding: .utf8))
        #expect(!raw.contains(Self.subjectA))
        let objects = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(objects.count == 1)
        #expect(Set(objects[0].keys) == ["fingerprint", "openedAt", "closedAt"])
        #expect(objects[0]["fingerprint"] as? String == fingerprintA)
    }

    @Test("the record keeps at most its limit, dropping the oldest closed window and never an open one")
    func windowRecordIsBounded() {
        let fixture = makeClockedStore()
        let (store, clock) = (fixture.store, fixture.clock)
        for index in 0...CaptureSessionWindows.limit {
            clock.now = Date(timeIntervalSince1970: Double(index) * 10)
            #expect(store.publish(accountSubject: "subject-\(index)"))
        }
        let windows = store.sessionWindows() ?? []
        #expect(windows.count == CaptureSessionWindows.limit)
        #expect(windows.first?.openedAt == Date(timeIntervalSince1970: 10))
        #expect(windows.last?.fingerprint == AccountFingerprint.of(accountSubject: "subject-\(CaptureSessionWindows.limit)"))
        #expect(windows.last?.closedAt == nil)
    }

    @Test("the published name is erased with the account")
    func publishedIdentityIsErasedWithTheAccount() {
        // The key is in the App Group, which no account namespace addresses. If
        // the purge does not name it, a deleted account leaves the name its
        // captures are stamped with sitting on the device.
        #expect(
            AppGroupAccountKeys.extensionStaging
                .contains(SharedCaptureIdentityStore.fingerprintKey)
        )
    }
}

/// A clock the window tests set by hand.
private final class WindowClock: Sendable {
    private let instant = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
    var now: Date {
        get { instant.withLock { $0 } }
        set { instant.withLock { $0 = newValue } }
    }
}
