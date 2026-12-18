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

    /// The app's real bundle identifier (ChapterFlow.xcodeproj/project.pbxproj:971/1009,
    /// `PRODUCT_BUNDLE_IDENTIFIER = com.chapterflow.ios`). The *application-identifier*
    /// Keychain access group — the one a `nil` `kSecAttrAccessGroup` query resolves to
    /// with no Keychain-Sharing provisioning — is `$(AppIdentifierPrefix)` + this value.
    /// A declared group whose suffix is anything else (e.g. the bare `com.chapterflow`)
    /// is a *custom* group that requires the provisioning profile to carry it, and
    /// returns `errSecMissingEntitlement` on a signed device that lacks it (CF-004).
    private let appBundleIdentifier = "com.chapterflow.ios"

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
        // The default (nil-resolved) group is the first entry; it must be the
        // *application-identifier* group so it is auto-provisioned and never fails
        // with errSecMissingEntitlement on a signed device (CF-004). That means its
        // suffix must be exactly the app's bundle identifier — NOT the bare
        // `com.chapterflow`, which is a custom, provisioning-dependent group.
        let first = try #require(groups.first)
        #expect(!first.contains("group.com.chapterflow"))
        #expect(
            first.hasSuffix(appBundleIdentifier),
            """
            First keychain-access-group must be the application-identifier group \
            (suffix \(appBundleIdentifier)); got \(first). A non-application-identifier \
            group requires provisioning and fails with errSecMissingEntitlement on \
            device (CF-004).
            """
        )
        // No entry may route tokens into the extension-shared App Group Keychain.
        #expect(!groups.contains { $0.contains("group.com.chapterflow") })
    }

    @Test("token Keychain group is disjoint from every extension Keychain group")
    func tokenGroupDisjointFromExtensions() throws {
        let appGroups = try #require(keychainGroups("Config/ChapterFlow.entitlements"))
        let tokenGroupSuffix = try #require(appGroups.first)

        // CF2-018 follow-up, DONE in WP-EXT-01. Under NO_EXTENSION_TOKEN_SHARING the
        // token triple lives ONLY in the application-identifier group above, so the
        // App Group Keychain ("group.com.chapterflow") the extensions used to declare
        // held no token and the read it enabled — SecItemCopyMatching with
        // kSecAttrAccessGroup="group.com.chapterflow", service="com.chapterflow.tokens"
        // — could only ever fail, rendering the signed-out state for every
        // authenticated user. The extensions now name a capture's account from a
        // fingerprint the app publishes into the App Group *UserDefaults*
        // (SharedCaptureIdentityStore), and declare NO Keychain group at all.
        //
        // So the assertion is now the stronger one: not "the extensions are not
        // entitled to the token group" but "the extensions are entitled to no
        // Keychain group whatsoever". A group reappearing here is a route for the
        // tokens to travel, whatever it is named.
        for ext in [
            "ShareExtension/ShareExtension.entitlements",
            "ActionExtension/ActionExtension.entitlements",
        ] {
            let plist = try #require(
                entitlements(ext),
                "\(ext) must exist and parse — a missing plist would pass vacuously"
            )
            #expect(plist["keychain-access-groups"] == nil, "\(ext) declares a Keychain group")
            // The App Group itself stays: it is how the outbox and the published
            // capture fingerprint are shared.
            let appGroups = plist["com.apple.security.application-groups"] as? [String]
            #expect(appGroups == [appGroupKeychain])
            // And the token group is not named anywhere in the file — not under
            // another key, not in a comment that a later edit could promote.
            let text = try AppGroupSurfaceGuardTests.source(at: ext)
            #expect(!text.contains(tokenGroupSuffix))
        }
    }
}
