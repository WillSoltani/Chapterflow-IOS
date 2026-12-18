// Render-guard snapshot tests for the Reader screen.
//
// Deterministic & hermetic: renders the real screen off-screen with
// `ImageRenderer` (fed by `FakeReaderRepository` — no network, no live clock)
// and asserts a non-empty bitmap. No reference image is committed, so it can't
// flake across renderer versions / CI hosts while still catching layout traps,
// force-unwrap crashes and infinite-layout bugs across the light / dark /
// Dynamic-Type / device-size matrix. See docs/VISUAL-QA.md.
//
// One rule makes these guards mean something, learned the hard way: **render the
// state the test is named for.** `ImageRenderer` does not run `.task`, so a
// freshly-constructed `ReaderModel` is still `.loading` and every guard below
// would quietly photograph the spinner — including the ones named for the loaded
// and offline states. Each guard therefore drives the model to its phase *first*
// and asserts it got there.
//
// What these guards deliberately do **not** prove is that a given treatment is on
// screen: a bitmap only shows the screen laid out. That belongs to
// `ReaderViewMountingTests`, which reads the view tree the reader builds and so
// fails when a treatment stops being mounted at all.

import SwiftUI
import Testing
import Models
import Persistence
@testable import ReaderFeature

// MARK: - Shared render-guard harness

private enum RenderDevice {
    static let se = CGSize(width: 320, height: 568)
    static let phone = CGSize(width: 393, height: 852)
    static let proMax = CGSize(width: 440, height: 956)
    static let ipad = CGSize(width: 834, height: 1112)
}

@MainActor
private func assertRenders(
    _ view: some View,
    _ label: Comment,
    size: CGSize = RenderDevice.phone
) {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 2
#if canImport(AppKit)
    #expect(renderer.nsImage != nil, label)
#else
    #expect(renderer.uiImage != nil, label)
#endif
}

@MainActor
private func assertMatrix<V: View>(_ name: String, _ make: () -> V) {
    assertRenders(make().environment(\.colorScheme, .light), "\(name) — light")
    assertRenders(make().environment(\.colorScheme, .dark), "\(name) — dark")
    assertRenders(make().environment(\.dynamicTypeSize, .xSmall), "\(name) — XS type")
    assertRenders(make().environment(\.dynamicTypeSize, .accessibility5), "\(name) — AX5 type")
    assertRenders(make(), "\(name) — iPhone SE", size: RenderDevice.se)
    assertRenders(make(), "\(name) — Pro Max", size: RenderDevice.proMax)
    assertRenders(make(), "\(name) — iPad", size: RenderDevice.ipad)
    assertRenders(make().environment(\.layoutDirection, .rightToLeft), "\(name) — RTL")
}

// MARK: - Phase predicates

private extension ReaderModel {
    var isShowingChapter: Bool {
        if case .loaded = phase { return true }
        return false
    }

    var isShowingFailure: Bool {
        if case .failed = phase { return true }
        return false
    }
}

// MARK: - Reader

@MainActor
@Suite("Reader — render guards")
struct ReaderRenderGuardTests {

    // MARK: - Model builders

    private func makeModel(
        suite: String,
        repository: FakeReaderRepository,
        isConnected: @escaping @Sendable () -> Bool = { true }
    ) -> ReaderModel {
        ReaderModel(
            bookId: "b-atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: repository,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
            isConnected: isConnected
        )
    }

    /// A reader that has actually finished loading its chapter.
    ///
    /// The connectivity watch is stopped once it has: the model is being
    /// photographed rather than lived in, and a poll that keeps re-reading the
    /// probe would move `isOffline` out from under a test that just set it.
    private func loadedReader(
        suite: String,
        repository: FakeReaderRepository = FakeReaderRepository(),
        isConnected: @escaping @Sendable () -> Bool = { true }
    ) async -> ReaderModel {
        let model = makeModel(suite: suite, repository: repository, isConnected: isConnected)
        model.load()
        await waitUntil(timeout: .seconds(5)) { model.isShowingChapter }
        model.stopConnectivityWatch()
        return model
    }

    /// A reader whose chapter could not be fetched.
    private func failedReader(suite: String) async -> ReaderModel {
        let model = makeModel(
            suite: suite,
            repository: FakeReaderRepository(
                chapterResponse: .failure(URLError(.notConnectedToInternet))
            )
        )
        model.load()
        await waitUntil(timeout: .seconds(5)) { model.isShowingFailure }
        model.stopConnectivityWatch()
        return model
    }

    // MARK: - Matrices

    @Test("ReaderView renders across the matrix (loaded)")
    func loadedMatrix() async {
        let model = await loadedReader(suite: "cf.test.reader.loaded")
        #expect(model.isShowingChapter, "the guard would have photographed the spinner")

        assertMatrix("Reader (loaded)") { ReaderView(readerModel: model) }
    }

    @Test("ReaderView renders its offline / error state")
    func errorMatrix() async {
        let model = await failedReader(suite: "cf.test.reader.error")
        #expect(model.isShowingFailure, "the guard would have photographed the spinner")

        assertMatrix("Reader (error)") { ReaderView(readerModel: model) }
    }

    @Test("ReaderView renders the cached-and-offline treatment over live content")
    func offlineCachedMatrix() async {
        let model = await loadedReader(
            suite: "cf.test.reader.offline",
            isConnected: { false }
        )
        model.isOffline = true
        model.queuedWriteCount = 4
        #expect(model.isShowingChapter, "the offline treatment is only mounted over content")

        assertMatrix("Reader (offline, reading from cache)") { ReaderView(readerModel: model) }
    }

    @Test("ReaderView renders the offline treatment with a single queued write")
    func offlineSingleQueuedWriteMatrix() async {
        let model = await loadedReader(
            suite: "cf.test.reader.queued",
            isConnected: { false }
        )
        model.isOffline = true
        model.queuedWriteCount = 1
        #expect(model.isShowingChapter)

        assertMatrix("Reader (offline, 1 queued)") { ReaderView(readerModel: model) }
    }

}
