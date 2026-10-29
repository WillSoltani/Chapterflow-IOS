import CoreKit
import Foundation
import LibraryFeature
import Models
import Persistence
import ReaderFeature
import Testing
@testable import AppFeature

// CL-081 — the reader toolbar's permanent "Book reading preferences" button fired
// `ReaderModel.onShowBookPreferences`, which nothing assigned. These tests drive
// the production composition (`ReadingFlowModel` + `ReadingFlowWiring`): the
// button presents this book's `BookPreferencesSheet` model with the inputs Book
// Detail gives it, and what the sheet saves is applied to the open chapter at the
// same reading position once the sheet closes. Nothing here claims a sync: the
// per-book preferences are device-local and hold no sync path (OD-10, CL-113).

@MainActor
@Suite("Reading flow book preferences (CL-081)", .serialized)
struct ReadingFlowPreferencesTests {

    private static let bookId = "atomic-habits"

    private static func repository() -> FakeReaderRepository {
        let repo = FakeReaderRepository()
        repo.chapterResponsesByNumber[1] = .success(FakeReaderRepository.makeChapterResponse(
            number: 1, chapterId: "ch-1", title: "Chapter 1 title", unlockedThrough: 1
        ))
        return repo
    }

    private struct Fixture {
        let flow: ReadingFlowModel
        let preferences: AppPreferences
        let store: KeyValueStore
    }

    private static func makeFixture() -> Fixture {
        let suite = "ReadingFlowPreferencesTests.\(UUID().uuidString)"
        let preferences = AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "p.")
        let store = KeyValueStore(defaults: UserDefaults(suiteName: suite + ".kv")!)
        let factory = ReadingFlowReaderFactory(
            bookId: bookId,
            variantFamily: .emh,
            readerRepository: repository(),
            annotationRepository: nil,
            preferences: preferences,
            store: store,
            workPermit: SessionWorkPermit(),
            reachability: ReachabilityService(),
            analytics: NoopAnalyticsClient(),
            connectivityCheck: { true }
        )
        let flow = ReadingFlowModel(
            chapter: 1,
            factory: factory,
            chapterApplyAvailable: false,
            onDismiss: {},
            onQuizPassed: {}
        )
        return Fixture(flow: flow, preferences: preferences, store: store)
    }

    /// What `ReaderView.task` does; returns the loaded controls (bounded, never a hang).
    private static func show(_ flow: ReadingFlowModel) async throws -> ReaderControlsModel {
        flow.reader.load()
        for _ in 0..<3_000 {
            if case .loaded(let controls) = flow.reader.phase { return controls }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("the chapter never loaded")
        throw CancellationError()
    }

    private static func presentedPreferences(_ flow: ReadingFlowModel) -> BookPreferencesModel? {
        if case .preferences(let preferences) = flow.sheet { return preferences.model }
        return nil
    }

    @Test("the toolbar button presents this book's preferences sheet, and what it saves applies to the open reader at the same position",
          .timeLimit(.minutes(1)))
    func toolbarButtonPresentsSheetAndSavedDepthAppliesToOpenReader() async throws {
        let fixture = Self.makeFixture()
        let flow = fixture.flow
        let controls = try await Self.show(flow)
        #expect(controls.offersBookPreferences, "the production reader draws no preferences button")
        let before = (controls.selectedVariant, controls.selectedTone)
        #expect(before.0 != .hard && before.1 != .competitive, "the fixture must start elsewhere")
        controls.reportVisibleTopBlock(1)
        let position = controls.currentTopBlockIndex

        // What `ReaderView` does when the toolbar button is tapped.
        let open = try #require(flow.reader.onShowBookPreferences, "the preferences button is not wired")
        open()
        let sheet = try #require(Self.presentedPreferences(flow), "the button presented no preferences sheet")
        #expect(sheet.bookId == Self.bookId)
        #expect(sheet.variantFamily == .emh)

        // The sheet saves on every selection; its Done claims no server sync.
        // CL-113 removed the sync API, so the re-expressed check is that the
        // sheet's model holds no sync dependency at all (OD-10, device-local).
        sheet.selectedVariant = .hard
        sheet.selectedTone = .competitive
        let held = Mirror(reflecting: sheet).children.compactMap(\.label)
        #expect(!held.contains { $0.localizedCaseInsensitiveContains("repository") || $0.localizedCaseInsensitiveContains("sync") },
                "the reader's preferences sheet claims a server sync: \(held)")

        // Done or a swipe clears the sheet; the open chapter now reads what was saved.
        flow.sheet = nil
        #expect(controls.selectedVariant == .hard, "the saved depth was not applied to the open reader")
        #expect(controls.selectedTone == .competitive, "the saved tone was not applied to the open reader")
        #expect(controls.currentTopBlockIndex == position)
        #expect(controls.pendingScrollAnchor == position, "applying the preferences lost the reading position")
        #expect(flow.reader.chapterNumber == 1)

        // A reset in the sheet is a reset in the reader: back to the global defaults.
        controls.clearPendingAnchor()
        open()
        try #require(Self.presentedPreferences(flow)).resetToGlobalDefaults()
        flow.sheet = nil
        #expect(controls.selectedVariant == VariantKey(rawValue: fixture.preferences.depthVariant.rawValue))
        #expect(controls.selectedTone == ToneKey(rawValue: fixture.preferences.readingTone.rawValue))
        #expect(fixture.store.value(
            BookReadingPreferences.self, forKey: BookReadingPreferences.storageKey(for: Self.bookId)
        ) == nil, "applying the reset wrote a per-book override back")
    }

    @Test("closing another sheet does not touch the reader's depth or tone", .timeLimit(.minutes(1)))
    func closingAnotherSheetLeavesPreferencesAlone() async throws {
        let fixture = Self.makeFixture()
        let controls = try await Self.show(fixture.flow)
        let before = (controls.selectedVariant, controls.selectedTone)
        // A saved override the reader has not been told about yet.
        try fixture.store.set(
            BookReadingPreferences(variantKeyRaw: "hard", toneKeyRaw: "competitive"),
            forKey: BookReadingPreferences.storageKey(for: Self.bookId)
        )
        fixture.flow.sheet = .quiz(QuizContext(bookId: Self.bookId, chapterNumber: 1, toneKey: nil))
        fixture.flow.sheet = nil
        #expect(controls.selectedVariant == before.0)
        #expect(controls.selectedTone == before.1)
    }
}
