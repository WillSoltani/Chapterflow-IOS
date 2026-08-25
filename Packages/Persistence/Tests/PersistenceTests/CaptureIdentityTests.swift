import Foundation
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
