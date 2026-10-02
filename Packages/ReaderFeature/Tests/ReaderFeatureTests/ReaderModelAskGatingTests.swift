import Foundation
import Testing
@testable import ReaderFeature
import Models
import Persistence

// CL-016 and CL-081 — a reader control is drawn only while its host destination
// exists.
//
// The long-press "Ask about this" is drawn when the annotation model's
// `onAskAboutSelection` is non-nil (`AnnotatedBlock`). `ReaderModel` used to set
// that forwarding closure unconditionally, so the item was always drawn and did
// nothing when the host had no Ask. The toolbar's "Book reading preferences" was
// drawn unconditionally and fired `onShowBookPreferences` into nil.

@MainActor
@Suite("Reader host-destination gating (CL-016, CL-081)", .serialized)
struct ReaderModelAskGatingTests {

    private static func makeReader() -> ReaderModel {
        let suite = "ReaderModelAskGatingTests.\(UUID().uuidString)"
        return ReaderModel(
            bookId: "atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: FakeReaderRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "g."),
            store: KeyValueStore(defaults: UserDefaults(suiteName: suite + ".kv")!),
            annotationRepository: FakeAnnotationRepository()
        )
    }

    private static func loadedControls(_ reader: ReaderModel) async throws -> ReaderControlsModel {
        reader.load()
        await waitUntil { if case .loaded = reader.phase { return reader.annotationModel != nil }; return false }
        guard case .loaded(let controls) = reader.phase else {
            throw ReaderLoopGatingFailure.notLoaded
        }
        return controls
    }

    private enum ReaderLoopGatingFailure: Error { case notLoaded }

    @Test("with no Ask destination the long-press Ask item is withdrawn; setting one draws it and forwards the passage",
          .timeLimit(.minutes(1)))
    func noAskDestinationWithdrawsTheMenuItem() async throws {
        let reader = Self.makeReader()
        _ = try await Self.loadedControls(reader)
        let annotations = try #require(reader.annotationModel)

        #expect(reader.onAskAboutSelection == nil)
        #expect(annotations.onAskAboutSelection == nil, "Ask about this is drawn with no Ask destination")

        var asked: [String] = []
        reader.onAskAboutSelection = { asked.append($0) }
        #expect(annotations.onAskAboutSelection != nil, "a host Ask destination did not draw the item")
        annotations.askAbout("Habits are the compound interest of self-improvement.")
        #expect(asked == ["Habits are the compound interest of self-improvement."])

        reader.onAskAboutSelection = nil
        #expect(annotations.onAskAboutSelection == nil, "clearing the destination left the item drawn")
    }

    @Test("a destination the host set before the chapter loaded draws the item once it loads",
          .timeLimit(.minutes(1)))
    func destinationSetBeforeLoadDrawsTheItem() async throws {
        let reader = Self.makeReader()
        var asked: [String] = []
        reader.onAskAboutSelection = { asked.append($0) }
        _ = try await Self.loadedControls(reader)
        let annotations = try #require(reader.annotationModel)
        annotations.askAbout("passage")
        #expect(asked == ["passage"])
    }

    @Test("the toolbar offers book preferences exactly while the host has a destination",
          .timeLimit(.minutes(1)))
    func preferencesButtonFollowsTheHostDestination() async throws {
        let reader = Self.makeReader()
        let controls = try await Self.loadedControls(reader)
        #expect(controls.offersBookPreferences == false, "the preferences button is drawn with no destination")

        reader.onShowBookPreferences = {}
        #expect(controls.offersBookPreferences)
        reader.onShowBookPreferences = nil
        #expect(controls.offersBookPreferences == false)

        // Set before the load: the loaded chapter's toolbar offers it.
        let wired = Self.makeReader()
        wired.onShowBookPreferences = {}
        #expect(try await Self.loadedControls(wired).offersBookPreferences)
    }
}
