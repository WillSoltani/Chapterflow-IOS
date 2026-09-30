import Foundation
import Models
import Networking
import Persistence
import Testing
@testable import AIFeature

// WP-AUDIO-02 — the fixtures every listening suite shares.
//
// ONE definition, in a file of its own: a private copy per suite would let a
// change to what the actor emits be satisfied by one of them and missed by the
// rest. It lives here rather than inside `ListeningDurabilityTests.swift`
// because that file is at the 600-line budget.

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
    ///
    /// `audioSession` defaults to the production controller, which is a no-op on
    /// the host; the session suites pass a ``RecordingAudioSession``.
    static func makeModel(
        clock: AudioListeningClock,
        repository: any AudioRepository = FakeAudioRepository(),
        keyPrefix: String = "account-a.",
        audioSession: any AudioSessionControlling = SystemAudioSessionController()
    ) -> AudioPlayerModel {
        let suite = "AudioListeningHarness.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return AudioPlayerModel(
            player: AudioPlayer(repository: repository),
            preferences: AppPreferences(defaults: defaults, keyPrefix: keyPrefix),
            listeningClock: { clock.now },
            audioSession: audioSession
        )
    }

    /// A model whose player has a chapter loaded, so posts reach the repository
    /// instead of being dropped for want of a listening context.
    ///
    /// The load is a REAL one: every segment of the plan `repository` serves is
    /// inserted into the actor's live `AVQueuePlayer`. Callers therefore pass a
    /// repository built on `AudioTransportFixtures.silentPlan()` — a plan of
    /// remote URLs makes AVFoundation do DNS and HTTP from inside the suite.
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
