import Foundation
import Testing
@testable import Persistence

// MARK: - Corruption policy (D2-CORRUPTION-POLICY = READ_ONLY_DEGRADE_CONSENTED_RESET)
//
// Corrupt or unreadable local auth state must degrade to a typed read-only reason
// and must NEVER reset automatically. A destructive clear happens only when an
// explicit consent value is supplied.

/// A ``KeychainStoring`` backend whose reads always fail, simulating a locked
/// device or `errSecMissingEntitlement`.
private struct FailingKeychain: KeychainStoring {
    func set(_ data: Data, for account: String) throws {
        throw PersistenceError.keychain(-34018)
    }
    func data(for account: String) throws -> Data? {
        throw PersistenceError.keychain(-34018)
    }
    func remove(_ account: String) throws {}
}

@Suite("Local auth-state corruption policy")
struct LocalAuthStateTests {
    private let account = "auth.tokens"
    private let sample = StoredTokens(
        idToken: "id", accessToken: "acc", refreshToken: "ref",
        expiresAt: Date.distantFuture
    )

    private func store(_ keychain: any KeychainStoring) -> TokenStore {
        TokenStore(configuration: .default, account: account, keychain: keychain)
    }

    @Test("empty store is healthy with no session")
    func emptyIsHealthy() {
        #expect(store(InMemoryKeychain()).inspectHealth() == .healthy(hasSession: false))
    }

    @Test("a decodable token item reports a healthy session")
    func decodableIsHealthy() throws {
        let keychain = InMemoryKeychain()
        let s = store(keychain)
        try s.save(sample)
        #expect(s.inspectHealth() == .healthy(hasSession: true))
    }

    @Test("corrupt bytes degrade to read-only and are never auto-deleted")
    func corruptDegradesReadOnlyNonDestructively() throws {
        let keychain = InMemoryKeychain()
        try keychain.set(Data("this-is-not-json".utf8), for: account)
        let s = store(keychain)

        // Typed read-only reason, no mutation.
        #expect(s.inspectHealth() == .degradedReadOnly(.corruptTokenData))
        #expect(throws: PersistenceError.invalidTokenData) { try s.load() }
        // The corrupt bytes are RETAINED — degrade did not reset the item.
        #expect(try keychain.data(for: account) != nil)
    }

    @Test("unreadable Keychain degrades to read-only without deleting")
    func unreadableDegradesReadOnly() {
        #expect(store(FailingKeychain()).inspectHealth() == .degradedReadOnly(.unreadableKeychain))
    }

    @Test("reset requires explicit consent; a withheld consent is a no-op")
    func resetRequiresConsent() throws {
        let keychain = InMemoryKeychain()
        try keychain.set(Data("corrupt".utf8), for: account)
        let s = store(keychain)

        // Withheld consent must not touch the store.
        #expect(try s.resetWithConsent(.init(granted: false)) == false)
        #expect(try keychain.data(for: account) != nil)
        #expect(s.inspectHealth() == .degradedReadOnly(.corruptTokenData))

        // Explicit consent is the only path that clears the corrupt item.
        #expect(try s.resetWithConsent(.init(granted: true)) == true)
        #expect(try keychain.data(for: account) == nil)
        #expect(s.inspectHealth() == .healthy(hasSession: false))
    }
}
