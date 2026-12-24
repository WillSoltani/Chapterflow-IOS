import Foundation
import Testing
import CoreKit
import Models
import Networking
import Persistence
@testable import PaywallFeature

// W4-DESIGN-COPY stage 2.
//
// - UnknownPlanAuthorityTests — V2-02, red-team target C (render half; the decode
//   half is ModelsTests `anUnrecognisedPlanDecodesToUnknown`). OWNER_DECISIONS §H:
//   a plan the app does not recognise is shown as unknown, never as Free. Sits
//   beside `EntitlementPlanAuthorityTests` (SubscriptionPlanAuthorityTests.swift).
// - PaywallNoticeCopyLocalizationTests — V2-04: the W2-PAYWALL notice and billing
//   copy goes through `String(localized:)`, with its approved English unchanged
//   (OWNER_DECISIONS §H, "Billing copy").
//
// The unknown-plan body is the deployed FREE body of `GET /book/me/entitlements`
// (`DeployedEntitlementBodies`, `route.ts:39-61` at `ef6f6a7ee`) with only `plan`
// changed: the deployed server sends FREE and PRO today, so an unrecognised value
// is the server-evolution case RF2 exists for.

@Suite("Unknown plan is never Free (V2-02)")
@MainActor
struct UnknownPlanAuthorityTests {

    private static let unknownBody = DeployedEntitlementBodies.free
        .replacingOccurrences(of: #""plan":"FREE""#, with: #""plan":"ENTERPRISE""#)

    /// A future plan the server already reports as active and Apple-sourced:
    /// still not a plan this client knows, so still not Pro and not Free.
    private static let unknownActiveBody = DeployedEntitlementBodies.proApple
        .replacingOccurrences(of: #""plan":"PRO""#, with: #""plan":"ENTERPRISE""#)

    private static func entitlement(_ body: String) throws -> Entitlement {
        try JSONDecoder().decode(EntitlementResponse.self, from: Data(body.utf8)).entitlement
    }

    @Test("an unknown plan yields the unknown authority and the 'Plan not confirmed' screen, never Free")
    func anUnknownPlanIsNeverShownAsFree() throws {
        for body in [Self.unknownBody, Self.unknownActiveBody] {
            let unknown = try Self.entitlement(body)
            #expect(unknown.plan == .unknown("ENTERPRISE"))

            #expect(EntitlementService.planAuthority(for: unknown) == .unknown)

            for skStatus in [PaywallFeature.SubscriptionStatus.notSubscribed, .unknown] {
                let state = SubscriptionManagementModel.computeState(entitlement: unknown, skStatus: skStatus)
                #expect(state == .unknown)
                #expect(!state.isPro)
                #expect(SubscriptionCopy.planLabel(state) == "Plan not confirmed")
                #expect(SubscriptionCopy.planLabel(state) != "ChapterFlow Free")
                #expect(!SubscriptionCopy.strings(for: state).contains("ChapterFlow Free"))
                #expect(!SubscriptionCopy.strings(for: state).contains("Free"))
            }
        }
    }

    @Test("the service turns a server's unknown plan into the unknown authority and never gates it as Pro")
    func theServiceShowsAnUnknownPlanAsUnknown() async {
        for body in [Self.unknownBody, Self.unknownActiveBody] {
            let api = MockAPIClient()
            await stubEntitlements(api, body: body)
            let store = KeyValueStore(
                defaults: UserDefaults(suiteName: "cf.unknown-plan.\(UUID().uuidString)") ?? .standard
            )
            let service = EntitlementService(
                storeKitService: ScriptedStoreKitService(),
                apiClient: api,
                store: store,
                now: { Date(timeIntervalSince1970: 1_790_000_000) }
            )

            await service.refresh()

            #expect(service.honoredEntitlement?.plan == .unknown("ENTERPRISE"))
            #expect(service.planAuthority == .unknown)
            #expect(!service.isPro)
        }
    }

    @Test("FREE and PRO keep their authorities and screen states")
    func knownPlansAreUnchanged() throws {
        let free = try Self.entitlement(DeployedEntitlementBodies.free)
        let pro = try Self.entitlement(DeployedEntitlementBodies.proApple)

        #expect(EntitlementService.planAuthority(for: free) == .free(remainingFreeStarts: 1))
        #expect(EntitlementService.planAuthority(for: pro) == .pro(isActive: true))
        #expect(EntitlementService.planAuthority(for: nil) == .unknown)
        #expect(SubscriptionManagementModel.computeState(entitlement: free, skStatus: .notSubscribed) == .free)
        #expect(SubscriptionManagementModel.computeState(entitlement: pro, skStatus: .notSubscribed) != .unknown)
    }
}

@Suite("Paywall notice copy is localized (V2-04)")
struct PaywallNoticeCopyLocalizationTests {

    /// A copy site: the declaration that opens it, and how many
    /// `String(localized:` calls its body must hold (one per string it returns),
    /// so a scan that reaches nothing cannot pass.
    private struct CopySite {
        let file: String
        let anchor: String
        let localized: Int
    }

    private static let copySites = [
        CopySite(file: "PaywallModel+States.swift", anchor: "public var title: String {", localized: 3),
        CopySite(file: "PaywallModel+States.swift", anchor: "public static func make(", localized: 12),
        CopySite(file: "VerifyFailureClassifier.swift", anchor: "public var userFacingSummary: String {", localized: 5),
        CopySite(file: "PaywallView+Sections.swift", anchor: "static func nonAppleSource(", localized: 1),
        CopySite(file: "ProSourceKind.swift", anchor: "var displayName: String {", localized: 7),
    ]

    /// A string literal handed back as copy: returned, given to `title:` or
    /// `message:`, or standing alone as an implicit return.
    private static let bareCopyLiteral = try! NSRegularExpression(
        pattern: #"(?:\breturn\s+|\btitle:\s*|\bmessage:\s*|^\s*)""#,
        options: [.anchorsMatchLines]
    )

    /// The brace-balanced body that opens on the first line containing `anchor`.
    private static func body(of anchor: String, in source: String) -> String? {
        let lines = source.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.contains(anchor) }) else { return nil }
        var depth = 0
        var opened = false
        var taken: [String] = []
        for line in lines[start...] {
            taken.append(line)
            depth += line.filter { $0 == "{" }.count
            depth -= line.filter { $0 == "}" }.count
            if line.contains("{") { opened = true }
            if opened && depth <= 0 { break }
        }
        return taken.joined(separator: "\n")
    }

    private static func bareCopyLines(in body: String) -> [String] {
        body.components(separatedBy: "\n").filter { line in
            let code = line.components(separatedBy: "//").first ?? line
            return bareCopyLiteral.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil
        }
    }

    @Test("every notice, action, rejection, already-Pro and source string goes through String(localized:)")
    func paywallNoticeCopyIsLocalized() throws {
        let sources = Self.sourcesDirectory()
        for site in Self.copySites {
            let source = try String(contentsOf: sources.appendingPathComponent(site.file), encoding: .utf8)
            let body = try #require(Self.body(of: site.anchor, in: source), "\(site.file): no `\(site.anchor)`")
            let bare = Self.bareCopyLines(in: body)
            #expect(bare.isEmpty, "\(site.file) `\(site.anchor)` returns bare literals:\n\(bare.joined(separator: "\n"))")
            let localized = body.components(separatedBy: "String(localized:").count - 1
            #expect(localized == site.localized, "\(site.file) `\(site.anchor)`: \(localized) String(localized:) sites")
        }
    }

    @Test("the scan catches a bare returned, title, message and implicit-return literal")
    func theScanCatchesBareLiterals() {
        let control = """
        var title: String {
            switch self {
            case .a: return "Check Again"
            case .b: return String(localized: "Try Again")
            }
        }
        static func make() -> Notice {
            Notice(
                title: "Waiting",
                message: "Your request was sent.",
                other: String(localized: "Fine")
            )
        }
        static func nonAppleSource(_ name: String) -> String {
            "Your Pro access comes from your \\(name)."
        }
        """
        #expect(Self.bareCopyLines(in: control).count == 4)
    }

    @Test("the approved English copy is unchanged")
    func englishCopyIsUnchanged() {
        let notices: [(kind: PaywallNotice.Kind, copy: [String?])] = [
            (.pendingApproval, ["Waiting for approval",
                                "Your request was sent for approval. Pro unlocks once it's approved.", nil]),
            (.purchaseNotConfirmed, ["Confirming your purchase",
                                     "The App Store completed your purchase, but ChapterFlow hasn't confirmed Pro for your account yet.",
                                     "Check Again"]),
            (.restoreNothingFound, ["Nothing to restore", "No previous purchase was found for this Apple Account.", nil]),
            (.restoreNotConfirmed, ["Purchase found",
                                    "We found a previous purchase, but ChapterFlow couldn't confirm it yet.", "Try Again"]),
            (.restoreFailed, ["Restore didn't finish",
                              "The App Store couldn't restore your purchases. Network down.", "Try Again"]),
            (.needsHelp(.linkedToAnotherAccount), ["Your purchase needs help",
                                                   "This App Store purchase is linked to a different ChapterFlow account. Contact support and we'll sort it out.",
                                                   "Contact Support"]),
        ]
        for (kind, copy) in notices {
            let notice = PaywallNotice.make(kind, detail: "Network down.")
            #expect([notice.title, notice.message, notice.action?.title] == copy, "\(kind)")
        }
        #expect(PaywallNotice.make(.restoreFailed).message == "The App Store couldn't restore your purchases.")

        let summaries: [PermanentRejectionReason: String] = [
            .familySharingUnsupported: "Family Sharing isn't supported for ChapterFlow Pro.",
            .linkedToAnotherAccount: "This App Store purchase is linked to a different ChapterFlow account.",
            .accountLinkUnavailable: "This App Store purchase couldn't be linked to your account.",
            .purchaseNotSupported: "This App Store purchase isn't supported by ChapterFlow.",
            .invalidTransaction: "This App Store purchase couldn't be validated.",
        ]
        #expect(summaries.count == PermanentRejectionReason.allCases.count)
        for reason in PermanentRejectionReason.allCases {
            #expect(reason.userFacingSummary == summaries[reason])
        }

        let names: [(String?, String)] = [
            ("apple", "Apple subscription"), ("stripe", "web subscription"), ("license", "license"),
            ("gift_code", "gift"), ("flow_points", "Flow Points"), ("admin", "admin grant"),
            (nil, "ChapterFlow account"),
        ]
        for (raw, name) in names {
            #expect(ProSourceKind(rawSource: raw).displayName == name)
        }
        #expect(PaywallAlreadyProCopy.nonAppleSource("license") == "Your Pro access comes from your license.")
    }

    private static func sourcesDirectory(file: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()   // PaywallFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // PaywallFeature package
            .appendingPathComponent("Sources/PaywallFeature")
    }
}
