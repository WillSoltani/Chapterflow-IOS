import SwiftUI
import Testing
import DesignSystem
@testable import LibraryFeature

#if canImport(AppKit)
import AppKit
#endif

/// Home's layout: the Today cards line up, and every section heading starts at
/// the same edge.
@MainActor
@Suite("Home layout")
struct HomeLayoutTests {

    // MARK: - Today cards

    #if canImport(AppKit)
    private static let width: CGFloat = 120

    private static func height(
        _ symbol: String,
        caption: String = "Day streak",
        size: DynamicTypeSize = .large,
        @ViewBuilder value: () -> some View = { Text(verbatim: "3").cfTextStyle(.title).monospacedDigit() }
    ) -> CGFloat {
        _ = NSApplication.shared
        let tile = HomeTodayTile(systemImage: symbol, caption: Text(verbatim: caption), value: value)
            .frame(width: width)
            .dynamicTypeSize(size)
        return NSHostingView(rootView: tile).fittingSize.height
    }

    /// The three symbols have different heights. With the same value and caption
    /// under them, equal cards also mean equal baselines: only the symbol sits
    /// above the number.
    @Test(
        "the three symbols take the same room, so the numbers share a baseline",
        arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility5]
    )
    func symbolsTakeTheSameRoom(size: DynamicTypeSize) {
        let heights = ["rectangle.stack", "target", "flame"].map { Self.height($0, size: size) }
        #expect(Set(heights).count == 1, "card heights differ: \(heights)")
    }

    @Test("a card keeps its height while its number loads and when the number is unknown")
    func valueStatesTakeTheSameRoom() {
        let known = Self.height("target")
        #expect(Self.height("target") { ProgressView().controlSize(.small) } == known)
        #expect(Self.height("target") { Text(verbatim: "—").cfTextStyle(.title) } == known)
    }

    /// Every card in a row fills the tallest one's height, so a caption that
    /// wraps in one card does not leave the others short.
    @Test("a card in a row takes the row's height")
    func cardFillsItsRow() {
        _ = NSApplication.shared
        let row = HStack(alignment: .top, spacing: 0) {
            HomeTodayTile(systemImage: "target", caption: Text(verbatim: "of 100 min read today")) { Text(verbatim: "12") }
                .frame(width: Self.width)
            HomeTodayTile(systemImage: "flame", caption: Text(verbatim: "Day")) { Text(verbatim: "3") }
                .background { GeometryReader { Color.clear.preference(key: TileHeightKey.self, value: $0.size.height) } }
                .frame(width: Self.width)
        }
        .fixedSize(horizontal: false, vertical: true)
        var short: CGFloat = 0
        let host = NSHostingView(rootView: row.onPreferenceChange(TileHeightKey.self) { value in
            MainActor.assumeIsolated { short = value }
        })
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        #expect(short > 0)
        #expect(short == host.fittingSize.height)
    }
    #endif

    // MARK: - Section headings

    /// `sectionHeader(_:)` insets its own title. A heading that adds the same
    /// inset again starts further in than its neighbours.
    @Test("no Home heading is inset twice")
    func headingsShareOneEdge() throws {
        let source = try CatalogProvenanceBannerTests.viewSource("HomeView.swift")
        let lines = source.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let helper = try #require(source.range(of: "func sectionHeader(_ title: String) -> some View {"))
        #expect(source[helper.upperBound...].prefix(250).contains(".padding(.horizontal, Space.md)"))
        let calls = lines.indices.filter { lines[$0].hasPrefix("sectionHeader(") }
        #expect(calls.count >= 4)
        for call in calls {
            #expect(!lines[call + 1].contains("padding(.horizontal"), "\(lines[call]) is inset twice")
        }
    }
}

#if canImport(AppKit)
private struct TileHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
#endif
