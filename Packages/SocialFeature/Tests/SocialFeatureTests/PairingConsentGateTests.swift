import Testing
import Foundation
import CoreKit
import Networking
@testable import SocialFeature

// MARK: - Test helper

/// The re-read named no partner after a consented accept.
struct AcceptedWithoutPartner: Error {}

extension PairsModel {
    /// Accepts `code` as a reader who tapped I Agree in this presentation, and
    /// returns the partner the pairs re-read named.
    func acceptConsented(code: String) async throws -> ReadingPair {
        let outcome = try await acceptInvite(code: code, consent: PairingConsent())
        guard let partner = outcome.partner else { throw AcceptedWithoutPartner() }
        return partner
    }
}

private func sources(_ relativePath: String, file: StaticString = #filePath) throws -> String {
    let url = URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/SocialFeature").appendingPathComponent(relativePath)
    return try String(contentsOf: url, encoding: .utf8)
}

private func acceptPosts(_ client: MockAPIClient) async -> Int {
    await client.recordedEndpoints.filter {
        $0.method == .post && $0.path.hasPrefix("/book/me/pairs/accept/")
    }.count
}

private func invitePosts(_ client: MockAPIClient) async -> Int {
    await client.recordedEndpoints.filter {
        $0.method == .post && $0.path == "/book/me/pairs/invite"
    }.count
}

/// The codes an invite screen has shown.
@MainActor
private final class ShownCodes {
    var codes: [String] = []
}

// MARK: - Consent gates every pairing request (CL-033, OD-20)

@Suite("W1 pairing consent gate")
@MainActor
struct PairingConsentGateTests {
    typealias Fixture = DeployedPairFixtures

    private func acceptClient() async -> MockAPIClient {
        await Fixture.client([
            "/book/me/pairs/accept/ABCD2345": Fixture.body(Fixture.acceptRow),
            "/book/me/pairs": Fixture.body(Fixture.pairsForAccepter),
            "/book/me/pairs/invite": Fixture.body(Fixture.invite),
        ])
    }

    // N [CL-033]
    @Test("no accept is sent until I Agree; Decline or dismissal sends nothing")
    func acceptSendsNothingUntilConsent() async throws {
        let client = await acceptClient()
        let model = PairsModel(repository: try Fixture.accepterRepository(client))
        let gate = PairingConsentGate()
        gate.conductTerms = .alreadyAccepted

        // Tapping Accept asks first.
        await gate.perform { consent in _ = try? await model.acceptInvite(code: "ABCD2345", consent: consent) }
        #expect(gate.isAsking)
        #expect(await acceptPosts(client) == 0, "an accept was sent before consent")

        // Decline: the held accept is dropped.
        gate.decline()
        #expect(gate.consentSheetDidClose() == nil)
        #expect(await acceptPosts(client) == 0, "an accept was sent after Decline")
        #expect(model.acceptedPair == nil)

        // Swipe-dismiss is also no consent.
        await gate.perform { consent in _ = try? await model.acceptInvite(code: "ABCD2345", consent: consent) }
        gate.decline()   // the sheet binding's setter on a swipe
        await gate.consentSheetDidClose()?.value
        #expect(await acceptPosts(client) == 0, "an accept was sent after a dismissal")

        // I Agree: exactly one accept, once the sheet has closed.
        await gate.perform { consent in _ = try? await model.acceptInvite(code: "ABCD2345", consent: consent) }
        gate.agree()
        #expect(await acceptPosts(client) == 0, "the accept raced the closing consent sheet")
        await gate.consentSheetDidClose()?.value
        #expect(await acceptPosts(client) == 1)
        #expect(model.acceptedPair?.partnerId == "u-inviter")
    }

    // N [CL-033]: the deep-link sheet path (ProfileView's deepLinkPairsModel ->
    // AcceptInviteView pre-filled). A model that has never loaded, a code
    // already in the field, and a fresh presentation's gate.
    @Test("the deep-link accept path is gated the same way, per presentation")
    func deepLinkAcceptIsGatedPerPresentation() async throws {
        let client = await acceptClient()
        let deepLinkModel = PairsModel(repository: try Fixture.accepterRepository(client))

        let first = PairingConsentGate()
        first.conductTerms = .alreadyAccepted
        await first.perform { consent in _ = try? await deepLinkModel.acceptInvite(code: "ABCD2345", consent: consent) }
        first.agree()
        await first.consentSheetDidClose()?.value
        #expect(await acceptPosts(client) == 1)

        // The sheet closes and a new deep link opens it again: a new gate, a
        // new question. Consent from the last presentation is not replayed.
        let second = PairingConsentGate()
        second.conductTerms = .alreadyAccepted
        #expect(!second.hasAgreed)
        await second.perform { consent in _ = try? await deepLinkModel.acceptInvite(code: "ABCD2345", consent: consent) }
        #expect(second.isAsking)
        #expect(await acceptPosts(client) == 1, "a later presentation sent an accept without asking")
    }

    // O (package half) [CL-033, CR1-thin-feature-correctness-03]
    @Test("no invite is created until I Agree; Generate New Code reuses this presentation's consent")
    func inviteCreationSendsNothingUntilConsent() async throws {
        let client = await acceptClient()
        let repo = try Fixture.accepterRepository(client)
        let gate = PairingConsentGate()
        gate.conductTerms = .alreadyAccepted
        let shown = ShownCodes()
        let create: @MainActor (PairingConsent) async -> Void = { consent in
            if let invite = try? await repo.createInvite(consent: consent) { shown.codes.append(invite.inviteCode) }
        }

        // On appear: ask, send nothing.
        await gate.perform(create)
        #expect(gate.isAsking)
        #expect(await invitePosts(client) == 0)

        // Decline shows no code.
        gate.decline()
        await gate.consentSheetDidClose()?.value
        #expect(await invitePosts(client) == 0)
        #expect(shown.codes.isEmpty)

        // I Agree: one invite, the server's code.
        await gate.perform(create)
        gate.agree()
        await gate.consentSheetDidClose()?.value
        #expect(await invitePosts(client) == 1)
        #expect(shown.codes == ["ABCD2345"])

        // Generate New Code in the same presentation needs no second sheet.
        await gate.perform(create)
        #expect(!gate.isAsking)
        #expect(await invitePosts(client) == 2)
    }

    /// The token that the two pairing requests require is minted only by the
    /// consent gate, so no production path can send either without the sheet.
    @Test("the pairing consent token is minted only by the consent gate")
    func consentTokenIsMintedOnlyByTheConsentGate() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SocialFeature")
        let walker = try #require(FileManager.default.enumerator(atPath: root.path))
        var scanned = 0
        var mints: [String] = []
        for case let relative as String in walker where relative.hasSuffix(".swift") {
            scanned += 1
            let text = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
            for line in text.components(separatedBy: "\n")
            where line.range(of: #"\bPairingConsent\s*\("#, options: .regularExpression) != nil {
                mints.append("\(relative): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(scanned >= 50, "scanned only \(scanned) files")
        #expect(mints == ["Views/Safety/PairingConsentView.swift: granted = granted ?? PairingConsent()"])

        // Both pairing screens present the gate, and PairingConsentView is
        // constructed in one production place: the modifier in its own file.
        for screen in ["Views/Pairs/AcceptInviteView.swift", "Views/Pairs/InvitePairView.swift"] {
            let source = try sources(screen)
            #expect(source.contains(".pairingConsent(consent)"), "\(screen) does not present the consent gate")
            #expect(source.contains("@State private var consent = PairingConsentGate()"), "\(screen) keeps no per-presentation gate")
            #expect(!source.contains("PairingConsentView("), "\(screen) builds its own consent view")
        }
    }

    // R [CR1-thin-feature-correctness-15]
    @Test("the consent copy states the server's one-nudge-per-day cap and nothing else")
    func consentCopyStatesOncePerDayNudgeCap() throws {
        let source = try sources("Views/Safety/PairingConsentView.swift")
        #expect(source.contains("\"Send and receive reading nudges (one nudge per partner per day)\""))
        #expect(!source.contains("up to 3"), "the retired client cap is still stated")
        let caps = source.components(separatedBy: "\n").filter {
            $0.range(of: #"(?i)\b(up to|at most|max(imum)?|\d+\s+(nudges?|per|a day|times))\b"#, options: .regularExpression) != nil
                && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//")
        }
        #expect(caps.isEmpty, "another cap is stated: \(caps)")
        // The Code of Conduct and both remedies are still named.
        #expect(source.contains("Label(\"Code of Conduct\""))
        #expect(source.contains("to block or report a user"))
    }

    // R [CR1-thin-feature-correctness-15]
    @Test("a 429 nudge_limit says a partner can be nudged once per day")
    func nudgeLimit429SaysOncePerDay() async throws {
        let client = await Fixture.client([
            "/book/me/pairs": Fixture.body(Fixture.pairsForAccepter),
            // me/pairs/[partnerId]/nudge/route.ts:30-33: 429 nudge_limit, the
            // route's only 429 (it calls no generic limiter).
            "/book/me/pairs/u-inviter/nudge": .failure(.rateLimited(retryAfter: nil)),
        ])
        let model = PairsModel(repository: try Fixture.accepterRepository(client))
        await model.load()
        await model.nudge(partnerId: "u-inviter")
        let message = try #require(model.operationError)
        #expect(message == PairsModel.nudgeLimitMessage)
        #expect(message.contains("once per day"))
        #expect(message != AppError.rateLimited(retryAfter: nil).errorDescription)
        #expect(model.lastNudgedPartnerId == nil)
        #expect(model.offersNudge(partnerId: "u-inviter"), "a daily cap is not a block")
    }

    /// A request the server refused as `blocked` is not offered again.
    @Test("a blocked refusal is never offered as a retry")
    func blockedRefusalIsNotRetried() async throws {
        let blocked = AppError.server(
            code: "blocked",
            message: "This action isn't available between these accounts.",
            requestId: "req-1"
        )
        let client = await Fixture.client([
            "/book/me/pairs": Fixture.body(Fixture.pairsForAccepter),
            "/book/me/pairs/u-inviter/nudge": .failure(blocked),
            "/book/me/pairs/accept/ABCD2345": .failure(blocked),
        ])
        let model = PairsModel(repository: try Fixture.accepterRepository(client))
        await model.load()
        await model.nudge(partnerId: "u-inviter")
        #expect(!model.offersNudge(partnerId: "u-inviter"))
        let detail = PairDetailView(pair: try #require(model.pairs.first), model: model)
        #expect(!detail.offersNudge(try #require(model.pairs.first)))

        #expect(model.offersAccept(code: "ABCD2345"))
        await #expect(throws: AppError.self) {
            _ = try await model.acceptInvite(code: "ABCD2345", consent: PairingConsent())
        }
        #expect(!model.offersAccept(code: "ABCD2345"))
        #expect(!model.offersAccept(code: " ABCD2345 "))
        #expect(model.offersAccept(code: "OTHER999"))
        #expect(PairsModel.isBlockedRefusal(blocked))
        #expect(!PairsModel.isBlockedRefusal(AppError.forbidden))
        // The invite screen offers no Try Again after a blocked refusal, and
        // still does after any other failure.
        #expect(!InvitePairView.offersRetry(after: blocked))
        #expect(InvitePairView.offersRetry(after: .offline))

        // The accept screens re-read the list when they close (invariant 10).
        let pairsView = try sources("Views/Pairs/PairsView.swift")
        #expect(pairsView.components(separatedBy: "onDismiss: { Task { await model.load() } }").count - 1 == 2)
    }
}
