import Testing
import Foundation
import CoreKit
import Models
@testable import SocialFeature

// MARK: - Fixtures

private func giftFixture(
    code: String = "GIFT-1",
    senderUserId: String? = "sender-9",
    senderDisplayName: String? = "Mallory",
    status: GiftStatus = .pending
) -> Gift {
    Gift(
        code: code,
        giftType: "pro_week",
        senderDisplayName: senderDisplayName,
        senderUserId: senderUserId,
        status: status,
        createdAt: nil,
        expiresAt: nil
    )
}

private func repositoryWith(_ gift: Gift, blocking blocked: Set<String> = []) -> FakeSocialRepository {
    FakeSocialRepository(gifts: [gift.code: gift], blockedUserIds: blocked)
}

// MARK: - A gift is not a way around a block

/// `GiftClaimView` printed `gift.senderDisplayName` unconditionally, and nothing
/// on the gift path had ever read the blocked set — so a person the user had
/// blocked could put their chosen display name back on the user's screen by
/// sending a gift code. It is one of the two doors WP-SAFE-02 named and left
/// open.
@Suite("WP-SAFE-03 a gift does not carry a blocked sender back onto the screen")
@MainActor
struct BlockedGiftSenderTests {

    @Test("a gift from a blocked sender is not named")
    func blockedSenderIsNotNamed() async throws {
        let sent = giftFixture()
        let repo = repositoryWith(sent)
        try await repo.blockUser(userId: "sender-9")
        let model = GiftModel(repository: repo)

        await model.previewGift(code: sent.code)

        #expect(model.senderAttribution == .blocked(userID: "sender-9"))
        let line = GiftClaimView.senderLine(for: model.senderAttribution)
        // `.from` is the only case that carries a name at all, so pinning the
        // case is the whole leak closed — stricter than the substring check it
        // replaces, which a second blocked-sender name would have passed.
        #expect(
            line == .blocked,
            "a blocked person's display name came back through the gift door: \(line)"
        )
        #expect(
            GiftClaimView.senderNote(for: line) != nil,
            "the screen dropped a name and said nothing about why"
        )
        #expect(model.senderDisplayNameOnScreen == nil)
    }

    /// The gift itself is still the user's to take. Anonymising removes the one
    /// thing the blocked person could deliver through it — their name — without
    /// making a block cost the user a week of Pro.
    @Test("the gift is still claimable, only anonymised")
    func blockedSenderGiftIsStillClaimable() async throws {
        let sent = giftFixture()
        let repo = repositoryWith(sent)
        try await repo.blockUser(userId: "sender-9")
        let model = GiftModel(repository: repo)

        await model.previewGift(code: sent.code)
        #expect(model.claimPhase == .preview(sent))

        await model.claimGift(code: sent.code)
        if case .claimed = model.claimPhase {} else {
            Issue.record("a gift from a blocked sender could not be claimed: \(model.claimPhase)")
        }
        #expect(model.senderDisplayNameOnScreen == nil, "the claim confirmation named them instead")
    }

    /// Unknown is not empty. A gift the deployed backend describes carries a
    /// sender NAME and no sender id, so this device cannot tell whether the
    /// person who sent it is one it has blocked — and a name it cannot check is
    /// not a name it may print.
    @Test("a gift with no sender identity is not named either")
    func unattributedSenderIsNotNamed() async throws {
        let sent = giftFixture(senderUserId: nil)
        let repo = repositoryWith(sent)
        let model = GiftModel(repository: repo)

        await model.previewGift(code: sent.code)

        #expect(model.senderAttribution == .unattributed)
        #expect(model.senderDisplayNameOnScreen == nil)
        let line = GiftClaimView.senderLine(for: model.senderAttribution)
        #expect(line == .unnamed, "the screen named a sender it cannot check: \(line)")
        #expect(
            GiftClaimView.senderNote(for: line) != nil,
            "the screen dropped a name and said nothing about why"
        )
    }

    @Test("a gift from an identified sender nobody blocked is named")
    func identifiedSenderIsNamed() async throws {
        let sent = giftFixture()
        let model = GiftModel(repository: repositoryWith(sent))

        await model.previewGift(code: sent.code)

        #expect(model.senderAttribution == .identified(userID: "sender-9", displayName: "Mallory"))
        #expect(model.senderDisplayNameOnScreen == "Mallory")
        let line = GiftClaimView.senderLine(for: model.senderAttribution)
        #expect(line == .from("Mallory"))
        // Nothing was withheld, so there is nothing to explain — the note is
        // the screen's apology for a missing name, not decoration.
        #expect(GiftClaimView.senderNote(for: line) == nil)
    }
}

// MARK: - What the wire actually carries

@Suite("WP-SAFE-03 a gift's sender identity, as the wire gives it")
struct GiftSenderWireTests {

    /// The deployed route's SENDER half: `GET /book/me/gifts/{code}` returns
    /// the giver's display name and deliberately no id. The gift decodes, and
    /// the surface treats it as a sender it cannot check — not as one nobody
    /// blocked.
    ///
    /// The fixture is not the deployed body. That body is flat (no `gift`
    /// envelope), carries no `code`, and spells its status `available` — three
    /// mismatches with `GiftPreviewResponse` / `Gift` / `GiftStatus` that make
    /// the production preview fail to decode before attribution is ever
    /// computed. That is a separate finding, routed as an iOS item in the
    /// WP-SAFE-03 addendum of
    /// `docs/API-CONTRACT-MISMATCH-AND-RECONCILIATION-PLAN.md`. What this test
    /// pins is the sender fields, which is what safety turns on.
    @Test("a gift with no sender id decodes, and is unattributed")
    func deployedShapeHasNoSenderIdentity() throws {
        let json = Data("""
        {
          "code": "GIFT1234",
          "giftType": "pro_week",
          "senderDisplayName": "Alice",
          "status": "pending",
          "createdAt": null,
          "expiresAt": null
        }
        """.utf8)

        let gift = try JSONDecoder().decode(Gift.self, from: json)

        #expect(gift.senderUserId == nil)
        #expect(
            GiftSenderAttribution.attribution(for: gift, blockedUserIDs: []) == .unattributed,
            "a sender this device cannot check was treated as one nobody blocked"
        )
    }

    /// The routed field, decoded tolerantly so that no key negotiation is left
    /// for the day it ships: the name comes back and the sender becomes
    /// blockable. Tolerance is not sufficiency — the response-shape
    /// reconciliation named above has to land too, or this initialiser never
    /// sees a production body at all.
    @Test("a gift that carries a sender id is identified")
    func senderIdDecodesWhenPresent() throws {
        let json = Data("""
        {
          "code": "GIFT1234",
          "giftType": "pro_week",
          "senderDisplayName": "Alice",
          "senderUserId": "sender-9",
          "status": "pending",
          "createdAt": null,
          "expiresAt": null
        }
        """.utf8)

        let gift = try JSONDecoder().decode(Gift.self, from: json)

        #expect(gift.senderUserId == "sender-9")
        #expect(
            GiftSenderAttribution.attribution(for: gift, blockedUserIDs: [])
                == .identified(userID: "sender-9", displayName: "Alice")
        )
        #expect(
            GiftSenderAttribution.attribution(for: gift, blockedUserIDs: ["sender-9"])
                == .blocked(userID: "sender-9")
        )
    }

    /// The deployed route spells the name `senderName`, not `senderDisplayName`
    /// — so the strict single-key decode this model shipped with never saw it at
    /// all. It is accepted here for the same reason the id spellings are: the
    /// day the id ships, the name has to come back WITH it, or the routed field
    /// buys an identified sender with no name to print.
    @Test("the deployed senderName spelling decodes, and still names nobody without an id")
    func deployedSenderNameSpellingDecodes() throws {
        let json = Data("""
        {
          "code": "GIFT1234",
          "giftType": "pro_week",
          "senderName": "Alice",
          "status": "pending"
        }
        """.utf8)

        let gift = try JSONDecoder().decode(Gift.self, from: json)

        #expect(gift.senderDisplayName == "Alice")
        #expect(gift.senderUserId == nil)
        #expect(GiftSenderAttribution.attribution(for: gift, blockedUserIDs: []) == .unattributed)
    }

    /// The routed field may ship under the name the deployed route already uses
    /// for the same person internally (`giverUserId`), or the house short form.
    /// A spelling this client did not accept would leave the sender permanently
    /// unattributed — the field would ship and change nothing.
    @Test(
        "every accepted spelling of the sender id identifies the same person",
        arguments: ["senderUserId", "giverUserId", "senderId"]
    )
    func everyAcceptedSenderIdSpellingIdentifies(key: String) throws {
        let json = Data("""
        {
          "code": "GIFT1234",
          "giftType": "pro_week",
          "senderName": "Alice",
          "\(key)": "sender-9",
          "status": "pending"
        }
        """.utf8)

        let gift = try JSONDecoder().decode(Gift.self, from: json)

        #expect(gift.senderUserId == "sender-9", "the \(key) spelling was dropped")
        #expect(
            GiftSenderAttribution.attribution(for: gift, blockedUserIDs: ["sender-9"])
                == .blocked(userID: "sender-9")
        )
    }

    /// A gift this client cached and read back must reach the same verdict as
    /// one off the wire — otherwise a blocked sender could survive a round-trip.
    @Test("a re-encoded gift keeps the identity its verdict depends on")
    func encodeDecodeRoundTripKeepsIdentity() throws {
        let original = giftFixture()
        let restored = try JSONDecoder().decode(
            Gift.self, from: JSONEncoder().encode(original)
        )
        #expect(restored == original)
        #expect(
            GiftSenderAttribution.attribution(for: restored, blockedUserIDs: ["sender-9"])
                == .blocked(userID: "sender-9")
        )
    }

    @Test("a blank sender id is no identity at all")
    func blankSenderIdIsNotAnIdentity() {
        let gift = giftFixture(senderUserId: "   ")
        #expect(GiftSenderAttribution.attribution(for: gift, blockedUserIDs: []) == .unattributed)
    }
}

// MARK: - The gift surface carries a remedy

@Suite("WP-SAFE-03 a gift can be reported, and its sender blocked when named")
@MainActor
struct GiftSafetyAffordanceTests {

    @Test("the safety menu appears with the gift, and not before")
    func menuAppearsWithTheGift() async {
        let sent = giftFixture()
        let model = GiftModel(repository: repositoryWith(sent))
        #expect(!model.showsSafetyMenu)

        await model.previewGift(code: sent.code)
        #expect(model.showsSafetyMenu)
        #expect(model.canBlockSender)
    }

    /// A block needs somebody to block. The deployed gift preview withholds the
    /// sender's id, so the menu offers the report it can actually file and does
    /// NOT offer a Block that could hide nobody (AGENTS §14).
    @Test("no block is offered for a sender the app cannot name")
    func noBlockOfferedWithoutAnIdentity() async {
        let sent = giftFixture(senderUserId: nil)
        let model = GiftModel(repository: repositoryWith(sent))

        await model.previewGift(code: sent.code)

        #expect(model.showsSafetyMenu)
        #expect(!model.canBlockSender, "a Block control was offered with nobody to block")
        #expect(await model.blockSender() == false)
    }

    @Test("blocking a gift sender lands in Blocked People under the name the gift showed")
    func blockingAGiftSenderRoundTrips() async throws {
        let sent = giftFixture()
        let repo = repositoryWith(sent)
        let model = GiftModel(repository: repo)
        await model.previewGift(code: sent.code)

        #expect(await model.blockSender())

        #expect(await repo.blockedUserIds().contains("sender-9"))
        #expect(
            model.senderAttribution == .blocked(userID: "sender-9"),
            "the screen went on naming somebody the user had just blocked"
        )

        let blockedPeople = BlockedPeopleModel(repository: repo)
        await blockedPeople.load()
        let row = try #require(blockedPeople.people.first { $0.userId == "sender-9" })
        #expect(row.displayName == "Mallory", "the blocked list could not say who this was")

        #expect(await blockedPeople.unblock(row))
        #expect(!(await repo.blockedUserIds().contains("sender-9")))
    }

    /// A block that was not written down hides nothing and says so — the name
    /// stays on screen rather than a failure reading as a success.
    @Test("a block that could not be recorded hides nobody and says why")
    func failedBlockHidesNobody() async {
        let sent = giftFixture()
        let repo = FakeSocialRepository(
            gifts: [sent.code: sent],
            safetyError: .offline
        )
        let model = GiftModel(repository: repo)
        await model.previewGift(code: sent.code)

        #expect(await model.blockSender() == false)

        #expect(model.safetyError != nil)
        #expect(model.senderAttribution == .identified(userID: "sender-9", displayName: "Mallory"))
        #expect(!(await repo.blockedUserIds().contains("sender-9")))
    }

    @Test("reporting a gift names the gift, and never claims the server has it")
    func reportingAGiftCarriesTheCode() async {
        let sent = giftFixture()
        let repo = repositoryWith(sent)
        let model = GiftModel(repository: repo)
        await model.previewGift(code: sent.code)
        model.isPresentingReport = true

        #expect(await model.reportGift(reason: .harassment, details: "unwanted"))

        // The sheet closes on work that was written down — otherwise it stays up
        // over a filed report and invites the user to file it a second time.
        #expect(!model.isPresentingReport, "the report sheet stayed up over a filed report")

        let reports = await repo.recordedReports
        #expect(reports.count == 1)
        #expect(reports[0].targetUserId == "sender-9")
        let content = await repo.recordedReportContent
        #expect(content.first?.contentId == "GIFT-1")
        #expect(content.first?.contentType == "gift")
        #expect(model.lastReportState == .queued)
        #expect(model.lastReportState != .confirmed)
    }

    /// The server can resolve the giver from the code even when it refuses to
    /// tell this device who they are, so a report is filable either way.
    @Test("a gift with no named sender is still reportable, by its code")
    func unattributedGiftIsStillReportable() async {
        let sent = giftFixture(senderUserId: nil)
        let repo = repositoryWith(sent)
        let model = GiftModel(repository: repo)
        await model.previewGift(code: sent.code)

        #expect(await model.reportGift(reason: .spam, details: ""))

        let reports = await repo.recordedReports
        #expect(reports.first?.targetUserId == nil)
        let content = await repo.recordedReportContent
        #expect(content.first?.contentId == "GIFT-1")
    }

    /// A report that could not be written down returns `false`, which is what
    /// keeps the report sheet open with the error on it. Returning `true` here
    /// would close the sheet on a report that does not exist — a success signal
    /// before any confirmation.
    @Test("a gift report that could not be recorded says so, and claims nothing")
    func failedGiftReportClaimsNothing() async {
        let sent = giftFixture()
        let repo = FakeSocialRepository(gifts: [sent.code: sent], safetyError: .offline)
        let model = GiftModel(repository: repo)
        await model.previewGift(code: sent.code)
        model.isPresentingReport = true

        #expect(await model.reportGift(reason: .harassment, details: "") == false)

        #expect(
            model.isPresentingReport,
            "the sheet closed on a report that was never written down"
        )
        #expect(model.safetyError != nil)
        #expect(model.lastReportState == .unknown, "an unrecorded report claimed a delivery state")
        #expect(await repo.recordedReports.isEmpty)
    }

    @Test("a double tap files one report")
    func repeatedReportsFileOne() async {
        let sent = giftFixture()
        let repo = repositoryWith(sent)
        let model = GiftModel(repository: repo)
        await model.previewGift(code: sent.code)

        async let first = model.reportGift(reason: .spam, details: "")
        async let second = model.reportGift(reason: .spam, details: "")
        _ = await (first, second)

        let reports = await repo.recordedReports
        #expect(reports.count == 1, "a double tap filed \(reports.count) reports")
    }
}

// MARK: - The invite confirmation

/// `AcceptInviteView` names the new partner in its post-accept confirmation and
/// offered nothing to do about it. The other door WP-SAFE-02 named.
@Suite("WP-SAFE-03 the invite confirmation has a remedy")
@MainActor
struct AcceptedPartnerSafetyTests {

    @Test("the confirmation offers block and report, named after the partner")
    func confirmationOffersBothActions() async throws {
        let repo = FakeSocialRepository(pairs: [])
        let model = PairsModel(repository: repo)
        await model.load()

        let accepted = try await model.acceptInvite(code: "GOOD-2")
        let named = try #require(model.acceptedPair)
        #expect(named.partnerId == accepted.partnerId)

        let subject = AcceptInviteView.safetyActionSubject(for: named)
        let partnerName = try #require(named.partnerDisplayName)
        // Without this the check below would pass on an empty string — a label
        // that names nobody is not the affordance being asserted.
        #expect(!partnerName.isEmpty)
        // The subject is what the view interpolates into `Block %@` / `Report
        // %@`, so pinning it exactly pins both labels — and it is stricter than
        // the `contains` checks it replaces.
        #expect(subject == partnerName)
    }

    /// A pair the backend named nobody still gets both actions, addressed to
    /// somebody — an empty subject would render "Block " and name no one.
    @Test("an unnamed partner still has a subject the actions can address")
    func unnamedPartnerStillHasASubject() {
        let anonymous = ReadingPair(
            partnerId: "partner-anon",
            partnerDisplayName: nil,
            partnerAvatarUrl: nil,
            partnerAvatarEmoji: nil,
            partnerTier: .reader,
            partnerCurrentStreak: 0,
            partnerBooksFinished: 0,
            status: .active,
            pairedAt: nil
        )

        #expect(AcceptInviteView.safetyActionSubject(for: anonymous) == "Partner")
    }

    @Test("blocking from the confirmation stops it naming them, and reaches Blocked People")
    func blockingFromTheConfirmationRoundTrips() async throws {
        let repo = FakeSocialRepository(pairs: [])
        let model = PairsModel(repository: repo)
        await model.load()
        let accepted = try await model.acceptInvite(code: "GOOD-3")

        #expect(
            await model.block(
                partnerId: accepted.partnerId,
                displayName: accepted.partnerDisplayName
            )
        )

        #expect(
            model.acceptedPair == nil,
            "the confirmation went on naming somebody the user had just blocked"
        )
        #expect(!model.pairs.contains { $0.partnerId == accepted.partnerId })

        let blockedPeople = BlockedPeopleModel(repository: repo)
        await blockedPeople.load()
        let row = try #require(blockedPeople.people.first { $0.userId == accepted.partnerId })
        #expect(row.displayName == accepted.partnerDisplayName)

        #expect(await blockedPeople.unblock(row))
        #expect(!(await repo.blockedUserIds().contains(accepted.partnerId)))
    }

    @Test("reporting from the confirmation files against the partner it named")
    func reportingFromTheConfirmationNamesThePartner() async throws {
        let repo = FakeSocialRepository(pairs: [])
        let model = PairsModel(repository: repo)
        await model.load()
        let accepted = try await model.acceptInvite(code: "GOOD-4")

        #expect(await model.report(partnerId: accepted.partnerId, reason: .spam, details: ""))

        let reports = await repo.recordedReports
        #expect(reports.first?.targetUserId == accepted.partnerId)
        let content = await repo.recordedReportContent
        #expect(content.first?.contentType == "reading_pair")
        #expect(model.lastReportState == .queued)
    }

    @Test("a refused block leaves the confirmation naming them, and says why")
    func refusedBlockKeepsTheConfirmation() async throws {
        let repo = FakeSocialRepository(pairs: [], safetyError: .offline)
        let model = PairsModel(repository: repo)
        await model.load()
        let accepted = try await model.acceptInvite(code: "GOOD-5")

        #expect(await model.block(partnerId: accepted.partnerId, displayName: "Partner") == false)

        #expect(model.safetyError != nil)
        #expect(model.acceptedPair?.partnerId == accepted.partnerId)
        #expect(!(await repo.blockedUserIds().contains(accepted.partnerId)))
    }

    /// The confirmation's report sheet closes only on a report that was written
    /// down. ``ReportView`` dismisses itself on Cancel alone, so a `false` here
    /// is what holds the sheet open with the error rather than closing it on
    /// work that never happened — and stops the user filing it twice.
    @Test("a report the confirmation could not file says so, and claims nothing")
    func refusedReportKeepsTheSheetOpen() async throws {
        let repo = FakeSocialRepository(pairs: [], safetyError: .offline)
        let model = PairsModel(repository: repo)
        await model.load()
        let accepted = try await model.acceptInvite(code: "GOOD-7")

        #expect(
            await model.report(partnerId: accepted.partnerId, reason: .spam, details: "") == false
        )

        #expect(model.safetyError != nil)
        #expect(model.lastReportState == .unknown)
        #expect(await repo.recordedReports.isEmpty)
    }

    @Test("dismissing the confirmation leaves the pairing alone")
    func dismissingTheConfirmation() async throws {
        let repo = FakeSocialRepository(pairs: [])
        let model = PairsModel(repository: repo)
        await model.load()
        let accepted = try await model.acceptInvite(code: "GOOD-6")

        model.dismissAcceptedPair()

        #expect(model.acceptedPair == nil)
        #expect(model.pairs.contains { $0.partnerId == accepted.partnerId })
    }
}
