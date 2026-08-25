import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

// MARK: - CaptureContentExposureTests

/// Who is allowed to READ a held capture, as opposed to who is allowed to
/// receive one.
///
/// The import machinery was careful about the second question from the start:
/// a row stamped for another account is pinned in place and never written into
/// the account signed in now (`ExtensionCaptureImportTests`). Nothing anywhere
/// asked the first one. `CapturedItemsView` rendered `text` and `sourceTitle`
/// for EVERY held group, so the §15 matrix row — account A captures from
/// Safari, signs out, account B signs in and drains — put A's passage on B's
/// screen, under a heading that said, accurately, that it belonged to somebody
/// else. The destination-not-ready path was wider still: a drain with nowhere
/// to write holds every staged row regardless of attribution, so a summary
/// published in that state carried every account's captured text.
///
/// AGENTS §3 makes wrong-account exposure non-negotiable and §15 makes a
/// reader's selections and questions private content. A held row still has to
/// be counted and explained; it does not have to be quoted.
@MainActor
@Suite("Capture content exposure")
struct CaptureContentExposureTests {

    private func held(_ id: String, _ reason: HeldCapture.Reason) -> HeldCapture {
        HeldCapture(staged: staged(id: id), reason: reason)
    }

    // MARK: - The §15 matrix row

    /// A → capture → sign out → B → open. B is told a capture is waiting for
    /// somebody else, and is not told what it says.
    @Test("a capture stamped for another account is counted for this one, never quoted")
    func otherAccountCaptureIsCountedNotQuoted() async {
        let (outbox, _) = makeOutbox([
            staged(
                id: "a-passage",
                text: "the passage account A shared from Safari",
                attribution: .account(fingerprint: accountAFingerprint)
            )
        ])
        let accountB = makeDestination(fingerprint: accountBFingerprint)

        let summary = await ExtensionCaptureImporter(outbox: outbox).drain(into: .ready(accountB))

        #expect(summary.held.map(\.reason) == [.capturedForAnotherAccount])
        #expect(summary.held.allSatisfy { !$0.mayShowContent })

        let groups = HeldCaptureGroup.grouped(summary.held)
        #expect(groups.map(\.id) == [HeldCaptureGroup.Kind.otherAccount.rawValue])
        #expect(groups.allSatisfy { !$0.showsCapturedContent })
        // Still counted and still explained — withholding the words is not
        // withholding the fact.
        #expect(groups[0].captures.count == 1)
        // And still exactly where it was staged, for the account it belongs to.
        #expect(outbox.readForImport().rows.map(\.id) == ["a-passage"])
    }

    /// The wider half of the same leak. With no destination the drain holds
    /// EVERY row under one reason, so attribution never gets compared at all —
    /// which is precisely why none of them may be read out.
    @Test("a drain with nowhere to write quotes nobody, whoever staged the rows")
    func heldWithNoDestinationIsWithheld() async {
        for state in [CaptureDestinationState.signedOut, .accountNotReady] {
            let (outbox, _) = makeOutbox([
                staged(id: "mine", attribution: .account(fingerprint: accountAFingerprint)),
                staged(id: "theirs", attribution: .account(fingerprint: accountBFingerprint)),
                staged(id: "nobody's", attribution: .unattributed(.noPublishedIdentity)),
            ])

            let summary = await ExtensionCaptureImporter(outbox: outbox).drain(into: state)

            #expect(summary.held.count == 3)
            #expect(summary.held.allSatisfy { !$0.mayShowContent })
            let groups = HeldCaptureGroup.grouped(summary.held)
            #expect(groups.count == 1)
            #expect(groups.allSatisfy { !$0.showsCapturedContent })
            #expect(groups[0].captures.count == 3)
        }
    }

    /// A scope that closed mid-drain closed because the account changed. The
    /// reader in front of the screen afterwards may be the next one.
    @Test("captures interrupted by an account change are not read out to the next account")
    func interruptedCapturesAreWithheld() {
        let groups = HeldCaptureGroup.grouped([held("cut-off", .scopeClosedMidDrain)])

        #expect(groups.map(\.id) == [HeldCaptureGroup.Kind.interrupted.rawValue])
        #expect(groups.allSatisfy { !$0.showsCapturedContent })
        // The retry survives the redaction: it is the reason, not the words,
        // that tells the reader a second attempt is worth taking.
        #expect(groups.allSatisfy { $0.isRetryable })
    }

    // MARK: - Not a blanket blackout

    /// The redaction has to stop somewhere, or the screen stops being usable.
    /// These three reasons are produced only INSIDE a commit into an open
    /// account, for rows that account may act on, so they are shown.
    @Test("a capture this open account may act on is still shown in full")
    func actionableCapturesAreStillShown() {
        let shown: [HeldCapture.Reason] = [
            .unattributed(.noPublishedIdentity),
            .importFailed(.inboxFull),
            .clearFailed(.notConfirmed),
        ]

        for reason in shown {
            let groups = HeldCaptureGroup.grouped([held("cap", reason)])
            #expect(groups.count == 1)
            #expect(
                groups[0].showsCapturedContent,
                "a capture the reader is being asked to act on cannot be shown as a count alone"
            )
        }
    }

    /// The one that must stay visible whatever else changes: an unattributed
    /// row is a DECISION the reader is asked to make, and D2-EXTENSION-ATTRIBUTION
    /// puts that decision with them. Nothing observed an account for it, so
    /// nothing can withhold it from one, and filing it blind is not a choice.
    @Test("an unattributed capture the reader must place is shown to them")
    func unattributedCaptureIsShownBecauseItIsAQuestion() async {
        let (outbox, _) = makeOutbox([
            staged(id: "orphan", attribution: .unattributed(.noPublishedIdentity))
        ])

        let summary = await ExtensionCaptureImporter(outbox: outbox)
            .drain(into: .ready(makeDestination()))

        #expect(summary.held.map(\.reason) == [.unattributed(.noPublishedIdentity)])
        #expect(summary.held.allSatisfy { $0.awaitsConfirmation })
        #expect(summary.held.allSatisfy { $0.mayShowContent })
        #expect(HeldCaptureGroup.grouped(summary.held).allSatisfy { $0.showsCapturedContent })
    }

    // MARK: - Every reason, decided

    /// No reason may be added without an exposure answer, and a group must
    /// never disagree with its own members. `allSatisfy` is the safe direction:
    /// one withheld member withholds the group.
    @Test("every held reason decides exposure, and no group contradicts its members")
    func exposureIsDecidedForEveryReason() {
        let everyReason: [HeldCapture.Reason] = [
            .noSignedInAccount,
            .accountNotReady,
            .scopeClosedMidDrain,
            .capturedForAnotherAccount,
            .unattributed(.noPublishedIdentity),
            .importFailed(.inboxFull),
            .clearFailed(.notConfirmed),
        ]
        let groups = HeldCaptureGroup.grouped(
            everyReason.enumerated().map { held("cap-\($0.offset)", $0.element) }
        )

        // One designed state per reason — the existing classification — and each
        // one carries the exposure answer of the reason it was built from.
        #expect(groups.count == everyReason.count)
        #expect(Set(groups.map(\.id)).count == everyReason.count)
        for group in groups {
            let membersAgree = group.captures.allSatisfy { $0.mayShowContent }
            #expect(group.showsCapturedContent == membersAgree)
        }
        let shown = groups.filter { $0.showsCapturedContent }.count
        #expect(shown == 3, "exactly the three states an open account may act on are quotable")
    }

    /// The composition side: the screen must actually BRANCH on the answer.
    ///
    /// A source guard, because a `ViewBuilder` branch can only be checked by
    /// rendering and `CapturedItemRow` is private to the file. The needles are
    /// assembled at runtime so this cannot match its own explanation, and the
    /// helper strips comment lines so it cannot match a comment either.
    @Test("the held section renders the row only inside the may-show branch")
    func heldSectionBranchesOnExposure() throws {
        let view = try capturedItemsSource()
        let branch = "if group.shows" + "CapturedContent {"
        let row = "CapturedItemRow("
        let withheld = "withheld" + "Row(group)"

        let branchIndex = try require(view.range(of: branch)?.lowerBound, branch)
        let elseIndex = try require(view.range(of: withheld)?.lowerBound, withheld)
        #expect(branchIndex < elseIndex)

        // The held section's own row must sit between the branch and the
        // withheld arm. The imported-captures section uses the same row type
        // above, so position is what distinguishes them.
        let guarded = String(view[branchIndex..<elseIndex])
        #expect(guarded.contains(row), "the held row moved out from behind the exposure branch")
        #expect(guarded.contains("text: held.text"))
        #expect(guarded.contains("sourceTitle: held.sourceTitle"))

        // And the withheld arm quotes nothing.
        let afterElse = String(view[elseIndex...])
        let withheldRowBody = try require(afterElse.range(of: "private func withheldRow")?.lowerBound, "withheldRow")
        let quarantine = try require(afterElse.range(of: "private static let withheldExplanation")?.lowerBound, "explanation")
        let arm = String(afterElse[withheldRowBody..<quarantine])
        #expect(!arm.contains("held.text"))
        #expect(!arm.contains("held.sourceTitle"))
        #expect(arm.contains("group.captures.count"))
    }
}

// MARK: - Helpers

private struct SourceNeedleMissing: Error, CustomStringConvertible {
    let needle: String
    var description: String { "source needle not found: \(needle)" }
}

private func require<T>(_ value: T?, _ needle: String) throws -> T {
    guard let value else { throw SourceNeedleMissing(needle: needle) }
    return value
}

/// `CapturedItemsView.swift`, comment lines stripped, for the composition guard.
private func capturedItemsSource() throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // AppFeatureTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // AppFeature (package root)
        .appending(path: "Sources/AppFeature/CapturedItemsView.swift")
    return try String(contentsOf: url, encoding: .utf8)
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.hasPrefix("//") && !$0.hasPrefix("///") }
        .joined(separator: "\n")
}
