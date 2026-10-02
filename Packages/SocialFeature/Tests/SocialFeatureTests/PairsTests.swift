import Testing
import Foundation
import Models
import CoreKit
import Networking
@testable import SocialFeature

// MARK: - PairStatus RF2 evolution tests

@Suite("PairStatus")
struct PairStatusTests {

    @Test("all known statuses decode")
    func knownStatuses() throws {
        let cases: [(String, PairStatus)] = [
            ("active", .active), ("pending", .pending), ("expired", .expired),
        ]
        for (raw, expected) in cases {
            let json = "\"\(raw)\"".data(using: .utf8)!
            let decoded = try JSONDecoder().decode(PairStatus.self, from: json)
            #expect(decoded == expected)
        }
    }

    @Test("unknown status decodes to .unknown — never crashes")
    func unknownStatusTolerated() throws {
        let json = "\"vip_only\"".data(using: .utf8)!
        let status = try JSONDecoder().decode(PairStatus.self, from: json)
        if case .unknown(let raw) = status {
            #expect(raw == "vip_only")
        } else {
            Issue.record("Expected .unknown but got \(status)")
        }
    }

    @Test("unknown status has non-empty displayLabel — no crash in views")
    func unknownDisplayLabel() {
        let status = PairStatus.unknown("galactic_pair")
        #expect(!status.displayLabel.isEmpty)
    }

    @Test("known status displayLabels are human-readable")
    func knownDisplayLabels() {
        #expect(!PairStatus.active.displayLabel.isEmpty)
        #expect(!PairStatus.pending.displayLabel.isEmpty)
        #expect(!PairStatus.expired.displayLabel.isEmpty)
    }
}

// MARK: - ReadingPair decoding tests

@Suite("ReadingPair")
struct ReadingPairTests {

    @Test("active pair decodes correctly from full JSON")
    func activePairFullDecoding() throws {
        let json = """
        {
          "partnerId": "user-alice",
          "partnerDisplayName": "Alice",
          "partnerAvatarUrl": null,
          "partnerAvatarEmoji": "📚",
          "partnerCurrentStreak": 14,
          "partnerBooksInProgress": 3,
          "partnerLastActiveDate": "2026-09-25",
          "status": "active",
          "pairedAt": "2024-03-01T00:00:00Z"
        }
        """.data(using: .utf8)!
        let pair = try JSONDecoder().decode(ReadingPair.self, from: json)
        #expect(pair.partnerId == "user-alice")
        #expect(pair.partnerDisplayName == "Alice")
        #expect(pair.partnerCurrentStreak == 14)
        #expect(pair.partnerBooksInProgress == 3)
        #expect(pair.partnerLastActiveDate == "2026-09-25")
        #expect(pair.status == .active)
        #expect(pair.pairedAt != nil)
    }

    @Test("pair with unknown status decodes tolerantly")
    func pairUnknownStatusTolerated() throws {
        let json = """
        {
          "partnerId": "user-bob",
          "partnerCurrentStreak": 0,
          "status": "suspended"
        }
        """.data(using: .utf8)!
        let pair = try JSONDecoder().decode(ReadingPair.self, from: json)
        if case .unknown(let raw) = pair.status {
            #expect(raw == "suspended")
        } else {
            Issue.record("Expected .unknown status")
        }
    }

    /// No route sends a partner tier or books-finished count; a row carrying
    /// them still decodes, and they are not modelled (CR1-thin-feature-correctness-10).
    @Test("pair carrying tier and books-finished keys decodes and ignores them")
    func pairTierAndBooksFinishedKeysIgnored() throws {
        let json = """
        {
          "partnerId": "user-carol",
          "partnerTier": "future_tier",
          "partnerBooksFinished": 9,
          "status": "active"
        }
        """.data(using: .utf8)!
        let pair = try JSONDecoder().decode(ReadingPair.self, from: json)
        #expect(pair.partnerId == "user-carol")
        let fields = Mirror(reflecting: pair).children.compactMap(\.label)
        #expect(!fields.contains("partnerTier"))
        #expect(!fields.contains("partnerBooksFinished"))
        // Figures the row did not carry are unknown, not 0.
        #expect(pair.partnerCurrentStreak == nil)
        #expect(pair.partnerBooksInProgress == nil)
    }

    @Test("pair initials from two-word display name")
    func pairInitialsTwoWords() {
        let pair = ReadingPair(
            partnerId: "u1", partnerDisplayName: "Bob Smith",
            partnerAvatarUrl: nil, partnerAvatarEmoji: nil,
            partnerCurrentStreak: 0,
            status: .active, pairedAt: nil
        )
        #expect(pair.initials == "BS")
    }

    @Test("pair initials from single-word display name")
    func pairInitialsSingleWord() {
        let pair = ReadingPair(
            partnerId: "u2", partnerDisplayName: "Alice",
            partnerAvatarUrl: nil, partnerAvatarEmoji: nil,
            partnerCurrentStreak: 0,
            status: .active, pairedAt: nil
        )
        #expect(pair.initials == "A")
    }

    @Test("pair initials fallback when nil displayName")
    func pairInitialsNil() {
        let pair = ReadingPair(
            partnerId: "u3", partnerDisplayName: nil,
            partnerAvatarUrl: nil, partnerAvatarEmoji: nil,
            partnerCurrentStreak: 0,
            status: .active, pairedAt: nil
        )
        #expect(pair.initials == "?")
    }

    @Test("PairsListResponse decodes envelope with multiple pairs")
    func pairsListResponseEnvelope() throws {
        let json = """
        {
          "pairs": [
            { "partnerId": "p1", "partnerCurrentStreak": 0, "status": "active" },
            { "partnerId": "p2", "partnerCurrentStreak": 5, "status": "pending" }
          ]
        }
        """.data(using: .utf8)!
        let response = try JSONDecoder().decode(PairsListResponse.self, from: json)
        #expect(response.pairs.count == 2)
        #expect(response.pairs[0].status == .active)
        #expect(response.pairs[1].status == .pending)
    }

    @Test("PairInvite decodes the deployed keys with and without expiresAt")
    func pairInviteDecoding() throws {
        let withExpiry = """
        { "inviteCode": "ABCD2345", "inviteUrl": "https://app.chapterflow.ca/pair/ABCD2345",
          "expiresAt": "2024-12-31T23:59:59Z" }
        """.data(using: .utf8)!
        let withoutExpiry = """
        { "inviteCode": "WXYZ5678", "inviteUrl": "https://app.chapterflow.ca/pair/WXYZ5678" }
        """.data(using: .utf8)!
        let invite1 = try JSONDecoder().decode(PairInvite.self, from: withExpiry)
        let invite2 = try JSONDecoder().decode(PairInvite.self, from: withoutExpiry)
        #expect(invite1.inviteCode == "ABCD2345")
        #expect(invite1.expiresAt != nil)
        #expect(invite2.inviteCode == "WXYZ5678")
        #expect(invite2.expiresAt == nil)
    }
}

// MARK: - PairsModel tests

@Suite("PairsModel")
@MainActor
struct PairsModelTests {

    @Test("load populates pairs on success")
    func loadPopulatesPairs() async {
        let repo = FakeSocialRepository(pairs: [.previewActive, .previewPending])
        let model = PairsModel(repository: repo)
        await model.load()
        #expect(model.pairs.count == 2)
        #expect(model.activePairs.count == 1)
        #expect(model.pendingPairs.count == 1)
        #expect(model.expiredPairs.isEmpty)
    }

    @Test("load sets error phase on failure")
    func loadSetsErrorPhase() async {
        let repo = FakeSocialRepository(error: .offline)
        let model = PairsModel(repository: repo)
        await model.load()
        if case .error = model.phase { /* pass */ } else {
            Issue.record("Expected .error phase but got \(model.phase)")
        }
    }

    @Test("acceptInvite with valid code adds pair")
    func acceptInviteAddsNewPair() async throws {
        let repo = FakeSocialRepository()
        let model = PairsModel(repository: repo)
        let pair = try await model.acceptConsented(code: "ABCD-1234")
        #expect(pair.partnerId == "accepted-ABCD-1234")
    }

    @Test("acceptInvite with empty code throws .invalidInput")
    func acceptInviteEmptyCodeThrows() async {
        let repo = FakeSocialRepository()
        let model = PairsModel(repository: repo)
        do {
            _ = try await model.acceptConsented(code: "   ")
            Issue.record("Expected throw but returned normally")
        } catch let e as AppError {
            if case .invalidInput = e { /* expected */ } else { Issue.record("Expected .invalidInput, got \(e)") }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("nudge records in fake and sets lastNudgedPartnerId")
    func nudgeRecordsAndSetsLastNudged() async {
        let repo = FakeSocialRepository(pairs: [.previewActive])
        let model = PairsModel(repository: repo)
        await model.load()
        await model.nudge(partnerId: ReadingPair.previewActive.partnerId)
        #expect(model.lastNudgedPartnerId == ReadingPair.previewActive.partnerId)
        let recorded = await repo.recordedNudges
        #expect(recorded.contains(ReadingPair.previewActive.partnerId))
    }

    @Test("unpair removes partner from the list")
    func unpairRemovesPartner() async {
        let repo = FakeSocialRepository(pairs: [.previewActive, .previewExpired])
        let model = PairsModel(repository: repo)
        await model.load()
        #expect(model.pairs.count == 2)
        await model.unpair(partnerId: ReadingPair.previewActive.partnerId)
        #expect(model.pairs.count == 1)
        #expect(model.operationError == nil)
    }

    @Test("nudge failure sets operationError")
    func nudgeFailureSetsError() async {
        let repo = FakeSocialRepository(error: .offline)
        let model = PairsModel(repository: repo)
        await model.nudge(partnerId: "any-partner")
        #expect(model.operationError != nil)
    }

    @Test("expiredPairs filtered correctly")
    func expiredPairsFiltered() async {
        let repo = FakeSocialRepository(pairs: [.previewActive, .previewPending, .previewExpired])
        let model = PairsModel(repository: repo)
        await model.load()
        #expect(model.activePairs.count == 1)
        #expect(model.pendingPairs.count == 1)
        #expect(model.expiredPairs.count == 1)
    }
}

// MARK: - Deep-link pair accept tests

@Suite("DeepLinkPair")
struct DeepLinkPairTests {

    @Test("pairAccept deep link extracted from chapterflow:// URL")
    func pairAcceptDeepLinkParsed() {
        let url = URL(string: "chapterflow://pair/accept/ABCD-1234")!
        let deepLink = DeepLink(url: url)
        if case .pairAccept(let code) = deepLink {
            #expect(code == "ABCD-1234")
        } else {
            Issue.record("Expected .pairAccept deep link for \(url)")
        }
    }

    @Test("non-pair chapterflow URL does not produce pairAccept")
    func nonPairURLIgnored() {
        let url = URL(string: "chapterflow://library/book-123")!
        let deepLink = DeepLink(url: url)
        if case .pairAccept = deepLink {
            Issue.record("Should not parse \(url) as pairAccept")
        }
    }
}

// MARK: - Deployed pairs contract (W1-SOCIAL-CONTRACT, invariants 5, 7-11, 26)

/// Fixtures copied from the deployed route source (`~/cf-wt/backend-ref` @ `ef6f6a7ee`).
enum DeployedPairFixtures {
    /// `POST /book/me/pairs/invite` 200, `me/pairs/invite/route.ts:23-27`.
    static let invite = #"{"inviteCode":"ABCD2345","inviteUrl":"https://app.chapterflow.ca/pair/ABCD2345","expiresAt":"2026-10-03T10:00:00.000Z"}"#

    /// `POST /book/me/pairs/accept/{code}` 200, `me/pairs/accept/[code]/route.ts:24`,
    /// row from `_lib/pair-repo.ts:135-142, 212`: the INVITER's item, so its
    /// `partnerId` is the accepting reader.
    static let acceptRow = #"{"pair":{"userId":"u-inviter","partnerId":"u-accepter","pairedAt":"2026-09-26T10:00:00.000Z","status":"active","createdAt":"2026-09-26T10:00:00.000Z","updatedAt":"2026-09-26T10:00:00.000Z"},"accepted":true}"#

    /// `GET /book/me/pairs` 200 for the accepter, `me/pairs/route.ts:10-21`, the
    /// stored item plus the partner summary (`_lib/pair-repo.ts:238-245`, built
    /// at `:314-363`).
    static let pairsForAccepter = #"{"pair":{"PK":"BOOKUSER#u-accepter","SK":"PAIR#ACTIVE","entity":"BOOK_USER_PAIR","userId":"u-accepter","partnerId":"u-inviter","pairedAt":"2026-09-26T10:00:00.000Z","status":"active","createdAt":"2026-09-26T10:00:00.000Z","updatedAt":"2026-09-26T10:00:00.000Z"},"partner":{"displayName":"Ada","currentStreak":4,"booksInProgress":2,"lastActiveDate":"2026-09-25"}}"#

    /// The same route when it names the caller's own account as partner (a
    /// stale or inverted row): never adopted.
    static let pairsNamingTheAccepter = #"{"pair":{"userId":"u-inviter","partnerId":"u-accepter","pairedAt":"2026-09-26T10:00:00.000Z","status":"active"},"partner":{"displayName":"Me","currentStreak":1,"booksInProgress":0,"lastActiveDate":null}}"#

    /// `GET /book/me/pairs` with no active pair (`me/pairs/route.ts`).
    static let noPair = #"{"pair":null,"partner":null}"#

    /// `GET /book/me/blocks` naming the inviter.
    static let blocksInviter = #"{"blockedUsers":[{"userId":"u-inviter"}]}"#

    static func namespace() -> String {
        let digest = UUID().uuidString.lowercased().filter { $0.isHexDigit }
        let padded = (digest + String(repeating: "c", count: 64)).prefix(64)
        return "account-v1-\(padded)"
    }

    static func client(_ routes: [String: MockAPIClient.Stub]) async -> MockAPIClient {
        let client = MockAPIClient()
        for (path, stub) in routes { await client.setStub(stub, for: path) }
        return client
    }

    static func body(_ json: String) -> MockAPIClient.Stub { .success(Data(json.utf8)) }

    static func accepterRepository(_ client: MockAPIClient) throws -> LiveSocialRepository {
        try LiveSocialRepository(client: client, storageNamespace: namespace(), accountID: "u-accepter")
    }

    static func requests(_ client: MockAPIClient) async -> [String] {
        await client.recordedEndpoints.map { "\($0.method.rawValue.uppercased()) \($0.path)" }
    }
}

@Suite("W1 deployed pairs contract")
@MainActor
struct DeployedPairsContractTests {
    typealias Fixture = DeployedPairFixtures

    // H [CR1-thin-feature-correctness-03, CR1-contract-decode-exhaustive-03]
    @Test("the deployed invite body decodes; the code and the shared URL are the server's")
    func pairInviteDecodesDeployedInviteBody() async throws {
        let decoded = try JSONDecoder().decode(PairInviteResponse.self, from: Data(Fixture.invite.utf8))
        #expect(decoded.invite.inviteCode == "ABCD2345")
        #expect(decoded.invite.inviteUrl == "https://app.chapterflow.ca/pair/ABCD2345")
        #expect(decoded.invite.expiresAt == "2026-10-03T10:00:00.000Z")

        let client = await Fixture.client(["/book/me/pairs/invite": Fixture.body(Fixture.invite)])
        let repo = try Fixture.accepterRepository(client)
        let invite = try await repo.createInvite(consent: PairingConsent())
        #expect(invite.inviteCode == "ABCD2345")
        // Shared exactly as sent: no client-built URL.
        let shared = try #require(InvitePairView.shareURL(for: invite))
        #expect(shared.absoluteString == "https://app.chapterflow.ca/pair/ABCD2345")
        #expect(await Fixture.requests(client) == ["POST /book/me/pairs/invite"])
    }

    // P [CR1-thin-feature-correctness-10]
    @Test("the deployed pairs list decodes the partner summary and invents no tier or books finished")
    func pairsListDecodesDeployedPartnerSummary() throws {
        let response = try JSONDecoder().decode(PairsListResponse.self, from: Data(Fixture.pairsForAccepter.utf8))
        let pair = try #require(response.pairs.first)
        #expect(response.pairs.count == 1)
        #expect(pair.partnerId == "u-inviter")
        #expect(pair.partnerDisplayName == "Ada")
        #expect(pair.partnerCurrentStreak == 4)
        #expect(pair.partnerBooksInProgress == 2)
        #expect(pair.partnerLastActiveDate == "2026-09-25")
        #expect(pair.status == .active)
        let fields = Mirror(reflecting: pair).children.compactMap(\.label)
        #expect(!fields.contains("partnerTier"), "an invented partner tier is modelled")
        #expect(!fields.contains("partnerBooksFinished"), "an invented books-finished count is modelled")

        // The partner card draws exactly the three server figures.
        let tiles = PairDetailView.partnerTiles(for: pair).map(\.statedContent)
        #expect(tiles.count == 3)
        #expect(tiles[0].value == "4")
        #expect(tiles[1].value == "2")
        #expect(tiles[2].value == PairDetailView.lastActiveText("2026-09-25"))
        #expect(tiles[2].value != "2026-09-25", "the day key was not read as a day")
        #expect(PairsView.streakText(for: pair) == "4")

        // No summary: every figure is unknown, never 0.
        let bare = try JSONDecoder().decode(
            PairsListResponse.self,
            from: Data(#"{"pair":{"partnerId":"u-inviter","status":"active"},"partner":null}"#.utf8)
        )
        let unknown = try #require(bare.pairs.first)
        #expect(unknown.partnerCurrentStreak == nil)
        #expect(PairDetailView.partnerTiles(for: unknown).allSatisfy { !$0.statedContent.isKnown })
        #expect(PairsView.streakText(for: unknown) == "—")
    }

    // I [CR1-thin-feature-correctness-02, CR1-contract-decode-exhaustive-04]
    @Test("accept adopts the partner from a fresh pairs read, never the accept row")
    func acceptAdoptsPartnerFromPairsListNotAcceptRow() async throws {
        let client = await Fixture.client([
            "/book/me/pairs/accept/ABCD2345": Fixture.body(Fixture.acceptRow),
            "/book/me/pairs": Fixture.body(Fixture.pairsForAccepter),
        ])
        let repo = try Fixture.accepterRepository(client)
        let outcome = try await repo.acceptInvite(code: "ABCD2345", consent: PairingConsent())
        let partner = try #require(outcome.partner, "the accept named no partner")
        #expect(partner.partnerId == "u-inviter")
        #expect(partner.partnerDisplayName == "Ada")
        #expect(await Fixture.requests(client) == ["POST /book/me/pairs/accept/ABCD2345", "GET /book/me/pairs"])

        let model = PairsModel(repository: try Fixture.accepterRepository(await Fixture.client([
            "/book/me/pairs/accept/ABCD2345": Fixture.body(Fixture.acceptRow),
            "/book/me/pairs": Fixture.body(Fixture.pairsForAccepter),
        ])))
        let adopted = try await model.acceptConsented(code: "ABCD2345")
        #expect(adopted.partnerId == "u-inviter")
        #expect(model.acceptedPair?.partnerId == "u-inviter")
        #expect(model.pairs.map(\.partnerId) == ["u-inviter"])
    }

    // J [CR1-contract-decode-exhaustive-04, CR1-thin-feature-correctness-02]
    @Test("accept never adopts a pair whose partner is the session account")
    func acceptNeverAdoptsAPairWhosePartnerIsTheSessionAccount() async throws {
        let client = await Fixture.client([
            "/book/me/pairs/accept/ABCD2345": Fixture.body(Fixture.acceptRow),
            "/book/me/pairs": Fixture.body(Fixture.pairsNamingTheAccepter),
        ])
        let repo = try Fixture.accepterRepository(client)
        #expect(try await repo.getPairs().isEmpty, "the list returned the reader as their own partner")
        #expect(try await repo.acceptInvite(code: "ABCD2345", consent: PairingConsent()) == .partnerUnknown)

        // The model's own guard, over a repository that does not filter.
        let fake = FakeSocialRepository(pairs: [], accountID: "accepted-SELF")
        let model = PairsModel(repository: fake)
        let outcome = try await model.acceptInvite(code: "SELF", consent: PairingConsent())
        #expect(outcome == .partnerUnknown)
        #expect(model.acceptedPair == nil)
        #expect(model.acceptedWithUnknownPartner)
        #expect(model.pairs.isEmpty)
        await model.load()
        #expect(model.pairs.isEmpty, "load() stored a pair naming the reader")
        // Never nudged, blocked or reported.
        await model.nudge(partnerId: "accepted-SELF")
        #expect(await fake.recordedNudges.isEmpty)
        #expect(await model.block(partnerId: "accepted-SELF") == false)
        #expect(await model.report(partnerId: "accepted-SELF", reason: .spam, details: "") == false)
        #expect(await fake.attemptedSafetyWrites.isEmpty)
    }

    // J [CR1-contract-decode-exhaustive-04]
    @Test("the post-accept block check runs on the inviter, not the accepter")
    func acceptBlockCheckUsesTheInviterNotTheAccepter() async throws {
        let client = await Fixture.client([
            "/book/me/pairs/accept/ABCD2345": Fixture.body(Fixture.acceptRow),
            "/book/me/pairs": Fixture.body(Fixture.pairsForAccepter),
            "/book/me/blocks": Fixture.body(Fixture.blocksInviter),
        ])
        let repo = try Fixture.accepterRepository(client)
        _ = try await repo.refreshBlockedUsers()
        let model = PairsModel(repository: repo)
        do {
            _ = try await model.acceptConsented(code: "ABCD2345")
            Issue.record("an invite from a blocked inviter was adopted")
        } catch let error as AppError {
            #expect((error.errorDescription ?? "").lowercased().contains("blocked"))
        }
        #expect(!model.pairs.contains { $0.partnerId == "u-inviter" })
        #expect(model.acceptedPair == nil)
    }

    // Invariant 10
    @Test("a failed re-read after a 200 accept says accepted and names nobody")
    func acceptReReadFailureSaysAcceptedAndNamesNoPartner() async throws {
        let client = await Fixture.client([
            "/book/me/pairs/accept/ABCD2345": Fixture.body(Fixture.acceptRow),
            "/book/me/pairs": .failure(.offline),
        ])
        let model = PairsModel(repository: try Fixture.accepterRepository(client))
        let outcome = try await model.acceptInvite(code: "ABCD2345", consent: PairingConsent())
        #expect(outcome == .partnerUnknown)
        #expect(model.acceptedPair == nil)
        #expect(model.acceptedWithUnknownPartner, "the screen did not say the invite was accepted")
        #expect(AcceptInviteView.hasAcceptToConfirm(model), "no confirmation is shown for the accepted invite")
        #expect(model.operationError == nil, "the accept was reported as failed")
        #expect(model.pairs.isEmpty)
        model.dismissAcceptedPair()
        #expect(!model.acceptedWithUnknownPartner)
        #expect(!AcceptInviteView.hasAcceptToConfirm(model))
    }

    // Q (Pairs half) [CR1-thin-feature-correctness-14]
    @Test("a failed refresh keeps the loaded pairs and shows a notice")
    func pairsRefreshFailureKeepsLoadedPairs() async throws {
        let client = await Fixture.client(["/book/me/pairs": Fixture.body(Fixture.pairsForAccepter)])
        let model = PairsModel(repository: try Fixture.accepterRepository(client))
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.pairs.map(\.partnerId) == ["u-inviter"])
        #expect(model.loadNotice == nil)

        await client.setStub(.failure(.offline), for: "/book/me/pairs")
        await model.load()
        #expect(model.phase == .loaded, "a refresh failure replaced the loaded list")
        #expect(model.pairs.map(\.partnerId) == ["u-inviter"])
        #expect(model.loadNotice != nil)

        await client.setStub(Fixture.body(Fixture.pairsForAccepter), for: "/book/me/pairs")
        await model.load()
        #expect(model.loadNotice == nil)

        // A first load that fails with nothing loaded is still the full error.
        let failing = PairsModel(repository: try Fixture.accepterRepository(await Fixture.client([
            "/book/me/pairs": .failure(.offline),
        ])))
        await failing.load()
        if case .error = failing.phase {} else { Issue.record("expected .error, got \(failing.phase)") }
    }

    // X [CL-065 pair.get client half, invariant 26]
    @Test("pair detail comes from the pairs list; an unknown partner is no pair")
    func pairDetailComesFromThePairsList() async throws {
        let client = await Fixture.client(["/book/me/pairs": Fixture.body(Fixture.pairsForAccepter)])
        let repo = try Fixture.accepterRepository(client)
        let detail = try await repo.getPair(partnerId: "u-inviter")
        #expect(detail?.partnerDisplayName == "Ada")
        #expect(detail?.partnerBooksInProgress == 2)
        #expect(try await repo.getPair(partnerId: "u-stranger") == nil)
        let requests = await Fixture.requests(client)
        #expect(requests == ["GET /book/me/pairs", "GET /book/me/pairs"])
        #expect(!requests.contains { $0.hasPrefix("GET /book/me/pairs/") })

        let empty = try Fixture.accepterRepository(await Fixture.client(["/book/me/pairs": Fixture.body(Fixture.noPair)]))
        #expect(try await empty.getPair(partnerId: "u-inviter") == nil)
    }

    // X [CL-065 pair.get client half, invariant 26]
    @Test("no production source calls the per-partner pair GET")
    func noProductionCallerOfThePerPartnerPairGet() throws {
        let packages = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let names = try FileManager.default.contentsOfDirectory(atPath: packages.path)
        var scanned = 0
        var offenders: [String] = []
        for name in names.sorted() {
            let sources = packages.appendingPathComponent(name).appendingPathComponent("Sources")
            guard let walker = FileManager.default.enumerator(atPath: sources.path) else { continue }
            for case let relative as String in walker where relative.hasSuffix(".swift") {
                let path = sources.appendingPathComponent(relative).path
                let text = try String(contentsOfFile: path, encoding: .utf8)
                scanned += 1
                for (index, line) in text.components(separatedBy: "\n").enumerated() {
                    let code = line.trimmingCharacters(in: .whitespaces)
                    if code.hasPrefix("//") || code.hasPrefix("///") { continue }
                    let isDeclaration = name == "Networking" && relative.hasSuffix("Endpoint.swift")
                        && code.hasPrefix("public static func getPair(partnerId: String) -> Endpoint")
                    if code.range(of: #"\bgetPair\s*\("#, options: .regularExpression) != nil,
                       code.contains("Endpoint") || name == "Networking",
                       !isDeclaration {
                        offenders.append("\(name)/Sources/\(relative):\(index + 1): \(code)")
                    }
                    if code.range(of: #"Endpoints\s*\.\s*getPair\b"#, options: .regularExpression) != nil {
                        offenders.append("\(name)/Sources/\(relative):\(index + 1): \(code)")
                    }
                }
            }
        }
        #expect(scanned >= 300, "the scan reached only \(scanned) source files")
        #expect(offenders.isEmpty, "per-partner pair GET callers: \(offenders)")
    }
}

// V1-05 (OD-33): the Privacy copy says what each toggle controls, and no more.
@Test("the privacy copy names the Reading Partners screens and the public profile, hidden by default")
func privacyCopySaysWhatEachToggleControls() {
    let copy = PrivacySettingsView.Copy.self
    for text in [copy.streakSubtitle, copy.booksSubtitle, copy.footer] {
        #expect(text.contains("Reading Partners screens") && text.contains("public profile"), "\(text)")
    }
    #expect(copy.streakSubtitle.contains("streak and last active day"))
    #expect(copy.booksSubtitle.contains("books you're reading") && copy.booksSubtitle.contains("you've finished"))
    #expect(copy.footer.hasSuffix("All fields are hidden by default."))
}
