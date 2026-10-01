import Testing
import Foundation
import CoreKit
import Models
@testable import SocialFeature

// The gift suites that lived here (blocked-sender attribution, the sender wire
// shape, the gift safety affordances) went with the gift surfaces: OD-11
// removed in-app gift redemption and gift sending from iOS (W1-SOCIAL-CONTRACT).
// The invite suite below guards live pairing safety and stays.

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

        let accepted = try await model.acceptConsented(code: "GOOD-2")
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
            partnerCurrentStreak: 0,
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
        let accepted = try await model.acceptConsented(code: "GOOD-3")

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
        let accepted = try await model.acceptConsented(code: "GOOD-4")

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
        let accepted = try await model.acceptConsented(code: "GOOD-5")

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
        let accepted = try await model.acceptConsented(code: "GOOD-7")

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
        let accepted = try await model.acceptConsented(code: "GOOD-6")

        model.dismissAcceptedPair()

        #expect(model.acceptedPair == nil)
        #expect(model.pairs.contains { $0.partnerId == accepted.partnerId })
    }
}
