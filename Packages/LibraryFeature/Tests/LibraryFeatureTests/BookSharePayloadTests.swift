import Foundation
import Testing
@testable import LibraryFeature

/// CL-131 — what a shared book carries, and that every share site carries it.
///
/// The link is the web catalog searched for the title (`app/books/page.tsx` at
/// backend `f6c776d`, :43, mints `/books?q=`), because a recipient without the
/// app cannot open a `chapterflow://` URL. Red-team I: point any share site
/// back at `chapterflow://book/…` and the call-site scan below goes red.
@Suite("Book share payload (CL-131)")
struct BookSharePayloadTests {

    @Test("The payload is an https link to the web catalog searched for the title, with the author")
    func payloadShape() throws {
        let payload = try #require(BookSharePayload(title: "Atomic Habits", author: "James Clear"))
        #expect(payload.url.absoluteString == "https://app.chapterflow.ca/books?q=Atomic%20Habits")
        #expect(payload.url.scheme == "https")
        #expect(payload.url.host == "app.chapterflow.ca")
        #expect(payload.url.path == "/books")
        #expect(payload.message == "Atomic Habits by James Clear")
        #expect(payload.title == "Atomic Habits")
    }

    @Test(
        "A title with &, #, ?, =, + or spaces stays ONE value of q, unchanged",
        arguments: ["Rich Dad & Poor Dad", "Book #1", "Why? Because", "A = B + C", "  Spaced  Out  "]
    )
    func titleStaysOneQueryValue(title: String) throws {
        let payload = try #require(BookSharePayload(title: title, author: "Someone"))
        let components = try #require(URLComponents(url: payload.url, resolvingAgainstBaseURL: false))
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(components.queryItems == [URLQueryItem(name: "q", value: trimmed)])
        #expect(components.fragment == nil, "a # in the title must not become a fragment")
        #expect(components.path == "/books")
        #expect(components.host == "app.chapterflow.ca")
    }

    @Test("Never only a chapterflow:// URL, never pricing or purchase, never a 'public' claim")
    func neverAppOnlyOrPricing() throws {
        let payload = try #require(BookSharePayload(title: "Deep Work", author: "Cal Newport"))
        #expect(payload.url.scheme != "chapterflow")
        for word in ["pricing", "purchase", "checkout", "billing", "subscribe"] {
            #expect(!payload.url.absoluteString.lowercased().contains(word))
            #expect(!payload.message.lowercased().contains(word))
        }
        for claim in ["public", "anyone", "free to read"] {
            #expect(!payload.message.lowercased().contains(claim))
        }
    }

    @Test("No title, no payload; no author, the title alone")
    func degenerateInputs() throws {
        #expect(BookSharePayload(title: "   ", author: "A") == nil)
        #expect(BookSharePayload(title: "", author: "A") == nil)
        let payload = try #require(BookSharePayload(title: "Solo", author: " "))
        #expect(payload.message == "Solo")
    }

    // MARK: - Every share site uses the one builder

    /// Reads every Swift source of the package. Refuses a scan that read nothing.
    static func librarySources() throws -> [String: String] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LibraryFeatureTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // LibraryFeature
            .appendingPathComponent("Sources/LibraryFeature")
        var sources: [String: String] = [:]
        let walker = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let url as URL in walker where url.pathExtension == "swift" {
            sources[url.lastPathComponent] = try String(contentsOf: url, encoding: .utf8)
        }
        return sources
    }

    @Test("Every share site shares through BookSharePayload; only the builder constructs a ShareLink")
    func everyShareSiteUsesTheBuilder() throws {
        let sources = try Self.librarySources()
        #expect(sources.count > 50, "the scan read \(sources.count) files: a scan that read nothing proves nothing")

        // A bare `ShareLink(` — `BookShareLink(` is the builder's own control.
        let shareLinkFiles = sources.filter {
            $0.value.replacingOccurrences(of: "BookShareLink(", with: "").contains("ShareLink(")
        }.keys.sorted()
        #expect(shareLinkFiles == ["BookSharePayload.swift"], "ShareLink constructed outside the builder: \(shareLinkFiles)")

        for site in ["BookDetailView+Support.swift", "BookCardView.swift", "ShelfCoverCard.swift"] {
            let source = try #require(sources[site], "\(site) not found")
            #expect(source.contains("BookShareLink(payload:"), "\(site) does not share through the builder")
            #expect(source.contains("BookSharePayload(title:"), "\(site) does not build the payload")
        }
        // Drag-and-drop keeps the app URL; it is not a share payload.
        for site in ["BookCardView.swift", "ShelfCoverCard.swift"] {
            #expect(sources[site]?.contains(".draggable(bookURL)") == true, "\(site) drag URL changed")
        }
    }
}
