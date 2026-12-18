import Testing
import Foundation
@testable import RichNotificationCore

/// The privacy gate: which media URLs the extension is allowed to contact at all.
@Suite("RichMedia — URL policy")
struct RichMediaURLPolicyTests {

    private func refusal(_ raw: String, budget: RichMediaBudget = .standard) throws -> RichMediaRefusal? {
        let url = try #require(URL(string: raw))
        return RichMediaURLPolicy.refusal(for: url, budget: budget)
    }

    // MARK: - Allowed

    @Test("first-party hosts are allowed", arguments: [
        "https://chapterflow.ca/media/badge.png",
        "https://cdn.chapterflow.ca/badges/first.png",
        "https://a.b.cdn.chapterflow.ca/badges/first.png",
        "https://CDN.CHAPTERFLOW.CA/badges/first.png",
        "https://cdn.chapterflow.ca:443/badges/first.png",
    ])
    func allowsFirstPartyHosts(raw: String) throws {
        #expect(try refusal(raw) == nil)
    }

    // MARK: - Third-party hosts

    @Test("third-party hosts are refused — a fetch would disclose reading behaviour", arguments: [
        "https://tracker.example.com/pixel.png",
        "https://cdn.chapterflow.com/badges/first.png",
        "https://notchapterflow.ca/badges/first.png",
        "https://chapterflow.ca.attacker.example/badges/first.png",
        "https://evil.example/?u=https://cdn.chapterflow.ca/x.png",
        "https://192.0.2.10/badge.png",
    ])
    func refusesThirdPartyHosts(raw: String) throws {
        #expect(try refusal(raw) == .hostNotAllowed)
    }

    @Test("a URL with no host at all is refused")
    func refusesHostlessURL() throws {
        #expect(try refusal("https:///badge.png") == .hostNotAllowed)
    }

    // MARK: - Scheme and credentials

    @Test("non-HTTPS schemes are refused", arguments: [
        "http://cdn.chapterflow.ca/badge.png",
        "ftp://cdn.chapterflow.ca/badge.png",
        "file:///etc/passwd",
        "chapterflow://cdn.chapterflow.ca/badge.png",
    ])
    func refusesNonHTTPS(raw: String) throws {
        #expect(try refusal(raw) == .insecureScheme)
    }

    @Test("URL-embedded credentials are refused, not forwarded", arguments: [
        "https://user:secret@cdn.chapterflow.ca/badge.png",
        "https://user@cdn.chapterflow.ca/badge.png",
    ])
    func refusesEmbeddedCredentials(raw: String) throws {
        #expect(try refusal(raw) == .embeddedCredentials)
    }

    @Test("credential refusal outranks host refusal so credentials are never resolved")
    func credentialRefusalOutranksHost() throws {
        #expect(try refusal("https://user:secret@tracker.example.com/pixel.png") == .embeddedCredentials)
    }

    // MARK: - Ports

    @Test("a non-default port is refused")
    func refusesNonDefaultPort() throws {
        #expect(try refusal("https://cdn.chapterflow.ca:8443/badge.png") == .nonDefaultPort)
    }

    // MARK: - Host matching rules

    @Test("host matching is exact-or-subdomain, case-insensitive, trailing dot tolerated")
    func hostMatchingRules() {
        let budget = RichMediaBudget.standard
        #expect(budget.allowsHost("chapterflow.ca"))
        #expect(budget.allowsHost("CDN.ChapterFlow.CA"))
        #expect(budget.allowsHost("cdn.chapterflow.ca."))
        #expect(budget.allowsHost("xchapterflow.ca") == false)
        #expect(budget.allowsHost("chapterflow.ca.evil.test") == false)
        #expect(budget.allowsHost("") == false)
        #expect(budget.allowsHost(nil) == false)
        #expect(budget.allowsHost(".") == false)
    }
}
