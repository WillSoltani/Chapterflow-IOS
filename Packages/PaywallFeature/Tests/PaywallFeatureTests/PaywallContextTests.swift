import Foundation
import Testing
@testable import PaywallFeature

@Suite("PaywallContext")
struct PaywallContextTests {

    // MARK: - Headline

    @Test("bookDetail headline includes book title")
    func bookDetailHeadline() {
        let ctx = PaywallContext.bookDetail(bookTitle: "Atomic Habits")
        #expect(ctx.headline == "Unlock \"Atomic Habits\"")
    }

    @Test("lockedFeature headline includes feature name")
    func lockedFeatureHeadline() {
        let ctx = PaywallContext.lockedFeature(featureName: "Narrated Chapters")
        #expect(ctx.headline == "Unlock Narrated Chapters")
    }

    @Test("settings headline is ChapterFlow Pro")
    func settingsHeadline() {
        #expect(PaywallContext.settings.headline == "ChapterFlow Pro")
    }

    // MARK: - Subtitle

    @Test("bookDetail subtitle mentions unlimited books")
    func bookDetailSubtitle() {
        let ctx = PaywallContext.bookDetail(bookTitle: "X")
        #expect(ctx.subtitle == "With Pro, you can start as many books as you like.")
        #expect(!ctx.subtitle.contains("every feature"), "most features are free")
    }

    // MARK: - Built-in benefits

    /// The built-in list shows when the server sent none, so it may name only
    /// what the server really keeps for Pro: books past the free limit, narrated
    /// chapters, and a higher daily number of questions.
    @Test("the built-in benefits are the three things only Pro has")
    func builtInBenefitsAreProOnly() {
        #expect(ProBenefit.allCases == [.unlimitedBooks, .narration, .moreQuestions])
        #expect(ProBenefit.allCases.map(\.title) == ["Unlimited Books", "Narrated Chapters", "More Questions"])
        #expect(ProBenefit.allCases.map(\.subtitle) == [
            "Start as many books as you like",
            "Listen to chapters that have narration",
            "A higher daily limit in Ask the Book"
        ])
    }

    @Test("no built-in benefit sells what free readers already have, or states a number the server may change")
    func builtInBenefitsSellNothingFree() {
        for benefit in ProBenefit.allCases {
            let words = "\(benefit.title) \(benefit.subtitle)".lowercased()
            for free in ["highlight", "note", "export", "quiz", "offline", "internet"] {
                #expect(!words.contains(free), "\(benefit) sells \(free)")
            }
            #expect(words.rangeOfCharacter(from: .decimalDigits) == nil)
        }
    }

    /// The text after a purchase promises what Pro really adds.
    @Test("the purchase confirmation names the subscription and the books, not everything")
    func purchaseConfirmation() {
        #expect(PaywallPurchasedCopy.message == "Your subscription is active. Start any book you like.")
        #expect(!PaywallPurchasedCopy.message.lowercased().contains("unlimited"))
    }

    @Test("lockedFeature subtitle mentions Pro members")
    func lockedFeatureSubtitle() {
        let ctx = PaywallContext.lockedFeature(featureName: "X")
        #expect(ctx.subtitle.lowercased().contains("pro"))
    }

    @Test("settings subtitle is non-empty")
    func settingsSubtitle() {
        #expect(!PaywallContext.settings.subtitle.isEmpty)
    }

    // MARK: - Analytics source

    @Test("bookDetail analyticsSource is book_detail")
    func bookDetailAnalyticsSource() {
        #expect(PaywallContext.bookDetail(bookTitle: "X").analyticsSource == "book_detail")
    }

    @Test("lockedFeature analyticsSource is locked_feature")
    func lockedFeatureAnalyticsSource() {
        #expect(PaywallContext.lockedFeature(featureName: "X").analyticsSource == "locked_feature")
    }

    @Test("settings analyticsSource is settings")
    func settingsAnalyticsSource() {
        #expect(PaywallContext.settings.analyticsSource == "settings")
    }

    // MARK: - Equatable

    @Test("same bookDetail contexts are equal")
    func bookDetailEquality() {
        #expect(
            PaywallContext.bookDetail(bookTitle: "A") ==
            PaywallContext.bookDetail(bookTitle: "A")
        )
    }

    @Test("different bookDetail contexts are not equal")
    func bookDetailInequality() {
        #expect(
            PaywallContext.bookDetail(bookTitle: "A") !=
            PaywallContext.bookDetail(bookTitle: "B")
        )
    }

    @Test("settings equals settings")
    func settingsEquality() {
        #expect(PaywallContext.settings == PaywallContext.settings)
    }
}
