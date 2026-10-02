import Testing
import Foundation
import Models
import CoreKit
import Networking
@testable import SocialFeature

// MARK: - CosmeticItem tolerant-decoding evolution tests

@Suite("CosmeticItem")
struct CosmeticItemTests {

    @Test("known item types decode correctly")
    func knownTypes() throws {
        let json = """
        {"itemId":"f1","name":"Gold Wave","itemType":"avatar_frame"}
        """.data(using: .utf8)!
        let item = try JSONDecoder().decode(CosmeticItem.self, from: json)
        #expect(item.itemType == .avatarFrame)
    }

    @Test("unknown item type decodes to .unknown — never crashes")
    func unknownTypeToleratedDecoding() throws {
        let json = """
        {"itemId":"x1","name":"Future Frame","itemType":"holographic_ring"}
        """.data(using: .utf8)!
        let item = try JSONDecoder().decode(CosmeticItem.self, from: json)
        if case .unknown(let raw) = item.itemType {
            #expect(raw == "holographic_ring")
        } else {
            Issue.record("Expected .unknown but got \(item.itemType)")
        }
    }

    @Test("profile_theme and reader_theme decode correctly")
    func themeTypes() throws {
        let profileThemeJSON = """
        {"itemId":"t1","name":"Midnight","itemType":"profile_theme"}
        """.data(using: .utf8)!
        let readerThemeJSON = """
        {"itemId":"t2","name":"Sepia","itemType":"reader_theme"}
        """.data(using: .utf8)!
        let profileTheme = try JSONDecoder().decode(CosmeticItem.self, from: profileThemeJSON)
        let readerTheme = try JSONDecoder().decode(CosmeticItem.self, from: readerThemeJSON)
        #expect(profileTheme.itemType == .profileTheme)
        #expect(readerTheme.itemType == .readerTheme)
    }
}

// MARK: - ProfileTier tolerant-decoding evolution tests

@Suite("ProfileTier")
struct ProfileTierTests {

    @Test("all known tiers decode")
    func knownTiers() throws {
        let cases: [(String, ProfileTier)] = [
            ("reader", .reader), ("analyst", .analyst),
            ("synthesizer", .synthesizer), ("polymath", .polymath), ("luminary", .luminary),
        ]
        for (raw, expected) in cases {
            let json = "\"\(raw)\"".data(using: .utf8)!
            let decoded = try JSONDecoder().decode(ProfileTier.self, from: json)
            #expect(decoded == expected, "Failed for raw value '\(raw)'")
        }
    }

    @Test("unknown tier decodes to .unknown — never crashes")
    func unknownTierTolerated() throws {
        let json = "\"transcendent\"".data(using: .utf8)!
        let tier = try JSONDecoder().decode(ProfileTier.self, from: json)
        if case .unknown(let raw) = tier {
            #expect(raw == "transcendent")
        } else {
            Issue.record("Expected .unknown but got \(tier)")
        }
    }

    @Test("unknown tier displayLabel falls back to 'Reader'")
    func unknownTierDisplayLabel() {
        let tier = ProfileTier.unknown("galactic")
        #expect(tier.displayLabel == "Reader")
    }

    @Test("case-insensitive decoding")
    func caseInsensitive() throws {
        let json = "\"ANALYST\"".data(using: .utf8)!
        let tier = try JSONDecoder().decode(ProfileTier.self, from: json)
        #expect(tier == .analyst)
    }
}

// MARK: - OwnProfile computed properties

@Suite("OwnProfile")
struct OwnProfileTests {

    @Test("initials from two-word display name")
    func initialsFromTwoWords() {
        let profile = OwnProfile(
            userId: "u1", displayName: "Alice Reader",
            avatarUrl: nil, avatarEmoji: nil
        )
        #expect(profile.initials == "AR")
    }

    @Test("initials from single-word display name")
    func initialsFromSingleWord() {
        let profile = OwnProfile(
            userId: "u2", displayName: "Alice",
            avatarUrl: nil, avatarEmoji: nil
        )
        #expect(profile.initials == "A")
    }

    @Test("initials fallback when displayName is nil")
    func initialsNilDisplayName() {
        let profile = OwnProfile(
            userId: "u3", displayName: nil,
            avatarUrl: nil, avatarEmoji: nil
        )
        #expect(profile.initials == "?")
    }

    @Test("OwnProfileResponse decodes envelope correctly")
    func profileResponseEnvelope() throws {
        let json = """
        {
          "profile": {
            "userId": "user-123", "displayName": "Alice",
            "avatarUrl": null, "avatarEmoji": "📚",
            "tier": "analyst", "tierProgress": 0.65,
            "currentStreak": 14, "longestStreak": 21,
            "booksFinished": 7, "flowPoints": 4200,
            "equippedFrame": null, "equippedTheme": null,
            "badgeCount": 5, "joinedAt": "2024-01-01T00:00:00Z"
          }
        }
        """.data(using: .utf8)!
        let response = try JSONDecoder().decode(OwnProfileResponse.self, from: json)
        #expect(response.profile.userId == "user-123")
        #expect(response.profile.displayName == "Alice")
        #expect(response.profile.avatarEmoji == "📚")
        // The tier and streak this body carries are not read: figures come
        // only from their own routes (DeployedShapeContractTests, target A).
    }

    /// Moved from the profile body to the route that owns the tier
    /// (`GET /book/me/tier`): an unknown tier name is preserved, never crashes.
    @Test("the tier route tolerates an unknown tier name")
    func tierRouteToleratesUnknownTier() throws {
        let json = #"{"currentTier":"transcendent","loopsCompleted":0,"tiers":[]}"#.data(using: .utf8)!
        let response = try JSONDecoder().decode(ProfileTierStatResponse.self, from: json)
        if case .unknown(let raw) = response.currentTier {
            #expect(raw == "transcendent")
        } else {
            Issue.record("Expected .unknown tier")
        }
    }
}

// MARK: - PublicProfile tests

@Suite("PublicProfile")
struct PublicProfileTests {

    @Test("PublicProfileResponse decodes envelope")
    func publicProfileResponseEnvelope() throws {
        let json = """
        {
          "profile": {
            "userId": "partner-001", "displayName": "Bob",
            "tier": "synthesizer", "currentStreak": 5,
            "booksFinished": 12, "badgeCount": 4
          }
        }
        """.data(using: .utf8)!
        let response = try JSONDecoder().decode(PublicProfileResponse.self, from: json)
        #expect(response.profile.userId == "partner-001")
        #expect(response.profile.tier == .synthesizer)
        #expect(response.profile.booksFinished == 12)
    }

    @Test("public profile with equipped cosmetics decodes tolerantly")
    func publicProfileWithCosmetics() throws {
        let json = """
        {
          "profile": {
            "userId": "partner-002", "displayName": "Carol",
            "tier": "luminary", "currentStreak": 100,
            "booksFinished": 40, "badgeCount": 30,
            "equippedFrame": {
              "itemId": "frame-stellar", "name": "Stellar",
              "itemType": "avatar_frame", "rarity": "legendary"
            },
            "equippedTheme": null
          }
        }
        """.data(using: .utf8)!
        let response = try JSONDecoder().decode(PublicProfileResponse.self, from: json)
        #expect(response.profile.equippedFrame?.itemId == "frame-stellar")
        #expect(response.profile.equippedFrame?.itemType == .avatarFrame)
        #expect(response.profile.equippedTheme == nil)
    }
}

// MARK: - FakeSocialRepository tests (profile methods)

@Suite("FakeSocialRepository")
struct FakeSocialRepositoryTests {

    @Test("getMyProfile returns seeded profile")
    func getMyProfileReturnsSeeded() async throws {
        let repo = FakeSocialRepository(profile: .preview)
        let profile = try await repo.getMyProfile()
        #expect(profile.userId == OwnProfile.preview.userId)
    }

    @Test("updateDisplayName mutates the display name and echoes it")
    func updateDisplayNameMutatesDisplayName() async throws {
        let repo = FakeSocialRepository(profile: .preview)
        let update = try await repo.updateDisplayName("New Name")
        #expect(update.profile.displayName == "New Name")
        #expect(update.storedDisplayName == "New Name")
        let refetched = try await repo.getMyProfile()
        #expect(refetched.displayName == "New Name")
    }

    @Test("recordedDisplayNameSaves tracks every call to updateDisplayName")
    func recordedDisplayNameSavesTracked() async throws {
        let repo = FakeSocialRepository(profile: .preview)
        _ = try await repo.updateDisplayName("A")
        _ = try await repo.updateDisplayName("B")
        let recorded = await repo.recordedDisplayNameSaves
        #expect(recorded == ["A", "B"])
    }

    @Test("forced error propagates from profile methods")
    func forcedErrorPropagatesProfileMethods() async {
        let repo = FakeSocialRepository(error: .offline)
        var caughtCount = 0
        do { _ = try await repo.getMyProfile() } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        do { _ = try await repo.getMyBadgeAwards() } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        do { _ = try await repo.updateDisplayName("Any") } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        do { _ = try await repo.getPublicProfile(userId: "any") } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        #expect(caughtCount == 4)
    }

    @Test("forced error propagates from the profile figure lanes")
    func forcedErrorPropagatesFigureLanes() async {
        let repo = FakeSocialRepository(error: .offline)
        var caughtCount = 0
        do { _ = try await repo.getMyCurrentStreak() } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        do { _ = try await repo.getMyBooksCompleted() } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        do { _ = try await repo.getMyFlowPointsBalance() } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        do { _ = try await repo.getMyTier() } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        #expect(caughtCount == 4)
    }

    @Test("forced error propagates from pairs methods")
    func forcedErrorPropagatesPairMethods() async {
        let repo = FakeSocialRepository(error: .offline)
        var caughtCount = 0
        do { _ = try await repo.getPairs() } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        do { _ = try await repo.createInvite(consent: PairingConsent()) } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        do { _ = try await repo.acceptInvite(code: "X", consent: PairingConsent()) } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        // `getPair` survives only as the protocol extension derived from
        // `getPairs` (CL-065 `pair.get`): it propagates the list read's error.
        do { _ = try await repo.getPair(partnerId: "any") } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        do { try await repo.deletePair(partnerId: "any") } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        do { try await repo.nudgePartner(partnerId: "any") } catch let e as AppError { #expect(e.code == "offline"); caughtCount += 1 } catch { Issue.record("unexpected: \(error)") }
        #expect(caughtCount == 6)
    }

    @Test("getPublicProfile returns seeded partner profile")
    func getPublicProfileReturnsSeeded() async throws {
        let partner = PublicProfile.preview(userId: "partner-abc")
        let repo = FakeSocialRepository(publicProfiles: ["partner-abc": partner])
        let fetched = try await repo.getPublicProfile(userId: "partner-abc")
        #expect(fetched.userId == "partner-abc")
    }

    @Test("getPublicProfile returns default preview for unknown userId")
    func getPublicProfileDefaultPreview() async throws {
        let repo = FakeSocialRepository()
        let fetched = try await repo.getPublicProfile(userId: "unknown-user")
        #expect(!fetched.userId.isEmpty)
    }

    @Test("getPairs returns seeded pairs")
    func getPairsReturnsSeeded() async throws {
        let repo = FakeSocialRepository(pairs: [.previewActive, .previewPending])
        let fetched = try await repo.getPairs()
        #expect(fetched.count == 2)
        #expect(fetched[0].status == .active)
        #expect(fetched[1].status == .pending)
    }

    @Test("acceptInvite adds the accepted pair to the list")
    func acceptInviteAddsPair() async throws {
        let repo = FakeSocialRepository()
        let outcome = try await repo.acceptInvite(code: "TEST-CODE", consent: PairingConsent())
        let pair = try #require(outcome.partner)
        #expect(pair.partnerId == "accepted-TEST-CODE")
        let pairs = try await repo.getPairs()
        #expect(pairs.contains { $0.partnerId == "accepted-TEST-CODE" })
    }

    @Test("deletePair removes the pair and records the delete")
    func deletePairRemovesPair() async throws {
        let repo = FakeSocialRepository(pairs: [.previewActive])
        try await repo.deletePair(partnerId: ReadingPair.previewActive.partnerId)
        let remaining = try await repo.getPairs()
        #expect(remaining.isEmpty)
        let recorded = await repo.recordedDeletes
        #expect(recorded.contains(ReadingPair.previewActive.partnerId))
    }

    @Test("nudgePartner records the nudge")
    func nudgePartnerRecordsNudge() async throws {
        let repo = FakeSocialRepository()
        try await repo.nudgePartner(partnerId: "user-bob")
        let recorded = await repo.recordedNudges
        #expect(recorded.contains("user-bob"))
    }
}

// MARK: - Social endpoint tests

@Suite("SocialEndpoints")
struct SocialEndpointsTests {

    @Test("getMyProfile builds correct path")
    func getMyProfilePath() {
        let endpoint = Endpoints.getMyProfile()
        #expect(endpoint.path == "/book/me/profile")
        #expect(endpoint.method == .get)
        #expect(endpoint.requiresAuth)
    }

    @Test("getPublicProfile builds correct path with userId")
    func getPublicProfilePath() {
        let endpoint = Endpoints.getPublicProfile(userId: "abc123")
        #expect(endpoint.path == "/book/users/abc123/profile")
        #expect(endpoint.requiresAuth)
    }

    @Test("updateSettings builds PATCH with body")
    func updateSettingsEndpoint() throws {
        struct Body: Encodable { let displayName: String }
        let endpoint = try Endpoints.updateSettings(Body(displayName: "Alice"))
        #expect(endpoint.method == .patch)
        #expect(endpoint.path == "/book/me/settings")
        #expect(endpoint.httpBody != nil)
        #expect(endpoint.requiresAuth)
    }

    /// CL-005 iOS half: the display name has its own producer, in
    /// `Endpoint+Profile.swift` (registry id `own-profile.patch`).
    @Test("patchMyProfile builds PATCH /book/me/profile with the body as given")
    func patchMyProfileEndpoint() throws {
        let endpoint = try Endpoints.patchMyProfile(ProfileDisplayNamePatchBody(displayName: "Alice"))
        #expect(endpoint.method == .patch)
        #expect(endpoint.path == "/book/me/profile")
        #expect(endpoint.requiresAuth)
        let body = try #require(endpoint.httpBody)
        let object = try JSONSerialization.jsonObject(with: body) as? NSDictionary
        #expect(object == ["profile": ["displayName": "Alice"]] as NSDictionary)
    }

    @Test("getPairs builds GET /book/me/pairs")
    func getPairsEndpoint() {
        let endpoint = Endpoints.getPairs()
        #expect(endpoint.path == "/book/me/pairs")
        #expect(endpoint.method == .get)
        #expect(endpoint.requiresAuth)
    }

    @Test("createPairInvite builds POST /book/me/pairs/invite")
    func createPairInviteEndpoint() throws {
        let endpoint = try Endpoints.createPairInvite()
        #expect(endpoint.path == "/book/me/pairs/invite")
        #expect(endpoint.method == .post)
        #expect(endpoint.requiresAuth)
    }

    @Test("acceptPairInvite builds POST with code in path")
    func acceptPairInviteEndpoint() throws {
        let endpoint = try Endpoints.acceptPairInvite(code: "ABCD-1234")
        #expect(endpoint.path == "/book/me/pairs/accept/ABCD-1234")
        #expect(endpoint.method == .post)
    }

    @Test("getPair builds GET with partnerId in path")
    func getPairEndpoint() {
        let endpoint = Endpoints.getPair(partnerId: "user-bob")
        #expect(endpoint.path == "/book/me/pairs/user-bob")
        #expect(endpoint.method == .get)
        #expect(endpoint.requiresAuth)
    }

    @Test("deletePair builds DELETE with partnerId in path")
    func deletePairEndpoint() {
        let endpoint = Endpoints.deletePair(partnerId: "user-bob")
        #expect(endpoint.path == "/book/me/pairs/user-bob")
        #expect(endpoint.method == .delete)
        #expect(endpoint.requiresAuth)
    }

    @Test("nudgePartner builds POST /pairs/{id}/nudge")
    func nudgePartnerEndpoint() throws {
        let endpoint = try Endpoints.nudgePartner(partnerId: "user-bob")
        #expect(endpoint.path == "/book/me/pairs/user-bob/nudge")
        #expect(endpoint.method == .post)
    }

    // MARK: - Reflection endpoints

    @Test("getReflections builds correct GET path")
    func getReflectionsEndpoint() {
        let endpoint = Endpoints.getReflections(bookId: "atomic-habits", chapterN: 3)
        #expect(endpoint.path == "/book/me/reflections/atomic-habits/3")
        #expect(endpoint.method == .get)
        #expect(endpoint.requiresAuth)
    }

    @Test("postReflection builds POST with exampleId and reflectionText body")
    func postReflectionEndpoint() throws {
        let endpoint = try Endpoints.postReflection(
            bookId: "deep-work", chapterN: 7, exampleId: "ex-1", text: "My thoughts on deep focus"
        )
        #expect(endpoint.path == "/book/me/reflections/deep-work/7")
        #expect(endpoint.method == .post)
        #expect(endpoint.httpBody != nil)
        #expect(endpoint.requiresAuth)
    }

    @Test("requestReflectionFeedback builds POST to /feedback")
    func requestReflectionFeedbackEndpoint() throws {
        let endpoint = try Endpoints.requestReflectionFeedback(
            bookId: "atomic-habits", chapterN: 3, exampleId: "ex-cue-2",
            reflectionText: "I stack the cue onto brushing my teeth."
        )
        #expect(endpoint.path == "/book/me/reflections/atomic-habits/3/feedback")
        #expect(endpoint.method == .post)
        #expect(endpoint.httpBody != nil)
    }
}

// MARK: - OD-11: gifts and referrals are gone (W1 invariant 16)

/// OD-11 removed in-app gift redemption and gift sending, and cut referrals.
/// The five Networking factories stay (each is the inventory producer for an
/// operation the backend registry still lists, so deleting them before the
/// registry cuts the operation would break `contract:native:generate`), which
/// is exactly why "nothing calls them" needs a scan rather than a compiler.
@Suite("W1 gift and referral removal")
struct GiftAndReferralRemovalTests {
    private static let packages = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// Where the factories are declared, and the one file that names the routes
    /// only to sanitise them in request telemetry (it sends nothing).
    private static let declarationFiles: Set<String> = [
        "Networking/Sources/Networking/Endpoint.swift",
        "Networking/Sources/Networking/Endpoint+Referrals.swift",
        "CoreKit/Sources/CoreKit/Observability/APIRouteSanitizer.swift",
    ]

    @Test("no production source calls a gift or referral route")
    func noProductionCallerOfAnyGiftOrReferralRoute() throws {
        let call = #"\b(getGift|claimGift|createGift|getReferralProfile|applyReferralCode)\s*\("#
        let route = #"/book/me/(gifts|referrals)\b"#
        var scanned = 0
        var offenders: [String] = []
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.packages.path)
        for name in names.sorted() {
            let sources = Self.packages.appendingPathComponent(name).appendingPathComponent("Sources")
            guard let walker = FileManager.default.enumerator(atPath: sources.path) else { continue }
            for case let relative as String in walker where relative.hasSuffix(".swift") {
                let file = "\(name)/Sources/\(relative)"
                let text = try String(contentsOfFile: sources.appendingPathComponent(relative).path, encoding: .utf8)
                scanned += 1
                let declares = Self.declarationFiles.contains(file)
                for (index, line) in text.components(separatedBy: "\n").enumerated() {
                    let code = line.trimmingCharacters(in: .whitespaces)
                    if code.hasPrefix("//") { continue }
                    let isDeclaration = declares && code.contains("static func")
                    if code.range(of: call, options: .regularExpression) != nil, !isDeclaration {
                        offenders.append("\(file):\(index + 1): \(code)")
                    }
                    if code.range(of: route, options: .regularExpression) != nil, !declares {
                        offenders.append("\(file):\(index + 1): \(code)")
                    }
                }
            }
        }
        #expect(scanned >= 300, "the scan reached only \(scanned) source files")
        #expect(offenders.isEmpty, "gift or referral route callers: \(offenders)")
    }

    @Test("the Profile tab offers no gift or referral action")
    func profileOffersNoGiftOrReferralAction() throws {
        let profile = Self.packages
            .appendingPathComponent("SocialFeature/Sources/SocialFeature/Views/ProfileView.swift")
        let source = try String(contentsOf: profile, encoding: .utf8)
        #expect(source.contains("readingPartnersRow"), "anchor moved: the scan would prove nothing")
        for banned in [
            "Gift Pro to a Friend", "Redeem Gift Code", "Invite Friends",
            "GiftClaimView", "GiftSendView", "ReferralView", "pendingReferralCode",
        ] {
            #expect(!source.contains(banned), "ProfileView offers \(banned) again")
        }
    }
}
