import Foundation
import Models
import Persistence
@testable import AIFeature

// WP-AUDIO-02 — shared fixtures for the listening-reliability and
// listening-durability suites.
//
// Both suites need the same three things: a wall clock they can move without
// sleeping, a model wired to a fake repository, and the exact update sequence
// the `AudioPlayer` actor emits. Keeping them here means the two suites assert
// on ONE definition of "what the actor emits", so a change to that sequence
// cannot be silently satisfied by one suite's private copy.

/// A controllable stand-in for the NET-02 wall-clock seam.
///
/// Locked rather than actor-isolated because ``AudioPlayerModel``'s clock is a
/// synchronous `@Sendable () -> Date` read from the main actor and from the
/// repository tasks that observe it.
final class AudioListeningClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: Date

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        instant = start
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return instant
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        instant = instant.addingTimeInterval(seconds)
        lock.unlock()
    }
}

@MainActor
enum AudioListeningHarness {

    /// A model on an isolated preferences suite, reading `clock`.
    static func makeModel(
        clock: AudioListeningClock,
        repository: any AudioRepository = FakeAudioRepository(),
        keyPrefix: String = "account-a."
    ) -> AudioPlayerModel {
        let suite = "AudioListeningHarness.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return AudioPlayerModel(
            player: AudioPlayer(repository: repository),
            preferences: AppPreferences(defaults: defaults, keyPrefix: keyPrefix),
            listeningClock: { clock.now }
        )
    }

    /// A model whose player has a chapter loaded, so posts reach the repository
    /// instead of being dropped for want of a listening context.
    static func makeLoadedModel(
        clock: AudioListeningClock,
        repository: any AudioRepository,
        bookId: String = "b-atomic-habits",
        chapterNumber: Int = 1
    ) async throws -> AudioPlayerModel {
        let model = makeModel(clock: clock, repository: repository)
        try await model.player.loadChapter(bookId: bookId, chapterNumber: chapterNumber)
        model.handle(.planLoaded(
            .makeFake(bookId: bookId, chapterNumber: chapterNumber),
            AudioTimeline(durations: [10, 120, 185, 45])
        ))
        return model
    }

    /// Starts a measured session the way `play()` does, without transport.
    static func beginSession(_ model: AudioPlayerModel) {
        model.beginListening()
        model.handle(.playingChanged(true))
    }
}
