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
