import Foundation
import Testing
@testable import CoreKit

/// OD-21 fixes the four web pages the app may link to. These tests pin the exact
/// strings, so a drift to `chapterflow.ca/legal/*` or `chapterflow.ca/account/billing`
/// (CL-048, CR2-third-party-extensions-policy-02) fails here.
@Suite("ChapterFlowWebLinks (OD-21)")
struct ChapterFlowWebLinksTests {

    @Test("terms/privacy are the OD-21 URLs")
    func termsAndPrivacy() {
        #expect(ChapterFlowWebLinks.terms.absoluteString == "https://app.chapterflow.ca/terms")
        #expect(ChapterFlowWebLinks.privacy.absoluteString == "https://app.chapterflow.ca/privacy")
    }

    @Test("support is https://app.chapterflow.ca/support")
    func support() {
        #expect(ChapterFlowWebLinks.support.absoluteString == "https://app.chapterflow.ca/support")
    }

    @Test("account billing is https://app.chapterflow.ca/account/billing")
    func accountBilling() {
        #expect(ChapterFlowWebLinks.accountBilling.absoluteString == "https://app.chapterflow.ca/account/billing")
    }

    @Test("conduct is the OD-20 Code of Conduct page, and agreement copy links only the legal pages")
    func conductAndAgreementCopyLinks() throws {
        #expect(ChapterFlowWebLinks.conduct.absoluteString == "https://app.chapterflow.ca/legal/conduct")
        #expect(ChapterFlowWebLinks.conduct.scheme == "https")
        #expect(ChapterFlowWebLinks.conduct.host == "app.chapterflow.ca")

        let copy = try AttributedString(
            markdown: "Agree to the [Terms of Service](terms), the [Code of Conduct](conduct) and [this](elsewhere)."
        )
        let resolved = ChapterFlowWebLinks.resolvingLegalLinks(in: copy)
        let links = resolved.runs.compactMap { run in run.link.map { (String(resolved[run.range].characters), $0) } }
        #expect(links.map(\.0) == ["Terms of Service", "Code of Conduct"])
        #expect(links.map(\.1) == [ChapterFlowWebLinks.terms, ChapterFlowWebLinks.conduct])
        #expect(String(resolved.characters) == String(copy.characters), "only the link targets change")
    }

    @Test("every link is https on the web-app host, never the marketing domain")
    func everyLinkIsOnTheAppHost() {
        let all = [
            ChapterFlowWebLinks.terms,
            ChapterFlowWebLinks.privacy,
            ChapterFlowWebLinks.support,
            ChapterFlowWebLinks.accountBilling,
        ]
        for url in all {
            #expect(url.scheme == "https")
            #expect(url.host == "app.chapterflow.ca")
            #expect(url.query == nil)
            #expect(url.fragment == nil)
        }
        #expect(Set(all).count == 4)
    }
}
