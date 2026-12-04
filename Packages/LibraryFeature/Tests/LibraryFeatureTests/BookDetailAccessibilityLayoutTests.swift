import Foundation
import SwiftUI
import Testing
@testable import LibraryFeature

#if canImport(AppKit)
import AppKit
#endif

// CL-132, target H: at accessibility type sizes Book Detail's stats row stacks
// (progress summary over reading time, no fixed 32 pt divider beside taller
// content), and every category pill stays reachable at any size and count.
//
// The composition of a private view body is not observable from a package test
// any other way, so the shape is read from the source (the same approach as
// BookCardAccessibilityTests); what the extracted row does is then measured
// from the renderer at AX1-AX5 on a 375 pt-wide screen.

@MainActor
@Suite("CL-132 — Book Detail at accessibility type sizes")
struct BookDetailAccessibilityLayoutTests {

    private static func source() throws -> String {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/LibraryFeature/Views")
        return try String(contentsOf: views.appendingPathComponent("BookDetailView.swift"), encoding: .utf8)
    }

    /// The text of the member that starts at `signature`, up to the next
    /// `// MARK:` or member at the same indentation.
    private static func member(_ signature: String, in source: String) throws -> Substring {
        let start = try #require(source.range(of: signature), "BookDetailView.swift has no `\(signature)`")
        let rest = source[start.upperBound...]
        let next = ["\n    private ", "\n    // MARK:", "\n    @ViewBuilder", "\n}\n"]
            .compactMap { rest.range(of: $0)?.lowerBound }
            .min() ?? rest.endIndex
        return source[start.lowerBound..<next]
    }

    @Test("the stats row stacks at accessibility type sizes and keeps no fixed divider there")
    func statsRowStacksAtAccessibilityTypeSizesInSource() throws {
        let source = try Self.source()
        let stats = try Self.member("private var statsSection: some View {", in: source)
        #expect(
            !stats.contains("Divider().frame(height: 32)"),
            "statsSection draws the fixed 32 pt divider at every type size"
        )
        #expect(
            stats.contains("BookDetailStatsRow {"),
            "statsSection does not lay out through the type-size-aware BookDetailStatsRow"
        )
        let row = try #require(source.range(of: "struct BookDetailStatsRow"), "no BookDetailStatsRow")
        let rowBody = source[row.lowerBound...]
        #expect(rowBody.contains("dynamicTypeSize.isAccessibilitySize"), "the row does not switch on accessibility sizes")
    }

    @Test("every category pill is reachable: the row scrolls when it does not fit")
    func everyCategoryPillIsReachable() throws {
        let source = try Self.source()
        let mount = try Self.member("private func categoryPills(_ categories: [String]) -> some View {", in: source)
        #expect(mount.contains("BookDetailCategoryPills(categories: categories)"))
        let start = try #require(source.range(of: "struct BookDetailCategoryPills"))
        let pills = source[start.lowerBound...]
        #expect(pills.contains("ViewThatFits(in: .horizontal)"), "the pill row never chooses a layout that fits")
        #expect(
            pills.contains("ScrollView(.horizontal"),
            "the pill row neither scrolls nor wraps, so pills past the edge are clipped and unreachable"
        )
    }

    #if canImport(AppKit)
    @Test("the progress and reading time stack at all five accessibility sizes", arguments: [
        DynamicTypeSize.accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5,
    ])
    func statsRowStacksAtAccessibilityTypeSizes(size: DynamicTypeSize) {
        let row = BookDetailStatsRow {
            Text("12 of 12 chapters").frame(width: 140, height: 85)
        } readingTime: {
            Text("145 minutes").frame(width: 140, height: 70)
        }
        .frame(width: 375)
        _ = NSApplication.shared
        let standard = NSHostingView(rootView: row.dynamicTypeSize(.large))
        let accessible = NSHostingView(rootView: row.dynamicTypeSize(size))
        #expect(standard.fittingSize.height < 155)
        #expect(accessible.fittingSize.height >= 155)
        #expect(accessible.fittingSize.width == 375)
    }

    @Test("a long pill row can scroll to its trailing edge at a compact width", arguments: [
        DynamicTypeSize.large, .accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5,
    ])
    func pillRowScrollsToItsTrailingEdge(size: DynamicTypeSize) async throws {
        _ = NSApplication.shared
        let categories = (1...12).map { "Category \($0)" }
        let view = BookDetailCategoryPills(categories: categories)
            .frame(width: 375)
            .dynamicTypeSize(size)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 375, height: 160),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            if Self.scrollView(in: host)?.documentView != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let scroll = try #require(Self.scrollView(in: host), "the overflowing row has no scroll view")
        let document = try #require(scroll.documentView)
        let viewport = scroll.contentView.bounds
        #expect(document.bounds.width > viewport.width)
        scroll.contentView.scroll(to: CGPoint(x: document.frame.maxX - viewport.width, y: viewport.origin.y))
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(scroll.documentVisibleRect.maxX >= document.bounds.maxX - 1)
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { Self.scrollView(in: $0) }.first
    }
    #endif
}
