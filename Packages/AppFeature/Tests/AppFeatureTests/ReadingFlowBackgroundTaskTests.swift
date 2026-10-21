import CoreKit
import Foundation
import Models
import Persistence
import ReaderFeature
import Testing
@testable import AppFeature

// CL-018 — the reader commits its reading time on background inside a
// `UIApplication` background-task assertion. ReaderFeature asks through its
// `ReadingBackgroundTask` seam; these pin that the host really hands every
// chapter's reader the live assertion, and that the live type is W0-ENGAGE02's
// one `beginBackgroundTask` call site rather than a second one.

/// Records what the live type asks of the W0 seam.
@MainActor
private final class RecordingAsserting: BackgroundTaskAsserting {
    private(set) var begun: [String] = []
    private(set) var ended: [Int] = []
    private(set) var expiry: (@MainActor @Sendable () -> Void)?

    func beginAssertion(
        named name: String,
        onExpiry: @escaping @MainActor @Sendable () -> Void
    ) -> BackgroundTaskAssertion? {
        begun.append(name)
        expiry = onExpiry
        return BackgroundTaskAssertion(rawValue: 77)
    }

    func endAssertion(_ assertion: BackgroundTaskAssertion) {
        ended.append(assertion.rawValue)
    }
}

@MainActor
@Suite("Reading flow background-task assertion (CL-018)", .serialized)
struct ReadingFlowBackgroundTaskTests {

    private static func makeFlow(backgroundTask: any ReadingBackgroundTask) -> ReadingFlowModel {
        let repo = FakeReaderRepository()
        for n in 1...2 {
            repo.chapterResponsesByNumber[n] = .success(FakeReaderRepository.makeChapterResponse(
                number: n, chapterId: "ch-\(n)", title: "Chapter \(n)", unlockedThrough: 2, current: 1
            ))
        }
        let suite = "ReadingFlowBackgroundTaskTests.\(UUID().uuidString)"
        let factory = ReadingFlowReaderFactory(
            bookId: "atomic-habits",
            variantFamily: .emh,
            readerRepository: repo,
            annotationRepository: nil,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "bg."),
            store: KeyValueStore(defaults: UserDefaults(suiteName: suite + ".kv")!),
            workPermit: SessionWorkPermit(),
            reachability: ReachabilityService(),
            analytics: NoopAnalyticsClient(),
            connectivityCheck: { true },
            backgroundTask: backgroundTask
        )
        return ReadingFlowModel(
            chapter: 1, factory: factory, chapterApplyAvailable: false, onDismiss: {}, onQuizPassed: {}
        )
    }

    @Test("every chapter's reader carries the assertion the host injected, across a chapter switch")
    func everyChapterReaderCarriesTheInjectedAssertion() {
        let live = ReadingBackgroundTaskLive(tasks: RecordingAsserting())
        let flow = Self.makeFlow(backgroundTask: live)
        #expect(flow.reader.readingBackgroundTask === live)

        flow.open(chapter: 2)
        #expect(flow.reader.chapterNumber == 2)
        #expect(flow.reader.readingBackgroundTask === live, "the chapter a switch opened commits unasserted")
    }

    @Test("the live type is the W0 seam's assertion: one begin, its expiry, one end")
    func liveTypeDelegatesToTheSystemSeam() throws {
        let system = RecordingAsserting()
        let live = ReadingBackgroundTaskLive(tasks: system)
        var expired = 0
        let assertion = try #require(live.beginAssertion(named: "ChapterFlow.readingTime") { expired += 1 })
        #expect(system.begun == ["ChapterFlow.readingTime"])
        #expect(assertion.rawValue == 77)

        system.expiry?()
        #expect(expired == 1, "iOS's expiry never reaches the reader")

        live.endAssertion(assertion)
        #expect(system.ended == [77])
    }

    @Test("AppRootView hands the reader cover the live assertion")
    func appRootInjectsTheLiveAssertion() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/AppFeature")
        let root = try String(contentsOf: sources.appending(path: "AppRootView.swift"), encoding: .utf8)
        let reader = try #require(root.range(of: "ReadingFlowView("), "AppRootView no longer builds the reader")
        let close = try #require(root.range(of: "\n            )", range: reader.upperBound..<root.endIndex))
        #expect(
            root[reader.lowerBound..<close.lowerBound].contains("backgroundTask: ReadingBackgroundTaskLive()"),
            "the reader cover is built without the live background-task assertion"
        )
    }
}
