import Testing
import Foundation
@testable import CoreKit

@Suite("DeepLink — custom scheme")
struct DeepLinkTests {
    private func link(_ string: String) -> DeepLink? {
        guard let url = URL(string: string) else { return nil }
        return DeepLink(url: url)
    }

    @Test("parses a book link")
    func book() {
        #expect(link("chapterflow://book/abc123") == .book(id: "abc123"))
    }

    @Test("parses a chapter link")
    func chapter() {
        #expect(link("chapterflow://book/abc123/chapter/4") == .chapter(bookId: "abc123", chapter: 4))
    }

    @Test("parses a pairing acceptance link")
    func pairAccept() {
        #expect(link("chapterflow://pair/accept/XYZ") == .pairAccept(code: "XYZ"))
    }

    /// OD-11 removed in-app gift redemption: a gift link, custom scheme or
    /// Universal Link on either domain, names no destination (W1 invariant 17).
    @Test("gift links parse as .unknown", arguments: [
        "chapterflow://gift/GIFT99",
        "https://app.chapterflow.ca/gift/GIFTCODE",
        "https://chapterflow.ca/gift/GIFTCODE",
    ])
    func giftLinksParseAsUnknown(_ string: String) throws {
        let url = try #require(URL(string: string))
        #expect(DeepLink(url: url) == .unknown(url))
    }

    /// OD-11 cut referrals: a referral link names no destination either.
    @Test("referral links parse as .unknown", arguments: [
        "chapterflow://ref/ALICE42",
        "https://app.chapterflow.ca/ref/ALICE42",
        "https://chapterflow.ca/ref/ALICE42",
    ])
    func referralLinksParseAsUnknown(_ string: String) throws {
        let url = try #require(URL(string: string))
        #expect(DeepLink(url: url) == .unknown(url))
    }

    @Test("referral link with missing code resolves to .unknown")
    func referralMissingCode() {
        let url = URL(string: "chapterflow://ref")!
        #expect(link("chapterflow://ref") == .unknown(url))
    }

    @Test("parses the review link")
    func review() {
        #expect(link("chapterflow://review") == .review)
    }

    @Test("parses the paywall link")
    func paywall() {
        #expect(link("chapterflow://paywall") == .paywall)
    }

    @Test("parses a journey link")
    func journey() {
        #expect(link("chapterflow://journey/j-summer-reads") == .journey(id: "j-summer-reads"))
    }

    @Test("journey link without id resolves to .unknown")
    func journeyMissingId() {
        let url = URL(string: "chapterflow://journey")!
        #expect(link("chapterflow://journey") == .unknown(url))
    }

    @Test("parses an event link")
    func event() {
        #expect(link("chapterflow://event/ev-2024-nov") == .event(id: "ev-2024-nov"))
    }

    @Test("event link without id resolves to .unknown")
    func eventMissingId() {
        let url = URL(string: "chapterflow://event")!
        #expect(link("chapterflow://event") == .unknown(url))
    }

    @Test("recognized scheme but unknown path resolves to .unknown")
    func unknownPath() {
        let url = URL(string: "chapterflow://something/weird")!
        #expect(link("chapterflow://something/weird") == .unknown(url))
    }

    @Test("a non-numeric chapter is inert")
    func nonNumericChapter() {
        let url = URL(string: "chapterflow://book/abc/chapter/notanumber")!
        #expect(link(url.absoluteString) == .unknown(url))
    }

    @Test(
        "malformed exact routes are inert",
        arguments: [
            "chapterflow://book/abc/chapter",
            "chapterflow://book/abc/chapter/0",
            "chapterflow://book/abc/chapter/-1",
            "chapterflow://book/abc/chapter/2/extra",
            "chapterflow://pair/accept/CODE/extra",
            "chapterflow://gift/CODE/extra",
            "chapterflow://ref/CODE/extra",
            "chapterflow://review/extra",
            "chapterflow://paywall/extra",
            "chapterflow://notifications/extra",
        ]
    )
    func malformedExactRoute(urlString: String) {
        let url = URL(string: urlString)!
        #expect(link(urlString) == .unknown(url))
    }

    @Test("foreign schemes are rejected")
    func foreignScheme() {
        #expect(link("https://example.com/book/1") == nil)
    }

    @Test("parses the library link")
    func library() {
        #expect(link("chapterflow://library") == .library)
    }

    @Test("parses the profile link")
    func profile() {
        #expect(link("chapterflow://profile") == .profile)
    }

    @Test("parses profile with sub-path as .profile")
    func profileSubPath() {
        #expect(link("chapterflow://profile/badges") == .profile)
    }

    @Test("parses the engagement link")
    func engagement() {
        #expect(link("chapterflow://engagement") == .engagement)
    }

    @Test("parses the notifications link")
    func notifications() {
        #expect(link("chapterflow://notifications") == .notifications)
    }
}

// MARK: - Universal Links (https://app.chapterflow.ca/...)

@Suite("DeepLink — Universal Links (app.chapterflow.ca)")
struct DeepLinkAppDomainTests {
    private func link(_ string: String) -> DeepLink? {
        guard let url = URL(string: string) else { return nil }
        return DeepLink(url: url)
    }

    @Test("UL app-domain: book")
    func bookUniversalLink() {
        #expect(link("https://app.chapterflow.ca/book/abc123") == .book(id: "abc123"))
    }

    @Test("UL app-domain: chapter")
    func chapterUniversalLink() {
        #expect(link("https://app.chapterflow.ca/book/abc123/chapter/4") == .chapter(bookId: "abc123", chapter: 4))
    }

    @Test("UL app-domain: pair accept")
    func pairAcceptUniversalLink() {
        #expect(link("https://app.chapterflow.ca/pair/accept/XYZ") == .pairAccept(code: "XYZ"))
    }

    @Test("UL app-domain: review")
    func reviewUniversalLink() {
        #expect(link("https://app.chapterflow.ca/review") == .review)
    }

    @Test("UL app-domain: paywall")
    func paywallUniversalLink() {
        #expect(link("https://app.chapterflow.ca/paywall") == .paywall)
    }

    @Test("UL app-domain: journey")
    func journeyUniversalLink() {
        #expect(link("https://app.chapterflow.ca/journey/j-summer-reads") == .journey(id: "j-summer-reads"))
    }

    @Test("UL app-domain: event")
    func eventUniversalLink() {
        #expect(link("https://app.chapterflow.ca/event/ev-2024-nov") == .event(id: "ev-2024-nov"))
    }

    @Test("UL app-domain: library")
    func libraryUniversalLink() {
        #expect(link("https://app.chapterflow.ca/library") == .library)
    }

    @Test("UL app-domain: profile")
    func profileUniversalLink() {
        #expect(link("https://app.chapterflow.ca/profile") == .profile)
    }

    @Test("UL app-domain: profile sub-path treated as .profile")
    func profileSubPathUniversalLink() {
        #expect(link("https://app.chapterflow.ca/profile/badges") == .profile)
    }

    @Test("UL app-domain: engagement")
    func engagementUniversalLink() {
        #expect(link("https://app.chapterflow.ca/engagement") == .engagement)
    }

    @Test("UL app-domain: notifications")
    func notificationsUniversalLink() {
        #expect(link("https://app.chapterflow.ca/notifications") == .notifications)
    }

    @Test("UL app-domain: unknown path resolves to .unknown")
    func unknownPathUniversalLink() {
        let url = URL(string: "https://app.chapterflow.ca/some/unknown/path")!
        #expect(link("https://app.chapterflow.ca/some/unknown/path") == .unknown(url))
    }

    @Test("UL app-domain: non-numeric chapter is inert")
    func nonNumericChapterUniversalLink() {
        let url = URL(string: "https://app.chapterflow.ca/book/abc/chapter/nan")!
        #expect(link(url.absoluteString) == .unknown(url))
    }
}

// MARK: - Universal Links (https://chapterflow.ca/...)

@Suite("DeepLink — Universal Links (chapterflow.ca root domain)")
struct DeepLinkRootDomainTests {
    private func link(_ string: String) -> DeepLink? {
        guard let url = URL(string: string) else { return nil }
        return DeepLink(url: url)
    }

    @Test("UL root-domain: book parses identically to app-domain")
    func bookRootDomain() {
        #expect(link("https://chapterflow.ca/book/abc123") == .book(id: "abc123"))
    }

    @Test("UL root-domain: chapter parses identically to app-domain")
    func chapterRootDomain() {
        #expect(link("https://chapterflow.ca/book/abc123/chapter/4") == .chapter(bookId: "abc123", chapter: 4))
    }

    @Test("UL root-domain: pair accept")
    func pairAcceptRootDomain() {
        #expect(link("https://chapterflow.ca/pair/accept/XYZ") == .pairAccept(code: "XYZ"))
    }

    @Test("UL root-domain: review")
    func reviewRootDomain() {
        #expect(link("https://chapterflow.ca/review") == .review)
    }

    @Test("UL root-domain: paywall")
    func paywallRootDomain() {
        #expect(link("https://chapterflow.ca/paywall") == .paywall)
    }
}

// MARK: - Rejection cases

@Suite("DeepLink — rejection cases")
struct DeepLinkRejectionTests {
    private func link(_ string: String) -> DeepLink? {
        guard let url = URL(string: string) else { return nil }
        return DeepLink(url: url)
    }

    @Test("wrong domain is rejected")
    func wrongDomainRejected() {
        #expect(link("https://evil.com/book/1") == nil)
    }

    @Test("http (not https) is rejected for UL domains")
    func httpRejected() {
        #expect(link("http://app.chapterflow.ca/book/1") == nil)
    }

    @Test("chapterflow.app is not our domain and is rejected")
    func wrongAppDomainRejected() {
        #expect(link("https://chapterflow.app/book/1") == nil)
    }

    @Test("scheme constant is 'chapterflow'")
    func schemeConstant() {
        #expect(DeepLink.scheme == "chapterflow")
    }

    @Test("universalLinkDomains contains both live domains")
    func domainsConstant() {
        #expect(DeepLink.universalLinkDomains.contains("chapterflow.ca"))
        #expect(DeepLink.universalLinkDomains.contains("app.chapterflow.ca"))
    }

    @Test("webAppDomain is app.chapterflow.ca")
    func webAppDomainConstant() {
        #expect(DeepLink.webAppDomain == "app.chapterflow.ca")
    }
}

// MARK: - The server's route vocabulary (CL-057)

/// RED PROOF (base fcb766b, ~/cf-wt/_scratch/W2-SURFACES/red/CL-057.txt): the
/// parser had no `progress`, `journeys`, `events`, `commitments`, `scenarios`,
/// `partner` or `home` root, so every engagement push route parsed to
/// `.unknown` and the reader landed wherever the app already was.
///
/// Each row is a route the backend emits (`docs/ios/PUSH-CONTRACT.md` §5 and
/// the id-less hubs `_lib/push-payload-core.ts` `routeSpecFor` :95-258 degrades
/// to when a metadata id is absent, @ backend ef6f6a7ee).
@Suite("DeepLink — server push routes")
struct DeepLinkServerRouteTests {

    static let serverRoutes: [(String, DeepLink)] = [
        // PUSH-CONTRACT.md §5, every row.
        ("chapterflow://home", .home),
        ("chapterflow://library", .library),
        ("chapterflow://notifications", .notifications),
        ("chapterflow://progress", .progress),
        ("chapterflow://progress/streak", .streak),
        ("chapterflow://progress/tier", .tier),
        ("chapterflow://progress/achievements", .achievements),
        ("chapterflow://journeys/j-habits", .journey(id: "j-habits")),
        ("chapterflow://events/ev-autumn", .event(id: "ev-autumn")),
        ("chapterflow://partner", .partner),
        ("chapterflow://commitments/c-123", .commitment(id: "c-123")),
        ("chapterflow://scenarios/4f0c9a", .scenario(id: "4f0c9a")),
        // routeSpecFor hubs (metadata id absent).
        ("chapterflow://events", .events),
        ("chapterflow://commitments", .commitments),
        ("chapterflow://scenarios", .scenarios),
    ]

    @Test("every server push route parses to its exact destination", arguments: serverRoutes)
    func serverPushRoutesParseToExactDestinations(_ route: String, _ expected: DeepLink) throws {
        let url = try #require(URL(string: route))
        #expect(DeepLink(url: url) == expected, "\(route)")
    }

    @Test("a malformed server route names no destination", arguments: [
        "chapterflow://progress/badges",
        "chapterflow://progress/tier/extra",
        "chapterflow://journeys",
        "chapterflow://events/ev-1/progress",
        "chapterflow://home/feed",
        "chapterflow://partner/u-1",
    ])
    func malformedServerRouteIsUnknown(_ route: String) throws {
        let url = try #require(URL(string: route))
        #expect(DeepLink(url: url) == .unknown(url))
    }

    /// The new rows are custom-scheme only: no Universal Link path is added
    /// (the AASA claims `/pair/accept/*` and `/review` alone).
    @Test("server routes add no Universal Link destination", arguments: [
        "https://app.chapterflow.ca/progress/tier",
        "https://app.chapterflow.ca/home",
        "https://chapterflow.ca/journeys/j-habits",
        "https://app.chapterflow.ca/commitments/c-1",
        "https://app.chapterflow.ca/partner",
    ])
    func serverRoutesAreCustomSchemeOnly(_ string: String) throws {
        let url = try #require(URL(string: string))
        #expect(DeepLink(url: url) == .unknown(url))
    }
}

// MARK: - W6-WIRE-SAFETY (V2-08 web grammar, CL-061 route values). Additions only.

/// The web-minted forms parse (V2-08): `/pair/{code}` (`app/pair/[code]`) and
/// `/book/library/{bookId}[/chapter/{n}]` (`app/book/library/[bookId]`), and the
/// web's own `/book/<page>` names are never a book id.
@Suite("DeepLink — web grammar")
struct DeepLinkWebGrammarTests {
    private func link(_ string: String) throws -> DeepLink? {
        DeepLink(url: try #require(URL(string: string)))
    }

    @Test("/pair/{code} parses to .pairAccept", arguments: [
        "chapterflow://pair/AB2C3D4E",
        "https://app.chapterflow.ca/pair/AB2C3D4E",
        "https://chapterflow.ca/pair/AB2C3D4E",
    ])
    func pairCodeParses(_ string: String) throws {
        #expect(try link(string) == .pairAccept(code: "AB2C3D4E"))
    }

    @Test("/book/library/{id} parses to .book", arguments: [
        "chapterflow://book/library/atomic-habits",
        "https://app.chapterflow.ca/book/library/atomic-habits",
        "https://chapterflow.ca/book/library/atomic-habits",
    ])
    func libraryBookParses(_ string: String) throws {
        #expect(try link(string) == .book(id: "atomic-habits"))
    }

    @Test("/book/library/{id}/chapter/{n} parses to .chapter", arguments: [
        "chapterflow://book/library/atomic-habits/chapter/3",
        "https://app.chapterflow.ca/book/library/atomic-habits/chapter/3",
    ])
    func libraryChapterParses(_ string: String) throws {
        #expect(try link(string) == .chapter(bookId: "atomic-habits", chapter: 3))
    }

    @Test("/book/library is the library, not a book named library", arguments: [
        "chapterflow://book/library",
        "https://app.chapterflow.ca/book/library",
    ])
    func bookLibraryIsNotABook(_ string: String) throws {
        #expect(try link(string) != .book(id: "library"))
        #expect(try link(string) == .library)
    }

    @Test("library, home and settings are never ids", arguments: [
        "chapterflow://book/home",
        "chapterflow://book/settings",
        "https://app.chapterflow.ca/book/home",
        "chapterflow://book/library/library",
        "chapterflow://book/library/home",
        "chapterflow://book/library/settings/chapter/2",
        "chapterflow://book/home/chapter/1",
    ])
    func reservedWordsAreNeverIds(_ string: String) throws {
        let url = try #require(URL(string: string))
        #expect(DeepLink(url: url) == .unknown(url))
    }

    @Test("malformed web-grammar forms are inert", arguments: [
        "chapterflow://book/library/atomic-habits/chapter",
        "chapterflow://book/library/atomic-habits/chapter/0",
        "chapterflow://book/library/atomic-habits/chapter/2/extra",
        "chapterflow://pair/accept",
        "chapterflow://pair/AB2C3D4E/extra",
    ])
    func malformedWebGrammarIsUnknown(_ string: String) throws {
        let url = try #require(URL(string: string))
        #expect(DeepLink(url: url) == .unknown(url))
    }

    @Test("existing forms keep working")
    func existingFormsKeepWorking() throws {
        #expect(try link("chapterflow://pair/accept/XYZ") == .pairAccept(code: "XYZ"))
        #expect(try link("chapterflow://book/atomic-habits") == .book(id: "atomic-habits"))
        #expect(try link("chapterflow://book/atomic-habits/chapter/2") == .chapter(bookId: "atomic-habits", chapter: 2))
    }
}

/// CL-061: every value a link carries passes ``RouteValue`` on its DECODED form;
/// a value that fails parses to `.unknown` and names nothing.
@Suite("DeepLink — route values")
struct DeepLinkRouteValueParsingTests {
    static let badValues = [
        "abc%3Fx%3D1", "a%2Fb", "%2e%2e", "..", ".", "a%23b", "a%25b", "a%5Cb", "a%20b", "a%01b", "a%7Fb",
        "caf%C3%A9", String(repeating: "a", count: 129),
    ]

    @Test("a book link whose id fails validation is unknown", arguments: badValues)
    func badBookIdIsUnknown(_ value: String) throws {
        for form in ["chapterflow://book/\(value)", "https://app.chapterflow.ca/book/\(value)",
                     "chapterflow://book/\(value)/chapter/2", "chapterflow://book/library/\(value)"] {
            let url = try #require(URL(string: form))
            #expect(DeepLink(url: url) == .unknown(url), "\(form)")
        }
    }

    @Test("an id link whose value fails validation is unknown", arguments: badValues)
    func badItemIdIsUnknown(_ value: String) throws {
        for form in ["chapterflow://pair/accept/\(value)", "chapterflow://pair/\(value)", "chapterflow://journey/\(value)",
                     "chapterflow://event/\(value)", "chapterflow://journeys/\(value)", "chapterflow://events/\(value)",
                     "chapterflow://commitments/\(value)", "chapterflow://scenarios/\(value)"] {
            let url = try #require(URL(string: form))
            #expect(DeepLink(url: url) == .unknown(url), "\(form)")
        }
    }

    @Test("a 128-character id is accepted; legitimate ids are unchanged")
    func boundaryAndLegitimateValues() throws {
        let max = String(repeating: "a", count: 128)
        #expect(DeepLink(url: try #require(URL(string: "chapterflow://book/\(max)"))) == .book(id: max))
        for value in ["atomic-habits", "AB2C3D4E", "3f1c2b9a-4d5e-4f60-8a7b-9c0d1e2f3a4b", "j_habits~x"] {
            #expect(DeepLink(url: try #require(URL(string: "chapterflow://book/\(value)"))) == .book(id: value))
            #expect(DeepLink(url: try #require(URL(string: "chapterflow://journeys/\(value)"))) == .journey(id: value))
        }
    }

    @Test("RouteValue applies the same base rules to every kind", arguments: RouteValue.Kind.allCases)
    func everyKindRejectsTheBaseSet(_ kind: RouteValue.Kind) {
        for bad in ["", ".", "..", "a/b", "a?b", "a#b", "a%b", "a\\b", "a b", "a\tb", "a\nb", "a\u{0}b", "a\u{7F}b",
                    "caf\u{e9}", "\u{FF0F}", String(repeating: "x", count: 129)] {
            #expect(!RouteValue.isValid(bad, as: kind), "\(kind) accepted \(bad.debugDescription)")
        }
        for good in ["a", "..a", "a.b", "atomic-habits", "AB2C3D4E", "j_habits~x", String(repeating: "x", count: 128)] {
            #expect(RouteValue.isValid(good, as: kind), "\(kind) refused \(good)")
        }
    }

    @Test("a book id is never a reserved web page name; a chapter is positive")
    func bookReservedWordsAndChapters() {
        for word in ["library", "home", "settings"] {
            #expect(!RouteValue.isValid(word, as: .bookId))
            #expect(RouteValue.isValid(word, as: .journeyId))
        }
        #expect(RouteValue.isValidChapter(1))
        #expect(!RouteValue.isValidChapter(0))
        #expect(!RouteValue.isValidChapter(-3))
    }
}
