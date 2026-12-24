import DesignSystem
import SwiftUI
import Testing
@testable import PaywallFeature

#if canImport(AppKit)
import AppKit

/// The purchase screen at large text: nothing beside the words may take their
/// room. A Mac host does not scale the fonts, so these tests compare what each
/// arrangement measures, not how large the glyphs are.
@MainActor
@Suite("Paywall — large text layout")
struct PaywallLargeTextLayoutTests {

    nonisolated private static let accessibilitySizes: [DynamicTypeSize] = [
        .accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5,
    ]

    private static func size(_ view: some View, _ type: DynamicTypeSize) -> CGSize {
        _ = NSApplication.shared
        return NSHostingView(rootView: view.dynamicTypeSize(type)).fittingSize
    }

    private static func plan(_ name: String, badges: Bool = true) -> ProductOptionRow {
        ProductOptionRow(
            info: StoreProductInfo(
                id: "plan", displayName: name, displayPrice: "$9", periodLabel: "year",
                isPopular: badges, priceDecimalValue: 9
            ),
            isSelected: true,
            savingsPercent: badges ? 53 : nil,
            onTap: {}
        )
    }

    // MARK: - Benefits

    @Test("a benefit's words have the full width at accessibility sizes", arguments: accessibilitySizes)
    func benefitSymbolStandsAboveTheText(type: DynamicTypeSize) {
        let title = "Start as many books as you like"
        let words = Self.size(Text(title).font(.cfHeadline), type)
        for subtitle in [nil, "Every book"] {
            let row = Self.size(BenefitRow(iconName: "books.vertical.fill", title: title, subtitle: subtitle), type)
            #expect(row.width == words.width, "the symbol takes \(row.width - words.width) pt from the text")
        }
    }

    @Test("a benefit's symbol stays beside its words at the standard sizes")
    func benefitSymbolStandsBesideTheText() {
        let words = Self.size(Text("Narrated Chapters").font(.cfHeadline), .large)
        let row = Self.size(BenefitRow(iconName: "headphones", title: "Narrated Chapters"), .large)
        #expect(row.width == words.width + .cfIconSmall + .cfSpacing12)
    }

    // MARK: - Plans

    @Test("a plan's name has the card's full width at accessibility sizes", arguments: accessibilitySizes)
    func planNameHasTheFullWidth(type: DynamicTypeSize) {
        let name = "ChapterFlow Pro with a rather long plan name"
        let words = Self.size(Text(name).font(.cfHeadline), type)
        let row = Self.size(Self.plan(name), type)
        #expect(row.width == words.width + 2 * .cfSpacing16)
    }

    /// The store's own plan name is long enough that two badges beside it would
    /// break it inside the word.
    @Test("badges that do not fit beside the name go under it")
    func badgesGoUnderALongName() {
        let name = "ChapterFlow Pro"
        let width = Self.size(Self.plan(name, badges: false), .large).width + .cfSpacing24
        let badges = Self.size(PlanBadges(isPopular: true, savingsPercent: 53), .large)
        let plain = Self.size(Self.plan(name, badges: false).frame(width: width), .large)
        let row = Self.size(Self.plan(name).frame(width: width), .large)
        let price = Self.size(Self.priceColumn, .large)
        let nameLine = Self.size(Text(name).font(.cfHeadline), .large)
        #expect(plain.height == max(price.height, nameLine.height) + 2 * .cfSpacing16)
        #expect(row.height == max(price.height, nameLine.height + .cfSpacing4 + badges.height) + 2 * .cfSpacing16)
    }

    @Test("badges that fit stay beside the name")
    func badgesStayBesideAShortName() {
        let badged = Self.size(Self.plan("Annual").frame(width: 353), .large)
        let plain = Self.size(Self.plan("Annual", badges: false).frame(width: 353), .large)
        #expect(badged.height == plain.height)
    }

    private static var priceColumn: some View {
        VStack(spacing: .cfSpacing2) {
            Text(verbatim: "$9").font(.cfHeadline)
            Text(verbatim: "/ year").font(.cfCaption)
        }
    }
}
#endif
