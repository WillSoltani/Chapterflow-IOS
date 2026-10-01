import Testing
import Foundation
import Models
import CoreKit
import Networking
@testable import SocialFeature

// MARK: - PrivacySettings model tests

@Suite("PrivacySettings")
struct PrivacySettingsTests {

    @Test("default settings are all private-friendly")
    func defaultsArePrivate() {
        let settings = PrivacySettings.default
        #expect(!settings.showStreak)
        #expect(!settings.showBooksFinished)
        #expect(!settings.showProgress)
        #expect(settings.useDisplayName)       // display name = privacy-respecting
        #expect(!settings.leaderboardOptIn)
        #expect(!settings.discoverabilityOptIn)
    }

    @Test("PrivacySettings encodes and decodes round-trip")
    func codableRoundTrip() throws {
        let original = PrivacySettings(
            showStreak: true,
            showBooksFinished: false,
            showProgress: true,
            useDisplayName: true,
            leaderboardOptIn: false,
            discoverabilityOptIn: true
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PrivacySettings.self, from: data)
        #expect(decoded == original)
    }

    @Test("PrivacySettings decodes with extra unknown keys (forward compatibility)")
    func forwardCompatibleDecoding() throws {
        let json = """
        {"showStreak":true,"showBooksFinished":false,"showProgress":false,
         "useDisplayName":true,"leaderboardOptIn":false,"discoverabilityOptIn":false,
         "futureUnknownKey":"someValue"}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(PrivacySettings.self, from: json)
        #expect(decoded.showStreak)
        #expect(!decoded.showBooksFinished)
    }
}

// MARK: - PublicProfile visibility-helper tests (P7.8 client-side enforcement)

@Suite("PublicProfile.visibilityHelpers")
struct PublicProfileVisibilityTests {

    private func makeProfile(streak: Int? = 7, books: Int? = 12) -> PublicProfile {
        PublicProfile(
            userId: "u1",
            displayName: "Test Partner",
            avatarUrl: nil,
            avatarEmoji: nil,
            tier: .analyst,
            currentStreak: streak,
            booksFinished: books,
            equippedFrame: nil,
            equippedTheme: nil,
            badgeCount: 3,
            joinedAt: nil
        )
    }

    // MARK: Server-truth mode (privacySettings == nil)

    @Test("visibleStreak returns server value when no settings provided")
    func streakPassThroughNoSettings() {
        let profile = makeProfile(streak: 7)
        #expect(profile.visibleStreak(honoring: nil) == 7)
    }

    @Test("visibleStreak returns nil when server already hid it (nil value, no settings)")
    func streakNilFromServer() {
        let profile = makeProfile(streak: nil)
        #expect(profile.visibleStreak(honoring: nil) == nil)
    }

    @Test("visibleBooksFinished returns server value when no settings provided")
    func booksPassThroughNoSettings() {
        let profile = makeProfile(books: 12)
        #expect(profile.visibleBooksFinished(honoring: nil) == 12)
    }

    // MARK: Client-side enforcement (privacySettings != nil)

    @Test("hidden streak is nil even when server returned a value")
    func streakHiddenByPrivacySettings() {
        let profile = makeProfile(streak: 7)
        let settings = PrivacySettings(showStreak: false)
        // Server returned 7 but user hid it — must be nil.
        #expect(profile.visibleStreak(honoring: settings) == nil)
    }

    @Test("visible streak is returned when settings allow sharing")
    func streakVisibleWhenAllowed() {
        let profile = makeProfile(streak: 7)
        let settings = PrivacySettings(showStreak: true)
        #expect(profile.visibleStreak(honoring: settings) == 7)
    }

    @Test("hidden books-finished is nil even when server returned a value")
    func booksHiddenByPrivacySettings() {
        let profile = makeProfile(books: 12)
        let settings = PrivacySettings(showBooksFinished: false)
        // Server returned 12 but user hid it — must be nil.
        #expect(profile.visibleBooksFinished(honoring: settings) == nil)
    }

    @Test("visible books-finished returned when settings allow sharing")
    func booksVisibleWhenAllowed() {
        let profile = makeProfile(books: 12)
        let settings = PrivacySettings(showBooksFinished: true)
        #expect(profile.visibleBooksFinished(honoring: settings) == 12)
    }

    @Test("streak hidden when server returns nil AND settings disallow — stays nil")
    func streakNilBothServerAndSettings() {
        let profile = makeProfile(streak: nil)
        let settings = PrivacySettings(showStreak: false)
        #expect(profile.visibleStreak(honoring: settings) == nil)
    }

    @Test("streak nil from server even when settings say show — server truth wins")
    func serverNilDominatesEvenWhenSettingsAllow() {
        let profile = makeProfile(streak: nil)
        let settings = PrivacySettings(showStreak: true)
        // Server hid it (nil); client settings say show — nil still wins (server truth).
        #expect(profile.visibleStreak(honoring: settings) == nil)
    }
}

// MARK: - CL-005 iOS half: the display name and the two partner toggles save
// through the shapes the deployed backend accepts (W1-SOCIAL-CONTRACT
// invariants 21-23; contract owner W1-BE-PROFILE-PREFS).
//
// Every test drives the PRODUCTION path: the model over `LiveSocialRepository`
// over `MockAPIClient`, which records each endpoint and decodes each body with
// the app's own decoder. Bodies are copied from the deployed route source
// (backend `ef6f6a7ee`); the file and lines are quoted on each fixture.

private enum ProfileSaveBody {
    /// `PATCH /book/me/profile` answers with `buildProfileResponse`
    /// (`me/profile/route.ts:490`, the same shape as GET, `:272-293`), whose
    /// `profile` is the stored, sanitized profile (`sanitizeProfileForResponse`,
    /// `:261-270`).
    static func echo(_ storedName: String?) -> String {
        let profile = storedName.map { #"{"displayName":"\#($0)"}"# } ?? "null"
        let identityName = storedName.map { #""\#($0)""# } ?? "null"
        return #"""
        {"profile":\#(profile),"identity":{"sub":"user-123","email":null,"emailVerified":false,"displayName":\#(identityName),"authDisplayName":null,"profileDisplayName":\#(identityName),"givenName":null,"familyName":null,"preferredUsername":null,"source":"profile"},"inferredLocation":null,"updatedAt":"2026-09-30T10:00:00.000Z"}
        """#
    }
}

private enum SettingsBody {
    /// `GET /book/me/settings`, `me/settings/route.ts:81-91`:
    /// `{settings: <stored object>|null, updatedAt}`. `publicProfile` is absent
    /// here (a reader who never touched the toggles).
    static let storedWithoutPublicProfile = #"""
    {"settings":{"notifications":{"readingReminderEnabled":true},"privacy":{"saveReadingHistory":true}},"updatedAt":"2026-09-29T10:00:00.000Z"}
    """#

    /// The same route for a fresh account: nothing stored.
    static let nothingStored = #"""
    {"settings":null,"updatedAt":null}
    """#

    /// `GET` (or the `PATCH` answer, `me/settings/route.ts:171-174`, which is the
    /// MERGED stored object) with `settings.privacy.publicProfile` present.
    static func stored(showStreak: Bool?, showBooksFinished: Bool?) -> String {
        var keys: [String] = []
        if let showStreak { keys.append(#""showStreak":\#(showStreak)"#) }
        if let showBooksFinished { keys.append(#""showBooksFinished":\#(showBooksFinished)"#) }
        let publicProfile = "{" + keys.joined(separator: ",") + "}"
        return #"""
        {"settings":{"notifications":{"readingReminderEnabled":true},"privacy":{"saveReadingHistory":true,"publicProfile":\#(publicProfile)}},"updatedAt":"2026-09-30T10:00:00.000Z"}
        """#
    }
}

private enum SaveRoute {
    static let profile = "/book/me/profile"
    static let settings = "/book/me/settings"
}

/// The keys OD-30 removes and invariant 23 forbids on the wire.
private let neverSentKeys = [
    "showProgress", "useDisplayName", "leaderboardOptIn", "discoverabilityOptIn", "avatarEmoji",
]

private func stub(_ json: String) -> MockAPIClient.Stub { .success(Data(json.utf8)) }

private func saveTestNamespace() -> String {
    let digest = UUID().uuidString.lowercased().filter { $0.isHexDigit }
    let padded = (digest + String(repeating: "c", count: 64)).prefix(64)
    return "account-v1-\(padded)"
}

private func liveRepository(_ client: MockAPIClient) throws -> LiveSocialRepository {
    try LiveSocialRepository(client: client, storageNamespace: saveTestNamespace())
}

/// The JSON object an endpoint sent, or `nil` when it sent no object.
private func sentObject(_ endpoint: Endpoint) -> NSDictionary? {
    guard let data = endpoint.httpBody else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary
}

private func sentText(_ endpoint: Endpoint) -> String {
    endpoint.httpBody.flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
}

@MainActor
@Suite("CL-005: the display name saves through PATCH /book/me/profile")
struct DisplayNameSaveTests {

    /// Target U. The trimmed name goes to the profile route as
    /// `{"profile":{"displayName":…}}`, and the save is reported only because the
    /// server's `profile.displayName` echoes it. Reverted to the settings PATCH,
    /// the path is wrong.
    @Test("the name goes to PATCH /book/me/profile and is saved only when echoed")
    func displayNameSaveUsesProfileRouteAndConfirmsFromEcho() async throws {
        let client = MockAPIClient()
        await client.setStub(stub(ProfileSaveBody.echo("Ada Lovelace")), for: SaveRoute.profile)
        let model = ProfileModel(repository: try liveRepository(client))
        model.editDisplayName = "  Ada Lovelace \n"

        let saved = await model.saveDisplayName()

        #expect(saved)
        #expect(model.saveError == nil)
        #expect(model.profile?.displayName == "Ada Lovelace")
        let sent = await client.recordedEndpoints
        #expect(sent.count == 1)
        let request = try #require(sent.first)
        #expect(request.method == .patch)
        #expect(request.path == SaveRoute.profile)
        #expect(sentObject(request) == ["profile": ["displayName": "Ada Lovelace"]] as NSDictionary)
        #expect(!sent.contains { $0.path == SaveRoute.settings })
        for key in neverSentKeys {
            #expect(!sentText(request).contains(key), "\(key) is never sent")
        }
    }

    /// Invariant 21: a 200 whose `profile.displayName` is not what was sent
    /// (the route drops what it does not store, `me/profile/route.ts:145-259`)
    /// is not a saved name, and neither is a 200 with no stored profile at all.
    @Test("a 200 that does not echo the name is not reported saved", arguments: [
        "Someone Else" as String?,
        nil,
    ])
    func unechoedNameIsNotReportedSaved(stored: String?) async throws {
        let client = MockAPIClient()
        await client.setStub(stub(ProfileSaveBody.echo(stored)), for: SaveRoute.profile)
        let model = ProfileModel(repository: try liveRepository(client))
        model.editDisplayName = "Ada Lovelace"

        let saved = await model.saveDisplayName()

        #expect(!saved)
        #expect(model.saveError == ProfileModel.displayNameNotConfirmedMessage)
        #expect(model.editDisplayName == "Ada Lovelace", "the reader's edit stays in the editor")
    }

    /// Invariant 21: a 400 keeps the editor open with the server's message. The
    /// envelope is the deployed route's own `invalid_input`
    /// (`me/profile/route.ts:340-346`); `ErrorMapper` maps a 400 `invalid_*` to
    /// `.invalidInput(<server message>)` (`ErrorEnvelope.swift`, the 400 branch).
    @Test("a 400 keeps the editor open with the server's message")
    func rejectedNameKeepsEditorOpenWithServerMessage() async throws {
        let serverMessage = "Tell us where you found ChapterFlow when you choose Other."
        let client = MockAPIClient()
        await client.setStub(.failure(.invalidInput(serverMessage)), for: SaveRoute.profile)
        let model = ProfileModel(repository: try liveRepository(client))
        model.editDisplayName = "Ada Lovelace"

        let saved = await model.saveDisplayName()

        #expect(!saved, "the editor stays open: EditProfileView dismisses only on a confirmed save")
        #expect(model.saveError == serverMessage)
        #expect(model.editDisplayName == "Ada Lovelace")
    }

    /// The route keeps at most 80 characters (`cleanDisplayName`,
    /// `me/profile/route.ts:114-116`, a JavaScript `slice`, so UTF-16 units). The
    /// editor holds no more, so the server never cuts what the reader typed.
    @Test("the editor is capped at the route's 80 characters")
    func displayNameEditorIsCappedAtEighty() async throws {
        #expect(ProfileModel.displayNameLimit == 80)
        let plain = ProfileModel.cappedDisplayName(String(repeating: "a", count: 100))
        #expect(plain.utf16.count == 80)
        let emoji = ProfileModel.cappedDisplayName(String(repeating: "📚", count: 41))
        #expect(emoji == String(repeating: "📚", count: 40), "never splits a character")
        #expect(ProfileModel.cappedDisplayName("Ada") == "Ada")

        let client = MockAPIClient()
        await client.setStub(stub(ProfileSaveBody.echo(String(repeating: "a", count: 80))), for: SaveRoute.profile)
        let model = ProfileModel(repository: try liveRepository(client))
        model.editDisplayName = String(repeating: "a", count: 120)
        #expect(await model.saveDisplayName())
        let request = try #require(await client.recordedEndpoints.first)
        let sentName = (sentObject(request)?["profile"] as? NSDictionary)?["displayName"] as? String
        #expect(sentName?.utf16.count == 80)
    }

    @Test("a blank name sends nothing")
    func blankNameSendsNothing() async throws {
        let client = MockAPIClient()
        let model = ProfileModel(repository: try liveRepository(client))
        model.editDisplayName = "   "

        #expect(!(await model.saveDisplayName()))
        #expect(await client.recordedEndpoints.isEmpty)
    }
}

@MainActor
@Suite("CL-005: the partner toggles save through settings.privacy.publicProfile")
struct PartnerVisibilitySaveTests {

    /// Target V. The toggles load from `settings.privacy.publicProfile` and a
    /// change sends exactly the two stored keys, nested. Reverted to the old
    /// top-level `privacySettings` body, the body differs.
    @Test("a toggle sends exactly the two publicProfile keys, nested")
    func privacySaveSendsOnlyPublicProfileKeysNested() async throws {
        let client = MockAPIClient()
        await client.setStub(stub(SettingsBody.storedWithoutPublicProfile), for: SaveRoute.settings)
        let model = PrivacySettingsModel(repository: try liveRepository(client))
        await model.load()
        #expect(model.loadState == .loaded)
        #expect(model.visibility == PartnerVisibility(showStreak: false, showBooksFinished: false))

        // The PATCH answer is the merged stored object (`me/settings/route.ts:171-174`).
        await client.setStub(
            stub(SettingsBody.stored(showStreak: true, showBooksFinished: false)),
            for: SaveRoute.settings
        )
        await model.setShowStreak(true)

        let sent = await client.recordedEndpoints
        #expect(sent.map(\.method) == [.get, .patch])
        let patch = try #require(sent.last)
        #expect(patch.path == SaveRoute.settings)
        #expect(sentObject(patch) == [
            "settings": ["privacy": ["publicProfile": ["showStreak": true, "showBooksFinished": false]]],
        ] as NSDictionary)
        for key in neverSentKeys {
            #expect(!sentText(patch).contains(key), "\(key) is never sent")
        }
        #expect(model.saveState == .saved)
        #expect(model.visibility == PartnerVisibility(showStreak: true, showBooksFinished: false))
    }

    /// Target V. A failed `GET /book/me/settings` makes the toggles
    /// unavailable: nothing is defaulted, and nothing can be sent.
    @Test("a failed settings read leaves the toggles unavailable, not defaulted")
    func privacyTogglesUnavailableWhenSettingsGetFails() async throws {
        let client = MockAPIClient()
        await client.setStub(
            .failure(.server(code: "service_unavailable", message: "The service is unavailable.", requestId: "req-1")),
            for: SaveRoute.settings
        )
        let model = PrivacySettingsModel(repository: try liveRepository(client))
        await model.load()

        #expect(model.loadState == .unavailable("The service is unavailable."))
        #expect(model.visibility == nil)
        await model.setShowStreak(true)
        await model.setShowBooksFinished(true)
        let sent = await client.recordedEndpoints
        #expect(sent.map(\.method) == [.get], "nothing is saved over a state the app never read")
        #expect(model.saveState == .idle)
    }

    /// Invariant 22: what the server stored is what the toggles show; an absent
    /// key (or nothing stored) is off, as the server treats it.
    @Test("the toggles show what is stored; an absent key is off", arguments: [
        (SettingsBody.stored(showStreak: true, showBooksFinished: nil), PartnerVisibility(showStreak: true, showBooksFinished: false)),
        (SettingsBody.stored(showStreak: nil, showBooksFinished: true), PartnerVisibility(showStreak: false, showBooksFinished: true)),
        (SettingsBody.storedWithoutPublicProfile, PartnerVisibility(showStreak: false, showBooksFinished: false)),
        (SettingsBody.nothingStored, PartnerVisibility(showStreak: false, showBooksFinished: false)),
    ])
    func togglesLoadFromStoredPublicProfile(body: String, expected: PartnerVisibility) async throws {
        let client = MockAPIClient()
        await client.setStub(stub(body), for: SaveRoute.settings)
        let model = PrivacySettingsModel(repository: try liveRepository(client))
        await model.load()

        #expect(model.loadState == .loaded)
        #expect(model.visibility == expected)
    }

    /// A body that is not the route's `{settings, updatedAt}` is unknown, not
    /// "everything off".
    @Test("a body without settings is unavailable, not off")
    func bodyWithoutSettingsIsUnavailable() async throws {
        let client = MockAPIClient()
        await client.setStub(stub(#"{"tone":"direct"}"#), for: SaveRoute.settings)
        let model = PrivacySettingsModel(repository: try liveRepository(client))
        await model.load()

        guard case .unavailable = model.loadState else {
            Issue.record("expected unavailable, got \(model.loadState)")
            return
        }
        #expect(model.visibility == nil)
    }

    /// Never signal success before confirmation: a 200 whose merged
    /// `publicProfile` is not what was sent is not saved, and the toggle shows
    /// what the server stored.
    @Test("a save the server does not echo is not reported saved")
    func unechoedToggleIsNotReportedSaved() async throws {
        let client = MockAPIClient()
        await client.setStub(stub(SettingsBody.storedWithoutPublicProfile), for: SaveRoute.settings)
        let model = PrivacySettingsModel(repository: try liveRepository(client))
        await model.load()
        await client.setStub(
            stub(SettingsBody.stored(showStreak: false, showBooksFinished: false)),
            for: SaveRoute.settings
        )

        await model.setShowStreak(true)

        #expect(model.saveState == .error(PrivacySettingsModel.notConfirmedMessage))
        #expect(model.visibility == PartnerVisibility(showStreak: false, showBooksFinished: false))
    }

    @Test("a failed save shows the failure and puts the toggle back")
    func failedSaveRevertsToTheStoredValue() async throws {
        let client = MockAPIClient()
        await client.setStub(stub(SettingsBody.storedWithoutPublicProfile), for: SaveRoute.settings)
        let model = PrivacySettingsModel(repository: try liveRepository(client))
        await model.load()
        await client.setStub(.failure(.invalidInput("Unknown settings key: privacySettings")), for: SaveRoute.settings)

        await model.setShowBooksFinished(true)

        #expect(model.saveState == .error("Unknown settings key: privacySettings"))
        #expect(model.visibility == PartnerVisibility(showStreak: false, showBooksFinished: false))
    }

    /// Invariant 23 (OD-30 interim): the screen offers only the two toggles the
    /// server stores; the other four are never offered, so never shown as saved.
    @Test("the privacy screen offers only the two stored toggles")
    func privacyScreenOffersOnlyTheStoredToggles() throws {
        let sources = try ["PrivacySettingsView.swift", "PrivacySettingsModel.swift"].map { name in
            try String(contentsOf: socialViewsDirectory().appendingPathComponent(name), encoding: .utf8)
        }
        #expect(sources.count == 2 && sources.allSatisfy { !$0.isEmpty }, "the scan read both files")
        for source in sources {
            for key in neverSentKeys {
                #expect(!source.contains(key), "\(key) is not offered on the privacy screen")
            }
            #expect(!source.contains("PrivacySettings("), "the screen does not build the six-field model")
        }
    }
}

/// `Packages/SocialFeature/Sources/SocialFeature/Views`, from this file's path.
private func socialViewsDirectory(file: StaticString = #filePath) -> URL {
    URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent()  // SocialFeatureTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // SocialFeature package
        .appendingPathComponent("Sources/SocialFeature/Views")
}
