import Foundation
import SwiftUI
import CoreKit

/// What ChapterFlow shares when a reader shares a book — the one builder every
/// share site in this package uses (Book Detail's toolbar, and the context menus
/// of ``BookCardView`` and ``ShelfCoverCard``).
///
/// The link is the web catalog searched for the book's title,
/// `https://app.chapterflow.ca/books?q=<title>` (host: `DeepLink.webAppDomain`;
/// the page is minted by the backend's `app/books/page.tsx`). A recipient
/// without the app can open an https link; a `chapterflow://` URL opens nothing
/// for them, so the payload is never only that. It never points at pricing or
/// purchase (OD-11).
///
/// The copy makes no claim about who can open the link: the web signs in every
/// visitor to a path under `/book` first, `/books` included.
public struct BookSharePayload: Equatable, Sendable {

    /// The book's title, as the manifest or catalog item carries it.
    public let title: String
    /// The book's author.
    public let author: String
    /// The https link a recipient opens.
    public let url: URL

    /// `nil` when there is no title to share: a link that searches the catalog
    /// for nothing names no book.
    public init?(title: String, author: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = Self.webURL(forTitle: trimmed) else { return nil }
        self.title = trimmed
        self.author = author.trimmingCharacters(in: .whitespacesAndNewlines)
        self.url = url
    }

    /// The message that travels with the link: the title, and the author when
    /// one is known.
    public var message: String {
        author.isEmpty ? title : "\(title) by \(author)"
    }

    /// The characters a query value may carry unescaped: RFC 3986's unreserved
    /// set. Everything else — `&`, `=`, `+`, `#`, `?`, `/`, a space — is
    /// percent-encoded, so a title stays ONE value of `q` whatever it contains
    /// (`URLComponents.queryItems` leaves `&`, `=` and `+` alone, which would
    /// split or rewrite "Rich Dad & Poor Dad").
    static let queryValueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// `https://<DeepLink.webAppDomain>/books?q=<percent-encoded title>`.
    static func webURL(forTitle title: String) -> URL? {
        guard let query = title.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) else {
            return nil
        }
        return URL(string: "https://\(DeepLink.webAppDomain)/books?q=\(query)")
    }
}

/// The share control every site uses: a `ShareLink` carrying the payload's
/// https link, with the title as subject and preview and the payload's message.
/// A `ShareLink` presents the system sheet itself — anchored on iPad — so one tap
/// shares, with no presentation state of its own to get wrong.
struct BookShareLink<ShareLabel: View>: View {
    let payload: BookSharePayload
    @ViewBuilder let label: () -> ShareLabel

    var body: some View {
        ShareLink(
            item: payload.url,
            subject: Text(payload.title),
            message: Text(payload.message),
            preview: SharePreview(payload.title),
            label: label
        )
    }
}
