import Foundation
import Testing
@testable import Persistence

// MARK: - Keychain access-group correctness (CF-004 / CF2-018)
//
// Decision D2-AUTH-KEYCHAIN = NO_EXTENSION_TOKEN_SHARING: the Cognito token
// triple MUST live in the app-private Keychain access group and MUST NEVER enter
// the App Group ("group.com.chapterflow") Keychain that ShareExtension /
// ActionExtension are entitled to read. These are static, simulator-provable
// assertions; on-device SecItem access-group enforcement additionally requires a
// signed build + provisioning profile and is classified blocked in the report.

@Suite("Keychain access-group correctness")
struct KeychainEntitlementTests {
    /// The App Group Keychain group that extensions are entitled to read. Tokens
    /// must never be routed here.
    private let appGroupKeychain = "group.com.chapterflow"

    // MARK: Token store configuration (runtime value)

    @Test("token store never uses the App Group as its Keychain access group")
    func tokenStoreUsesAppPrivateGroup() {
        let store = TokenStore()
        // App-private: `nil` resolves to the app's default (application-identifier)
        // Keychain access group on device — never the App Group, never an
        // extension-shared group.
        #expect(store.configuration.accessGroup == nil)
        #expect(store.configuration.accessGroup != AppGroup.identifier)
        #expect(store.configuration.accessGroup != appGroupKeychain)
    }

    // MARK: Static entitlement plist (CF-004 missing entitlement)

    /// Locates the repo `Config/ChapterFlow.entitlements` by walking up from this
    /// test source file. Reads the real, shipped entitlements plist — not a copy.
    private func entitlements(_ relativePath: String) -> [String: Any]? {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<10 {
            let candidate = dir.appendingPathComponent(relativePath)
            if let data = try? Data(contentsOf: candidate),
               let plist = try? PropertyListSerialization.propertyList(
                   from: data, options: [], format: nil) as? [String: Any] {
                return plist
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    private func keychainGroups(_ relativePath: String) -> [String]? {
        guard let plist = entitlements(relativePath) else { return nil }
        return plist["keychain-access-groups"] as? [String]
    }

    @Test("main-app entitlements declare an app-private token Keychain group")
    func mainAppDeclaresAppPrivateGroup() throws {
        let groups = try #require(
            keychainGroups("Config/ChapterFlow.entitlements"),
            "Config/ChapterFlow.entitlements must declare keychain-access-groups (CF-004)"
        )
        #expect(!groups.isEmpty)
        // The default (nil-resolved) group is the first entry; it must be app-private.
        let first = try #require(groups.first)
        #expect(!first.contains("group.com.chapterflow"))
        #expect(first.hasSuffix("com.chapterflow"))
        // No entry may route tokens into the extension-shared App Group Keychain.
        #expect(!groups.contains { $0.contains("group.com.chapterflow") })
    }

    @Test("token Keychain group is disjoint from every extension Keychain group")
    func tokenGroupDisjointFromExtensions() throws {
        let appGroups = try #require(keychainGroups("Config/ChapterFlow.entitlements"))
        let tokenGroupSuffix = try #require(appGroups.first)

        // Extensions live outside this package's write roots; we read (never write)
        // their entitlements to prove the token group is unreachable from them.
        for ext in [
            "ShareExtension/ShareExtension.entitlements",
            "ActionExtension/ActionExtension.entitlements",
        ] {
            if let extGroups = keychainGroups(ext) {
                #expect(
                    !extGroups.contains(tokenGroupSuffix),
                    "\(ext) must not be entitled to the app-private token group"
                )
                // Sanity: extensions are still scoped to the App Group Keychain only.
                #expect(extGroups.allSatisfy { $0.contains("group.com.chapterflow") })
            }
        }
    }
}
