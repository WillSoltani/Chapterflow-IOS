import Foundation
import Testing
import CoreKit
@testable import SocialFeature

/// OD-30 (CL-005 iOS half): iOS v1 shows, edits, stores and sends only the
/// profile fields the server stores. The emoji avatar and the four privacy
/// toggles no server surface consumes are gone; avatars fall back to initials;
/// deployed bodies that still carry the removed keys decode.
@Suite("OD-30: only server-stored profile fields (CL-005 iOS half)")
struct ServerStoredProfileFieldsTests {

    /// The identifiers OD-30 removes, matched as whole identifiers only.
    static let removedIdentifiers = [
        "avatarEmoji", "partnerAvatarEmoji", "showProgress", "useDisplayName",
        "leaderboardOptIn", "discoverabilityOptIn"
    ]

    /// `Packages/`, resolved from this test file.
    private static func packagesRoot(file: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent() // SocialFeatureTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SocialFeature
            .deletingLastPathComponent() // Packages
    }

    private static func socialSource(_ relative: String) throws -> String {
        let url = packagesRoot().appendingPathComponent("SocialFeature/Sources/SocialFeature/\(relative)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Every `.swift` file under `Packages/*/Sources`.
    private static func productionSources() -> [URL] {
        let root = packagesRoot()
        let packages = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var files: [URL] = []
        for package in packages {
            let sources = package.appendingPathComponent("Sources")
            guard let walker = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil) else {
                continue
            }
            for case let url as URL in walker where url.pathExtension == "swift" && !url.path.contains("/.build/") {
                files.append(url)
            }
        }
        return files
    }

    // MARK: - W

    @Test("no production source declares a removed profile field")
    func noSourceDeclaresRemovedProfileFields() throws {
        let files = Self.productionSources()
        #expect(files.count > 200, "the scan covered only \(files.count) files: refusing a vacuous pass")
        #expect(files.contains { $0.lastPathComponent == "PrivacySettings.swift" }, "the scan missed SocialFeature")
        let pattern = #"\b("# + Self.removedIdentifiers.joined(separator: "|") + #")\b"#
        let regex = try NSRegularExpression(pattern: pattern)
        var hits: [String] = []
        for url in files {
            guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for (index, line) in source.components(separatedBy: "\n").enumerated()
            where regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                hits.append("\(url.lastPathComponent):\(index + 1)")
            }
        }
        #expect(hits.isEmpty, "removed OD-30 fields still declared at \(hits)")
    }

    @Test("the privacy screen offers only the two server-stored toggles")
    func privacyScreenOffersOnlyServerStoredToggles() throws {
        // The value type holds exactly the two toggles the server stores.
        let stored = Mirror(reflecting: PrivacySettings.default).children.compactMap(\.label)
        #expect(stored == ["showStreak", "showBooksFinished"], "PrivacySettings holds \(stored)")

        // The screen draws exactly two toggles, bound to those two keys.
        let view = try Self.socialSource("Views/PrivacySettingsView.swift")
        let calls = view.components(separatedBy: "privacyToggle(").count - 1
        #expect(calls == 3, "expected two toggle call sites plus the helper's declaration, found \(calls)")
        #expect(view.components(separatedBy: "Toggle(").count - 1 == calls + 1, "a toggle bypasses the helper")
        #expect(view.contains("model.visibility?.showStreak"))
        #expect(view.contains("model.visibility?.showBooksFinished"))
    }

    @Test("every avatar renders initials, never an emoji")
    func avatarRendersInitialsNeverEmoji() throws {
        let avatar = try Self.socialSource("Views/Components/AvatarView.swift")
        let body = try #require(avatar.components(separatedBy: "#Preview").first)
        #expect(!body.localizedCaseInsensitiveContains("emoji"), "AvatarView still has an emoji path")
        let texts = body.components(separatedBy: "Text(").dropFirst().map { $0.prefix(9) }
        #expect(texts == ["initials)"], "AvatarView draws \(texts), not only the initials")

        // Own profile, pairs list, pair detail and public profile pass initials only.
        let sites = [
            "Views/ProfileView.swift": "profile.initials",
            "Views/Pairs/PairsView.swift": "pair.initials",
            "Views/Pairs/PairDetailView.swift": "currentPair.initials",
            "Views/PublicProfileView.swift": "profile.initials"
        ]
        for (file, initials) in sites {
            let source = try Self.socialSource(file)
            let call = try #require(source.components(separatedBy: "AvatarView(").dropFirst().first, "\(file) has no avatar")
            let arguments = String(call.prefix(200))
            #expect(arguments.contains("initials: \(initials)"), "\(file) avatar is not drawn from \(initials)")
            #expect(!arguments.localizedCaseInsensitiveContains("emoji"), "\(file) still hands the avatar an emoji")
        }
        // The profile editor offers no emoji picker.
        let editor = try Self.socialSource("Views/EditProfileView.swift")
        #expect(!editor.localizedCaseInsensitiveContains("emoji"))

        // No name means one neutral placeholder.
        let anonymous = try JSONDecoder.chapterFlow.decode(
            PublicProfileResponse.self,
            from: Data(#"{"profile":{"userId":"u","displayName":null,"tier":"reader","badgeCount":0}}"#.utf8)
        ).profile
        #expect(anonymous.initials == "?")
    }

    // MARK: - X

    @Test("a public profile carrying the removed avatar key still decodes")
    func publicProfileDecodesWithAvatarEmojiKeyPresent() throws {
        // W2-SOCIAL-SURFACES Contracts: the W1 route always sends "avatarEmoji": null.
        let profile = try JSONDecoder.chapterFlow.decode(
            PublicProfileResponse.self, from: Data(DeployedPublicProfileTests.w1Fixture.utf8)
        ).profile
        #expect(profile.userId == "user-partner-synthetic")
        #expect(profile.initials == "SP")

        // A non-null value for the removed key is ignored, never a failure.
        let withEmoji = DeployedPublicProfileTests.w1Fixture
            .replacingOccurrences(of: #""avatarEmoji":null"#, with: #""avatarEmoji":"🦊""#)
        #expect(withEmoji.contains("🦊"))
        let decorated = try JSONDecoder.chapterFlow.decode(PublicProfileResponse.self, from: Data(withEmoji.utf8))
        #expect(decorated.profile == profile)

        // The own profile (deployed identity + settings shape), a pair and the
        // privacy block still decode with every removed key present.
        let own = try JSONDecoder.chapterFlow.decode(
            OwnProfileResponse.self,
            from: Data(#"{"profile":{"displayName":"Reader Will","avatarEmoji":"📚"},"identity":{"sub":"u1"}}"#.utf8)
        )
        #expect(own.profile.userId == "u1")
        #expect(own.profile.initials == "RW")
        let pair = try JSONDecoder.chapterFlow.decode(
            ReadingPair.self,
            from: Data(#"{"partnerId":"p1","partnerDisplayName":"Ada","partnerAvatarEmoji":"📚","status":"active"}"#.utf8)
        )
        #expect(pair.initials == "A")
        let privacy = try JSONDecoder.chapterFlow.decode(
            PrivacySettings.self,
            from: Data(#"""
            {"showStreak":true,"showBooksFinished":false,"showProgress":true,"useDisplayName":false,
             "leaderboardOptIn":true,"discoverabilityOptIn":true}
            """#.utf8)
        )
        #expect(privacy.showStreak)
        #expect(!privacy.showBooksFinished)
    }
}
