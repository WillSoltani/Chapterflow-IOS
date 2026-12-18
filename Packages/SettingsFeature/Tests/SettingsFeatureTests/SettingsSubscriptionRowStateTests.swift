import Foundation
import Testing
import CoreKit
@testable import SettingsFeature

/// CL-049 (PLAN-UNKNOWN), Settings half of red-team target E: the subscription
/// rows never show the Free chip, the free-starts row or Upgrade unless the server
/// said FREE. An unconfirmed plan shows "couldn't confirm" with a Retry that
/// reaches the host (invariant 6).
@Suite("Settings — subscription rows by plan state (CL-049)")
@MainActor
struct SettingsSubscriptionRowStateTests {

    private static func hasUpgradeOrFree(_ rows: [SettingsSubscriptionRow]) -> Bool {
        rows.contains { row in
            switch row {
            case .upgrade, .freeStarts: return true
            case .plan(let chip): return chip == SettingsSubscriptionCopy.freeChip
            default: return false
            }
        }
    }

    @Test("unknown renders no Free chip, no Upgrade row, and an explanation with Retry")
    func unknownRendersNoFreeAndRetry() {
        let rows = SettingsView.subscriptionRows(for: .unknown)

        #expect(rows == [.plan(chip: SettingsSubscriptionCopy.unknownChip), .planUnconfirmed, .retry])
        #expect(!Self.hasUpgradeOrFree(rows))
        #expect(SettingsSubscriptionCopy.unknownChip != SettingsSubscriptionCopy.freeChip)
    }

    @Test("Retry calls back to the host that wired it")
    func retryCallsBack() {
        var retries = 0
        let view = SettingsView(planState: .unknown, onRetryPlan: { retries += 1 })

        view.retryPlan()
        view.retryPlan()

        #expect(retries == 2)
    }

    @Test("the server's FREE shows the Free chip, its starts and Upgrade", arguments: [0, 1, 3])
    func freeShowsUpgrade(remainingFreeStarts: Int) {
        let rows = SettingsView.subscriptionRows(for: .free(remainingFreeStarts: remainingFreeStarts))

        #expect(rows.first == .plan(chip: SettingsSubscriptionCopy.freeChip))
        #expect(rows.last == .upgrade)
        #expect(rows.contains(.freeStarts(remainingFreeStarts)) == (remainingFreeStarts > 0))
        #expect(!rows.contains(.retry))
    }

    @Test("the server's PRO shows Pro, its period end and Manage; never Free or Upgrade")
    func proShowsManage() {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let active = SettingsView.subscriptionRows(for: .pro(isActive: true, currentPeriodEnd: end, cancelAtPeriodEnd: true))
        #expect(active == [.plan(chip: SettingsSubscriptionCopy.proChip), .periodEnd(end, cancelling: true), .manage])

        let inactive = SettingsView.subscriptionRows(for: .pro(isActive: false, currentPeriodEnd: end, cancelAtPeriodEnd: false))
        #expect(inactive == [.plan(chip: SettingsSubscriptionCopy.proChip), .planNeedsAttention, .manage])

        #expect(!Self.hasUpgradeOrFree(active))
        #expect(!Self.hasUpgradeOrFree(inactive))
    }

    /// Production wiring, pinned at the source (the composition root lives in
    /// AppFeature, whose views cannot be rendered by this package): the Settings
    /// tab passes the explicit plan state from `EntitlementService.planAuthority`
    /// and a Retry that refreshes it, never the Bool test initializer.
    @Test("the app's Settings tab passes the explicit plan state and a refreshing Retry")
    func productionPassesExplicitPlanState() throws {
        let tab = URL(fileURLWithPath: "\(#filePath)")
            .deletingLastPathComponent()   // SettingsFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // SettingsFeature
            .deletingLastPathComponent()   // Packages
            .appendingPathComponent("AppFeature/Sources/AppFeature/AppRootView+SettingsTab.swift")
        let source = try String(contentsOf: tab, encoding: .utf8)

        #expect(source.contains("planState: SettingsPlanState("))
        #expect(source.contains("entitlementService.planAuthority"))
        #expect(source.contains("onRetryPlan:"))
        #expect(source.contains("entitlementService?.refresh()"))
        #expect(!source.contains("isPro:"), "the Settings tab uses the Bool initializer")
        #expect(source.range(of: #"case \.unknown:\s*self = \.unknown"#, options: .regularExpression) != nil)
    }

    @Test("the test initializer maps its Bool onto a server answer, never onto unknown")
    func legacyInitializerMapsToAnswers() {
        #expect(SettingsView(isPro: false, remainingFreeStarts: 3).planState == .free(remainingFreeStarts: 3))
        #expect(
            SettingsView(isPro: true, cancelAtPeriodEnd: false).planState
                == .pro(isActive: true, currentPeriodEnd: nil, cancelAtPeriodEnd: false)
        )
    }
}

/// CR2-third-party-extensions-policy-02 (STEERING), Settings half of red-team target
/// O: Terms and Privacy open the OD-21 app-host pages through the shared constants,
/// never the marketing site's `/legal/*` pages (invariant 19).
@Suite("Settings — legal links (OD-21)")
struct SettingsLegalURLTests {

    @Test("LegalURL.terms and .privacy equal the shared constants")
    func termsAndPrivacyAreShared() {
        #expect(LegalURL.terms == ChapterFlowWebLinks.terms)
        #expect(LegalURL.privacy == ChapterFlowWebLinks.privacy)
        #expect(LegalURL.terms.absoluteString == "https://app.chapterflow.ca/terms")
        #expect(LegalURL.privacy.absoluteString == "https://app.chapterflow.ca/privacy")
    }

    @Test("refund and data-rights stay on their existing pages (OD-21 names none)")
    func refundAndDataRightsUnchanged() {
        #expect(LegalURL.refund.absoluteString == "https://chapterflow.ca/legal/refund")
        #expect(LegalURL.dataRights.absoluteString == "https://chapterflow.ca/legal/data-rights")
    }
}
