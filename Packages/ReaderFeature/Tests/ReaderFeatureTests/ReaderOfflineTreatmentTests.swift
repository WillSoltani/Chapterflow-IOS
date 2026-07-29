import Testing
import Foundation
import CoreKit
import Models
import Persistence
@testable import ReaderFeature

// MARK: - Reader offline treatment

/// WP-READER-02 round 3: the reader tells the truth on the half of the offline
/// story that still worked.
///
/// The failure half was already handled — a chapter that cannot be fetched shows
/// the reviewed ``UserFacingError`` copy. The half reproduced here is the one the
/// reader is *built* for: the chapter is cached, so it opens and reads perfectly
/// with the network gone, and nothing on screen said so. The writes made in that
/// state (the cursor advance, annotations) are durably queued rather than lost —
/// but a queued write nothing shows reads exactly like a discarded one.
@Suite("Reader offline treatment")
@MainActor
struct ReaderOfflineTreatmentTests {

    // MARK: - Helpers

    private func makeModel(
        repo: FakeReaderRepository,
        isConnected: @escaping @Sendable () -> Bool,
        chapterNumber: Int = 1,
        permit: SessionWorkPermit = SessionWorkPermit()
    ) -> ReaderModel {
        let prefs = AppPreferences(
            defaults: UserDefaults(suiteName: "test.offline.\(UUID().uuidString)")
        )
        let model = ReaderModel(
            bookId: "test-book",
            chapterNumber: chapterNumber,
            variantFamily: .emh,
            repository: repo,
            preferences: prefs,
            workPermit: permit,
            isConnected: isConnected
        )
        model.scrollSaveDelay = .zero
        model.connectivityPollInterval = .milliseconds(10)
        return model
    }

    private func waitForLoaded(_ model: ReaderModel) async {
        await waitUntil(timeout: .seconds(5)) {
            if case .loaded = model.phase { return true }
            return false
        }
    }

    // MARK: - 1. Reading from cache with no connection

    @Test("a chapter served from cache with no connection says it is offline")
    func cachedReadWhileOfflineIsAdmitted() async {
        // The cache-first repository answers with content, so the failure
        // treatment never runs. Nothing else in the reader looked at the network.
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake, isConnected: { false })

        model.load()
        await waitForLoaded(model)
        await model.refreshOfflineTreatment()

        #expect(model.isOffline, "reader served cached content offline without saying so")
    }

    @Test("a connected reader shows no offline treatment")
    func connectedReaderIsQuiet() async {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake, isConnected: { true })

        model.load()
        await waitForLoaded(model)
        await model.refreshOfflineTreatment()

        #expect(!model.isOffline)
        #expect(model.queuedWriteCount == 0)
    }

    @Test("the offline treatment clears when the connection comes back")
    func reconnectClearsTheTreatment() async {
        let connected = ConnectivityFlagBox(false)
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake, isConnected: { connected.value })

        model.load()
        await waitForLoaded(model)
        await model.refreshOfflineTreatment()
        #expect(model.isOffline)

        connected.value = true
        await model.refreshOfflineTreatment()

        #expect(!model.isOffline, "offline treatment outlived the connection drop")
    }

    // MARK: - 2. Queued writes are visible, not silent

    @Test("writes queued for later sync are counted, not silent")
    func queuedWritesAreVisible() async {
        let fake = FakeReaderRepository()
        fake.queuedWrites = 3
        let model = makeModel(repo: fake, isConnected: { false })

        model.load()
        await waitForLoaded(model)
        await model.refreshOfflineTreatment()

        #expect(model.queuedWriteCount == 3, "queued writes were held silently")
    }

    @Test("a cursor advance that had to be queued becomes visible")
    func queuedCursorAdvanceBecomesVisible() async {
        // Offline, `LiveReaderRepository.patchBookCursor` queues the advance on
        // the book's causal stream instead of applying it — the reader's place is
        // safe, and until now nothing said it had not landed yet.
        let fake = FakeReaderRepository()
        fake.patchCursorQueuesInsteadOfApplying = true
        // Chapter 2 against a server cursor on chapter 1: the forward-only
        // advance the reader actually sends when it reaches the chapter end.
        let model = makeModel(repo: fake, isConnected: { false }, chapterNumber: 2)

        model.load()
        await waitForLoaded(model)
        model.didScrollToBlock(39, blockCount: 40, chapterId: "ch-ah-1")

        await waitUntil(timeout: .seconds(5)) { fake.queuedWrites == 1 }
        await waitUntil(timeout: .seconds(5)) { model.queuedWriteCount == 1 }

        #expect(model.queuedWriteCount == 1, "the queued cursor advance stayed invisible")
        #expect(model.isOffline)
    }

    // MARK: - 3. The treatment tracks the connection while the reader sits open

    @Test("a connection lost while reading is noticed without any scrolling")
    func connectionLostWhileIdleIsNoticed() async {
        // A reader who is reading rather than scrolling still deserves to be told;
        // the poll is what makes the banner arrive on its own.
        let connected = ConnectivityFlagBox(true)
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake, isConnected: { connected.value })

        model.load()
        await waitForLoaded(model)
        await waitUntil(timeout: .seconds(5)) { !model.isOffline }

        connected.value = false

        await waitUntil(timeout: .seconds(5)) { model.isOffline }
        #expect(model.isOffline, "the reader never noticed the connection drop")
    }

    @Test("the connectivity watch does not outlive the screen")
    func watchStopsOnDisappear() async {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake, isConnected: { false })

        model.load()
        await waitForLoaded(model)
        await waitUntil(timeout: .seconds(5)) { model.isOffline }

        model.onDisappear()

        #expect(model.connectivityTask == nil, "the connectivity poll outlived the reader")
    }

    @Test("the connectivity poll does not keep the reader alive between ticks")
    func pollDoesNotRetainTheReader() async {
        // A screen can be destroyed without an `onDisappear`. A poll that holds
        // its owner across the sleep would keep the whole reader — and its
        // reading-time timer — alive after the screen is gone.
        let fake = FakeReaderRepository()
        var model: ReaderModel? = makeModel(repo: fake, isConnected: { false })
        weak var released = model

        model?.load()
        await waitUntil(timeout: .seconds(5)) { released?.isOffline == true }

        model = nil

        await waitUntil(timeout: .seconds(5)) { released == nil }
        #expect(released == nil, "the connectivity poll retained the reader it watched")
    }
}

// MARK: - Test support

/// A `Sendable` mutable box so a test can flip the connectivity probe's answer
/// after the model has captured the closure.
final class ConnectivityFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool

    init(_ value: Bool) { storage = value }

    var value: Bool {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}
