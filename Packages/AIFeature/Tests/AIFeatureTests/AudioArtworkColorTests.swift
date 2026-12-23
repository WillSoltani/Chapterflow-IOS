import DesignSystem
import Models
import SwiftUI
import Testing
@testable import AIFeature

/// The player draws a book in the colour its cover has on the shelf.
@Suite("Audio artwork colour")
struct AudioArtworkColorTests {

    private static func plan(color: String?) -> AudioNarrationPlan {
        AudioNarrationPlan(
            bookId: "deep-work", chapterNumber: 1, chapterTitle: nil, bookTitle: nil,
            coverEmoji: nil, coverColor: color, segments: []
        )
    }

    @Test("a plan without a cover colour, as the route sends it, takes the book's own colour")
    func planTakesTheBooksColour() {
        #expect(Self.plan(color: nil).artworkColor == CFCoverPalette.tint(forBook: "deep-work").color)
        #expect(Self.plan(color: "#1B4332").artworkColor == Color(hex: "#1B4332"))
    }
}
