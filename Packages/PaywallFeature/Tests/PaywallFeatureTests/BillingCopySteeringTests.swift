import Foundation
import Testing
import CoreKit
@testable import PaywallFeature

/// CR2-third-party-extensions-policy-02 (STEERING); red-team targets O and P. No
/// paywall or Subscription-screen string (visible text or accessibility label)
/// asks the user to pay, renew, update payment, purchase or subscribe on the web
/// (OD-11, invariant 18), and the footer's legal links resolve through the shared
/// OD-21 constants (invariant 19).
///
/// Coverage: the paywall's notice table and already-Pro line; the Subscription
/// screen's copy table (`SubscriptionCopy`) for every `SubscriptionDetailState`;
/// and every string literal in the view sources of both surfaces.
@Suite("Billing copy has no web steering (OD-11)")
struct BillingCopySteeringTests {

    /// The brief's steering pattern, case-insensitive.
    private static let steering = try! NSRegularExpression(
        pattern: #"(pay|renew|update (it|your payment)|subscribe|purchase).*(web|chapterflow\.ca)"#,
        options: [.caseInsensitive]
    )

    private static func steers(_ text: String) -> Bool {
        steering.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Every notice the paywall can show, for every reason.
    private static var everyNotice: [PaywallNotice] {
        var kinds: [PaywallNotice.Kind] = [
            .pendingApproval, .purchaseNotConfirmed, .restoreNothingFound, .restoreNotConfirmed, .restoreFailed,
        ]
        kinds += PermanentRejectionReason.allCases.map { .needsHelp($0) }
        return kinds.map { PaywallNotice.make($0, detail: "The operation couldn't be completed.") }
    }

    /// The pattern targets pay/renew/subscribe copy; the removed paywall line
    /// ("To manage or cancel, visit app.chapterflow.ca ...") is caught by the
    /// web-domain check of the source scan below.
    @Test("the steering pattern catches the billing copy the brief names")
    func patternCatchesOldCopy() {
        #expect(Self.steers("Update it at chapterflow.ca to keep your Pro access"))
        #expect(Self.steers("Update your payment method at chapterflow.ca"))
        #expect(Self.steers("To renew or transfer your license, visit chapterflow.ca/account"))
    }

    @Test("no paywall notice, action or already-Pro line steers to the web")
    func noNoticeSteers() {
        var strings: [String] = []
        for notice in Self.everyNotice {
            strings += [notice.title, notice.message]
            if let action = notice.action { strings.append(action.title) }
        }
        for raw in ["apple", "stripe", "license", "gift_code", "flow_points", "admin", "partner", nil] as [String?] {
            strings.append(PaywallAlreadyProCopy.nonAppleSource(ProSourceKind(rawSource: raw).displayName))
        }
        #expect(strings.count > 20)
        for text in strings {
            #expect(!Self.steers(text), "steering copy: \(text)")
            #expect(!text.lowercased().contains("chapterflow.ca"), "web domain in copy: \(text)")
        }
    }

    @Test("the paywall footer's terms/privacy are the shared OD-21 constants")
    func footerLinksAreSharedConstants() {
        #expect(PaywallFooterLinks.terms == ChapterFlowWebLinks.terms)
        #expect(PaywallFooterLinks.privacy == ChapterFlowWebLinks.privacy)
        #expect(PaywallFooterLinks.terms.absoluteString == "https://app.chapterflow.ca/terms")
        #expect(PaywallFooterLinks.privacy.absoluteString == "https://app.chapterflow.ca/privacy")
    }

    @Test("the paywall view sources carry no web-domain literal and no steering literal")
    func viewSourcesHaveNoSteeringLiterals() throws {
        let sources = Self.sourcesDirectory()
        let files = ["PaywallView.swift", "PaywallView+Sections.swift", "PaywallModel+States.swift"]
        let literal = try NSRegularExpression(pattern: #""(?:[^"\\\n]|\\.)*""#)
        var scanned = 0
        for file in files {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for match in literal.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                let value = String(text[range])
                scanned += 1
                #expect(!Self.steers(value), "\(file): steering literal \(value)")
                #expect(!value.lowercased().contains("chapterflow.ca"), "\(file): web-domain literal \(value)")
                #expect(!value.lowercased().contains("visit app."), "\(file): web steering literal \(value)")
            }
        }
        #expect(scanned > 50)
    }

    // MARK: - Subscription screen

    @Test("no Subscription screen string steers to the web, in any state")
    func noSubscriptionStringSteers() {
        var scanned = 0
        for state in everySubscriptionDetailState() {
            for text in SubscriptionCopy.strings(for: state) {
                scanned += 1
                #expect(!Self.steers(text), "\(state): steering copy \(text)")
                #expect(!text.lowercased().contains("chapterflow.ca"), "\(state): web domain in copy \(text)")
            }
        }
        for reason in PermanentRejectionReason.allCases {
            let notice = PaywallNotice.make(.needsHelp(reason))
            for text in [notice.title, notice.message, notice.action?.title ?? ""] {
                scanned += 1
                #expect(!Self.steers(text), "needs-help steering copy \(text)")
            }
        }
        #expect(scanned > 100)
    }

    @Test("Free, ChapterFlow Free and No active subscription appear only for the server's FREE")
    func freeCopyOnlyForFree() {
        for state in everySubscriptionDetailState() where state != .free {
            let strings = SubscriptionCopy.strings(for: state)
            for forbidden in ["Free", "ChapterFlow Free", "No active subscription"] {
                #expect(!strings.contains(forbidden), "\(state) renders \(forbidden)")
            }
        }
        #expect(SubscriptionCopy.strings(for: .free).contains("ChapterFlow Free"))
    }

    @Test("the Subscription screen sources carry no web-domain literal and no steering literal")
    func subscriptionSourcesHaveNoSteeringLiterals() throws {
        let sources = Self.sourcesDirectory()
        let files = [
            "SubscriptionManagementView.swift", "SubscriptionManagementModel.swift", "PaywallModel+States.swift",
        ]
        let literal = try NSRegularExpression(pattern: #""(?:[^"\\\n]|\\.)*""#)
        var scanned = 0
        for file in files {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for match in literal.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                let value = String(text[range])
                scanned += 1
                #expect(!Self.steers(value), "\(file): steering literal \(value)")
                #expect(!value.lowercased().contains("chapterflow.ca"), "\(file): web-domain literal \(value)")
                #expect(!value.lowercased().contains("visit "), "\(file): web steering literal \(value)")
            }
        }
        #expect(scanned > 80)
    }

    private static func sourcesDirectory(file: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()   // PaywallFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // PaywallFeature package
            .appendingPathComponent("Sources/PaywallFeature")
    }
}
