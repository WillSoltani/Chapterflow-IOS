import DesignSystem
import Foundation
import Models
import Persistence
import SwiftUI
import Testing
@testable import ReaderFeature

#if canImport(AppKit)
import AppKit

// CL-133, target F: the reader's Previous, Contents and Next controls each
// measure at least 44x44 pt in the rendered toolbar, at the default type size
// and at AX5 — enabled or not (a disabled Previous on chapter 1 is still a
// control a finger lands on, and the matrix skips disabled nodes, so only this
// test measures it).

@MainActor
private final class NavTargetProbe {
    var regions: [CGSize] = []
}

@MainActor
private func navModel(current: Int) -> ChapterNavModel {
    let chapters = (1...5).map { n in
        BookManifestChapter(
            chapterId: "ch-\(n)", number: n, title: "Chapter \(n)",
            readingTimeMinutes: 10, chapterKey: nil, quizKey: nil
        )
    }
    let manifest = BookManifest(
        bookId: "test-book", title: "Test Book", author: "Author", categories: [], tags: [],
        cover: Cover(emoji: "📖", color: "#000000"), variantFamily: .emh, status: "published",
        latestVersion: 1, currentPublishedVersion: 1, updatedAt: "2024-01-01T00:00:00Z",
        chapters: chapters, totalReadingTimeMinutes: nil, chapterCount: 5
    )
    let progress = BookProgress(
        currentChapterNumber: current,
        unlockedThroughChapterNumber: 5,
        completedChapters: [],
        bestScoreByChapter: [:],
        preferredVariant: nil,
        progressRev: 1
    )
    return ChapterNavModel(manifest: manifest, progress: progress, currentChapterNumber: current)
}

@MainActor
private func navTargets(current: Int, size: DynamicTypeSize) async throws -> [CGSize] {
    _ = NSApplication.shared
    let suite = "reader-nav-targets-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)
    let controls = ReaderControlsModel(
        chapter: previewChapterRaw,
        bookId: "test-book",
        variantFamily: .emh,
        preferences: AppPreferences(defaults: defaults),
        store: KeyValueStore(defaults: defaults, keyPrefix: "account.navtargets.")
    )
    let probe = NavTargetProbe()
    let view = ReaderToolbar(model: controls, navModel: navModel(current: current))
        .frame(width: 393)
        .dynamicTypeSize(size)
        .onPreferenceChange(CFTapTargetRegionsKey.self) { regions in
            MainActor.assumeIsolated { probe.regions = regions }
        }
    let host = NSHostingView(rootView: view)
    let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 393, height: 852), styleMask: [.titled], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFront(nil)
    defer {
        window.orderOut(nil)
        window.contentView = nil
        defaults?.removePersistentDomain(forName: suite)
    }
    for _ in 0..<20 {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
    }
    return probe.regions
}

@MainActor
@Suite("CL-133 — the reader's chapter navigation meets the touch minimum")
struct ReaderChapterNavTargetTests {

    @Test("Previous, Contents and Next each measure at least 44x44 pt, at default and AX5", arguments: [
        DynamicTypeSize.large, .accessibility5,
    ])
    func readerChapterNavigationControlsMeetTheTouchMinimum(size: DynamicTypeSize) async throws {
        for current in [3, 1, 5] {
            let regions = try await navTargets(current: current, size: size)
            #expect(
                regions.count == 3,
                "chapter \(current): expected Previous, Contents and Next to report a tap target each, got \(regions)"
            )
            for region in regions {
                #expect(
                    region.width >= 44 && region.height >= 44,
                    "chapter \(current): a navigation control measures \(region) pt at \(size)"
                )
            }
        }
    }
}
#endif
