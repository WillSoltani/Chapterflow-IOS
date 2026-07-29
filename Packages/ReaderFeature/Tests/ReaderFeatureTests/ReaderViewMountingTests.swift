import SwiftUI
import Testing
import Foundation
import DesignSystem
import Models
import Persistence
@testable import ReaderFeature

// MARK: - What the reader actually mounts

/// The state the reader *shows*, as opposed to the state it holds.
///
/// `ReaderOfflineTreatmentTests` proves the model reaches the offline state and
/// counts the queued writes. Nothing proved the screen puts that on screen — and
/// an unmounted DS-00 treatment is exactly the defect WP-READER-02 exists to fix
/// (AGENTS §3: no visible control that is unwired, and no state treatment that is
/// specified but not mounted).
///
/// The render guards next door cannot close this: `ImageRenderer` answers a
/// bitmap, and a bitmap only proves the screen laid out. Deleting
/// `.overlay(alignment: .top) { syncStateTreatment }` from `ReaderView.loadedView`
/// leaves every one of them green. These tests read the view tree the reader
/// actually builds, so that deletion turns this file red.
///
/// The walk finds `OfflineBannerView` because `.overlay(alignment:content:)`
/// stores the built overlay in the view value rather than a closure — the same
/// reason the check stays honest if the treatment is moved or re-wrapped, and
/// fails the moment it stops being built at all.
@MainActor
@Suite("Reader view mounting")
struct ReaderViewMountingTests {

    // MARK: - Helpers

    /// The first view of type `T` in `value`'s reflected tree, if any.
    private func firstView<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        if let match = value as? T { return match }
        // SwiftUI trees are wide but shallow; the bound keeps a pathological
        // structure from turning a failed search into a hang.
        guard depth < 24 else { return nil }
        for child in Mirror(reflecting: value).children {
            if let match = firstView(type, in: child.value, depth: depth + 1) { return match }
        }
        return nil
    }

    private func reader(
        suite: String,
        chapterResponse: Result<ChapterResponse, Error>? = nil,
        isOffline: Bool,
        queuedWrites: Int = 0
    ) async -> ReaderModel {
        let repository = chapterResponse.map { FakeReaderRepository(chapterResponse: $0) }
            ?? FakeReaderRepository()
        let model = ReaderModel(
            bookId: "b-atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: repository,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
            isConnected: { !isOffline }
        )
        model.load()
        await waitUntil(timeout: .seconds(5)) {
            if case .loading = model.phase { return false }
            return true
        }
        // The model is being inspected, not lived in: stop the poll so the flags
        // stay exactly where this test puts them.
        model.stopConnectivityWatch()
        model.isOffline = isOffline
        model.queuedWriteCount = queuedWrites
        return model
    }

    // MARK: - Tests

    @Test("a reader serving cached content offline mounts the DS-00 offline treatment")
    func offlineTreatmentIsMountedOverContent() async {
        let model = await reader(suite: "cf.test.mount.offline", isOffline: true, queuedWrites: 4)
        #expect(model.isOffline)

        let banner = firstView(OfflineBannerView.self, in: ReaderView(readerModel: model).body)

        let mounted = try? #require(
            banner,
            "the reader read from cache with no connection and said nothing: OfflineBannerView is not mounted in ReaderView"
        )
        #expect(mounted?.isOffline == true)
        #expect(
            mounted?.pendingCount == 4,
            "the queued-write count never reaches the pill — queued writes are still invisible"
        )
    }

    @Test("the queued-write count the pill carries is the reader's own count")
    func queuedWriteCountReachesThePill() async {
        let model = await reader(suite: "cf.test.mount.queued", isOffline: true, queuedWrites: 1)

        let banner = firstView(OfflineBannerView.self, in: ReaderView(readerModel: model).body)
        #expect(banner?.pendingCount == 1)

        // The count is read at render time, not captured once at mount.
        model.queuedWriteCount = 7
        let updated = firstView(OfflineBannerView.self, in: ReaderView(readerModel: model).body)
        #expect(updated?.pendingCount == 7)
    }

    @Test("a connected reader mounts no offline treatment")
    func connectedReaderMountsNothing() async {
        let model = await reader(suite: "cf.test.mount.online", isOffline: false)

        let banner = firstView(OfflineBannerView.self, in: ReaderView(readerModel: model).body)

        #expect(
            banner == nil,
            "the reader claimed to be offline while it was connected"
        )
    }

    @Test("a reader that could not load shows the failure treatment, not the pill")
    func failedReaderShowsTheFailureTreatment() async {
        // The two halves of the offline story are different treatments: the pill
        // is for content that is readable, `CFErrorState` for content that is not.
        // Showing both would say the chapter is here and not here at once.
        let model = await reader(
            suite: "cf.test.mount.failed",
            chapterResponse: .failure(URLError(.notConnectedToInternet)),
            isOffline: true
        )
        guard case .failed = model.phase else {
            Issue.record("the reader loaded a chapter it was supposed to fail on")
            return
        }

        let view = ReaderView(readerModel: model).body
        #expect(firstView(OfflineBannerView.self, in: view) == nil)
        #expect(
            firstView(CFErrorState.self, in: view) != nil,
            "a reader that could not load its chapter showed no failure treatment"
        )
    }
}
