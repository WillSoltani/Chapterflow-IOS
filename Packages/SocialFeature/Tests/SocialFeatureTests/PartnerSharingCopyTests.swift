import Foundation
import Testing
@testable import SocialFeature

/// A partner sees a streak or a books figure only after its owner turned that
/// setting on (`_lib/public-profile-core.ts` `readPublicProfileVisibility`:
/// absent settings are off), so no pairing screen may promise the figures and
/// none may say that somebody hid them.
@Suite("Reading partners: the copy matches what the server shares")
struct PartnerSharingCopyTests {

    private static func source(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SocialFeature")
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    @Test("a figure the partner does not share reads Not shared")
    func unsharedFigureIsNotBlamedOnThePartner() {
        #expect(PartnerFigureCopy.hidden == "Not shared")
    }

    @Test("no pairing screen promises that partners see each other's streak or progress", arguments: [
        "Views/Pairs/InvitePairView.swift",
        "Views/Pairs/AcceptInviteView.swift",
        "Views/Pairs/PairsEmptyStateView.swift",
        "Views/Pairs/PairDetailView.swift",
        "Views/Safety/PairingConsentView.swift",
        "Views/Safety/BlockedPeopleView.swift",
    ])
    func noScreenPromisesTheFigures(file: String) throws {
        let source = try Self.source(file)
        for promise in [
            "each other's progress", "each other's streak", "each other's reading progress", "see your progress again",
        ] {
            #expect(!source.contains(promise), "\(file) promises \"\(promise)\"")
        }
    }

    @Test("invite and acceptance name the setting by the name its row has on Profile")
    func copyNamesTheRealSetting() throws {
        let profile = try Self.source("Views/ProfileView.swift")
        #expect(profile.contains("Text(\"Privacy Settings\")"))
        for file in ["Views/Pairs/InvitePairView.swift", "Views/Pairs/AcceptInviteView.swift"] {
            #expect(try Self.source(file).contains("share your streak and progress from Privacy Settings in Profile."), "\(file)")
        }
    }

    /// `users/[userId]/profile` sends the name, the tier and the badge count of
    /// an active partner whatever the two settings say.
    @Test("consent says what a partner always sees and what stays the reader's choice")
    func consentCoversWhatIsAlwaysVisible() throws {
        let consent = try Self.source("Views/Safety/PairingConsentView.swift")
        #expect(consent.contains("\"See each other's name, reader level and badge count\""))
        #expect(consent.contains("\"Share your streak and progress, if you choose to\""))
    }
}
