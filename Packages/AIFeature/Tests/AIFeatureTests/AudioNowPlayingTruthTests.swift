import Foundation
import MediaPlayer
import Models
import Networking
import Testing
@testable import AIFeature

// WP-AUDIO-02 — the lock screen is a playback surface too.
//
// `MPNowPlayingInfoPropertyPlaybackRate` is not a speed setting: a non-zero
// value tells the system audio is coming out of the device RIGHT NOW, so it
// draws the pause glyph and runs the elapsed-time counter forward on its own.
// It is also the only surface a listener can see with the app closed, which
// makes a stale claim there the one they cannot check against anything.
//
// `updateNowPlaying(plan:time:timeline:)` writes a whole new dictionary and used
// to publish `Double(rate)` — i.e. "playing" — unconditionally. Two ordinary
// paths settle on that write while the transport is STOPPED:
//
//  • an expiry recovery that ends PAUSED. The listener was paused when the
//    presigned URL expired (or paused while "Reconnecting…" was up); the actor
//    reconciles the transport to that standing instruction, which is silence, so
//    `.planLoaded` is the last thing the model hears and the last thing the lock
//    screen is told is rate 1.0 over a stopped player.
//  • `resumeAfterSessionBoundary`, which repaints from that same writer and only
//    THEN decides whether to resume.
//
// These assert on the real `MPNowPlayingInfoCenter`, and every read is in the
// same synchronous main-actor region as the write it is about — nothing else on
// the main actor can interleave between them, which is what keeps a
// process-global singleton assertable in a parallel suite.

@MainActor
@Suite("Now Playing truth")
struct AudioNowPlayingTruthTests {

    /// What the lock screen is currently claiming about playback.
    private static func statedPlaybackRate() -> Double? {
        MPNowPlayingInfoCenter.default()
            .nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double
    }

    /// A model with no chapter in its queue: these tests drive the observable
    /// stream directly, so no `AVQueuePlayer` is involved and nothing is pointed
    /// at a URL, remote or local.
    private static func makeModel() -> AudioPlayerModel {
        AudioListeningHarness.makeModel(clock: AudioListeningClock())
    }

    private static let timeline = AudioTimeline(durations: [10, 120, 185, 45])

    // MARK: - A recovery that ends paused

    @Test("a recovery that ends paused leaves the lock screen showing a stopped player")
    func pausedRecoveryDoesNotLeaveTheLockScreenClaimingPlayback() async {
        let model = Self.makeModel()
        let plan = AudioNarrationPlan.makeFake()

        // A chapter is up and playing: the lock screen states the speed, which
        // is what "playing" is expressed as.
        model.handle(.planLoaded(plan, Self.timeline))
        model.handle(.playingChanged(true))
        #expect(
            Self.statedPlaybackRate() == 1.0,
            "the lock screen did not state the playback that is running"
        )

        // The presigned URL expires. Nothing is audible from here.
        model.handle(.recovering)
        #expect(Self.statedPlaybackRate() == 0)

        // The refetch succeeds while the listener is PAUSED — they stopped it
        // while "Reconnecting…" was up, or were paused when the asset expired.
        // The actor reconciles the transport to that instruction, so it
        // announces nothing further: this `.planLoaded` is the last word the
        // lock screen gets, and it is over a stopped player.
        model.handle(.planLoaded(plan, Self.timeline))
        #expect(
            Self.statedPlaybackRate() == 0,
            "the lock screen advertised playback that a paused recovery never restarted"
        )

        await model.stopForSessionBoundary()
    }

    // MARK: - …and a recovery that ends playing still says so

    @Test("a recovery that resumes states the speed it resumed at")
    func resumedRecoveryStatesTheRunningSpeed() async {
        // The other direction, so the fix cannot be "always claim 0": a lock
        // screen frozen at rate 0 under running audio is the same class of lie,
        // and it takes the system's elapsed-time counter down with it.
        let model = Self.makeModel()
        let plan = AudioNarrationPlan.makeFake()
        await model.setRate(1.5)

        model.handle(.planLoaded(plan, Self.timeline))
        model.handle(.playingChanged(true))
        model.handle(.recovering)
        #expect(Self.statedPlaybackRate() == 0)

        // The recovery reloads and then reconciles to a standing PLAY, which the
        // actor announces.
        model.handle(.planLoaded(plan, Self.timeline))
        model.handle(.playingChanged(true))
        #expect(
            Self.statedPlaybackRate() == 1.5,
            "the lock screen lost the speed the listener chose"
        )

        await model.stopForSessionBoundary()
    }

    // MARK: - The same writer, reached by the other door

    @Test("a dismissed sign-out that does not resume repaints a stopped lock screen")
    func resumeWithoutPlaybackDoesNotClaimPlayback() async {
        // `resumeAfterSessionBoundary` repaints from the same writer BEFORE it
        // decides whether to resume playback, so a listener who was paused when
        // the account sheet appeared got a lock screen claiming playback the
        // moment they dismissed it.
        let model = Self.makeModel()
        model.handle(.planLoaded(.makeFake(), Self.timeline))

        let shouldResume = await model.pauseForSessionBoundary()
        #expect(shouldResume == false)
        await model.resumeAfterSessionBoundary(shouldResumePlayback: shouldResume)

        #expect(model.isPlaying == false)
        #expect(
            Self.statedPlaybackRate() == 0,
            "a dismissed sign-out left the lock screen claiming playback"
        )

        await model.stopForSessionBoundary()
    }
}
