import Testing
import Foundation
@testable import AuthKit
import Persistence

@Suite("Account lifecycle notice")
@MainActor
struct AccountLifecycleNoticeTests {

    private func defaults(_ name: String) throws -> UserDefaults {
        let store = try #require(UserDefaults(suiteName: "test.authkit.\(name).\(UUID().uuidString)"))
        return store
    }

    @Test("a recorded notice is delivered exactly once")
    func noticeIsTakeOnce() throws {
        let store = UserDefaultsAccountLifecycleNoticeStore(defaults: try defaults("takeonce"))
        #expect(store.takePending() == nil)
        store.record(.deleted)
        #expect(store.takePending() == .deleted)
        // A confirmation that came back on a later launch would be describing
        // something that already finished.
        #expect(store.takePending() == nil)
    }

    @Test("deletion and deactivation are told apart")
    func noticesAreDistinct() throws {
        let store = UserDefaultsAccountLifecycleNoticeStore(defaults: try defaults("distinct"))
        store.record(.deactivated)
        #expect(store.takePending() == .deactivated)
        #expect(AccountLifecycleNotice.deleted.message != AccountLifecycleNotice.deactivated.message)
        #expect(AccountLifecycleNotice.deactivated.message.contains("Sign in again"))
    }

    /// The terminal surface of the delete flow is this banner, not the sheet:
    /// sign-out tears the sheet down within a frame of it committing its receipt.
    /// A partial purge that does not cross this boundary is silently upgraded to
    /// a clean confirmation — including the all-stores-failed receipt a build
    /// with no erasure wired produces.
    @Test("an incomplete purge crosses the sign-out boundary as an incomplete purge")
    func partialDeletionIsCarriedAcrossTheBoundary() throws {
        #expect(AccountLifecycleNotice.deletion(isComplete: true) == .deleted)
        #expect(AccountLifecycleNotice.deletion(isComplete: false) == .deletedWithDataRemaining)

        let store = UserDefaultsAccountLifecycleNoticeStore(defaults: try defaults("partial"))
        store.record(.deletion(isComplete: false))
        #expect(store.takePending() == .deletedWithDataRemaining)
        #expect(store.takePending() == nil)

        let partial = AccountLifecycleNotice.deletedWithDataRemaining.message
        #expect(partial.contains("could not be removed"))
        #expect(partial.contains("deleting the app"))
        #expect(partial != AccountLifecycleNotice.deleted.message)
        // A complete purge still gets to say the device is clear.
        #expect(!AccountLifecycleNotice.deleted.message.contains("could not be removed"))
        #expect(AccountLifecycleNotice.deleted.message.contains("removed from this device"))
    }

    @Test("every notice says which lifecycle change happened")
    func everyNoticeIsDistinct() {
        let messages = AccountLifecycleNotice.allCases.map(\.message)
        #expect(Set(messages).count == AccountLifecycleNotice.allCases.count)
        #expect(messages.allSatisfy { !$0.isEmpty })
    }

    @Test("an unrecognised stored value is cleared rather than shown")
    func unknownValueIsNotANotice() throws {
        let store = try defaults("unknown")
        store.set("something-a-later-build-wrote", forKey: UserDefaultsAccountLifecycleNoticeStore.key)
        let notices = UserDefaultsAccountLifecycleNoticeStore(defaults: store)
        #expect(notices.takePending() == nil)
        #expect(store.string(forKey: UserDefaultsAccountLifecycleNoticeStore.key) == nil)
    }

    @Test("the no-op store records nothing and has nothing pending")
    func noopStoreIsInert() {
        let store = NoopAccountLifecycleNoticeStore()
        store.record(.deleted)
        #expect(store.takePending() == nil)
    }

    @Test("the entry surface takes the pending notice once, at construction")
    func authFlowModelTakesTheNoticeOnce() throws {
        let store = UserDefaultsAccountLifecycleNoticeStore(defaults: try defaults("authflow"))
        store.record(.deleted)

        let service = previewAuthService()
        let first = AuthFlowModel(
            authService: service,
            sessionManager: SessionManager(tokenStore: InMemoryTokenStore()),
            lifecycleNoticeStore: store
        )
        #expect(first.lifecycleNotice == .deleted)
        first.dismissLifecycleNotice()
        #expect(first.lifecycleNotice == nil)

        let second = AuthFlowModel(
            authService: service,
            sessionManager: SessionManager(tokenStore: InMemoryTokenStore()),
            lifecycleNoticeStore: store
        )
        #expect(second.lifecycleNotice == nil)
    }
}
