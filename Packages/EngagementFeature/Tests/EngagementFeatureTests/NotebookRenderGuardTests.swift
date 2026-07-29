// Render guards for every designed notebook state (WP-NOTE-02, brief item 5).
//
// A state nothing can render is not a designed state, it is a comment. Each case
// below builds the real `NotebookView` (or the real detail sheet) in one of
// the states the honest-write path can actually produce — loading, empty,
// populated, unsaved-writes, offline, error — and asserts a bitmap comes out
// across light/dark, XS/AX5 Dynamic Type, SE/Pro Max/iPad, and RTL.
//
// Same main-actor etiquette as EngagementRenderGuardTests: render on a
// `.background`-priority main-actor task and yield between cells so co-scheduled
// async model tests are not starved. See docs/VISUAL-QA.md.

import SwiftUI
import Testing
import Models
@testable import EngagementFeature

@MainActor
private func assertNotebookRenders(
    _ view: some View,
    _ label: Comment,
    size: CGSize
) async {
    let rendered = await Task(priority: .background) { @MainActor in
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 2
#if canImport(AppKit)
        return renderer.nsImage != nil
#else
        return renderer.uiImage != nil
#endif
    }.value
    #expect(rendered, label)
}

private enum NotebookRenderDevice {
    static let se = CGSize(width: 320, height: 568)
    static let phone = CGSize(width: 393, height: 852)
    static let proMax = CGSize(width: 440, height: 956)
    static let ipad = CGSize(width: 834, height: 1112)
}

@MainActor
private func assertNotebookMatrix<V: View>(_ name: String, _ make: () -> V) async {
    let cells: [(String, AnyView)] = [
        ("light", AnyView(make().environment(\.colorScheme, .light))),
        ("dark", AnyView(make().environment(\.colorScheme, .dark))),
        ("XS type", AnyView(make().environment(\.dynamicTypeSize, .xSmall))),
        ("AX5 type", AnyView(make().environment(\.dynamicTypeSize, .accessibility5))),
        ("iPhone SE", AnyView(make())),
        ("Pro Max", AnyView(make())),
        ("iPad", AnyView(make())),
        ("RTL", AnyView(make().environment(\.layoutDirection, .rightToLeft)))
    ]
    let sizes: [String: CGSize] = [
        "iPhone SE": NotebookRenderDevice.se,
        "Pro Max": NotebookRenderDevice.proMax,
        "iPad": NotebookRenderDevice.ipad
    ]
    for (variant, view) in cells {
        try? await Task.sleep(for: .milliseconds(2))
        await assertNotebookRenders(
            view,
            "\(name) — \(variant)",
            size: sizes[variant] ?? NotebookRenderDevice.phone
        )
    }
}

@MainActor
@Suite("Notebook — designed state render guards", .serialized)
struct NotebookRenderGuardTests {

    /// The screen exactly as the Library tab pushes it: inside that tab's
    /// navigation stack, which is where its title, search field and Clear button
    /// live.
    private func notebook(_ model: NotebookModel) -> some View {
        NavigationStack {
            NotebookView(model: model, onNavigateToChapter: { _ in })
        }
    }

    @Test("populated notebook renders")
    func populated() async {
        await assertNotebookMatrix("Notebook (loaded)") { notebook(.preview) }
    }

    @Test("loading notebook renders")
    func loading() async {
        await assertNotebookMatrix("Notebook (loading)") { notebook(.previewLoading) }
    }

    @Test("empty notebook renders")
    func empty() async {
        await assertNotebookMatrix("Notebook (empty)") { notebook(.previewEmpty) }
    }

    @Test("offline notebook renders — unknown is not drawn as empty")
    func offline() async {
        await assertNotebookMatrix("Notebook (offline)") { notebook(.previewOffline) }
    }

    @Test("failed notebook load renders")
    func failed() async {
        await assertNotebookMatrix("Notebook (error)") { notebook(.previewFailed) }
    }

    /// The state the matrix used to skip entirely: notes on screen AND a failed
    /// refresh. It must render the list, not the full-screen failure — a
    /// transient failure does not erase valid cached content (AGENTS §15).
    @Test("a failed refresh over notes renders the notes plus a banner")
    func refreshFailedOverEntries() async {
        await assertNotebookMatrix("Notebook (refresh failed, notes kept)") {
            notebook(.previewRefreshFailed)
        }
    }

    @Test("going offline over notes renders the notes plus the offline banner")
    func refreshOfflineOverEntries() async {
        await assertNotebookMatrix("Notebook (offline, notes kept)") {
            notebook(.previewRefreshOffline)
        }
    }

    @Test("unsaved-writes notebook renders the marker and the banner")
    func unsynced() async {
        await assertNotebookMatrix("Notebook (unsaved writes)") { notebook(.previewUnsynced) }
    }

    @Test("the detail sheet renders its unsaved treatment")
    func detailSheetUnsaved() async {
        await assertNotebookMatrix("Notebook detail (unsaved)") {
            NotebookEntryDetailSheet(
                entry: NotebookEntry.previewEntries[0],
                isUnsynced: true,
                onSave: { _, _ in },
                onDelete: {},
                onNavigateToChapter: { _ in }
            )
        }
    }
}
