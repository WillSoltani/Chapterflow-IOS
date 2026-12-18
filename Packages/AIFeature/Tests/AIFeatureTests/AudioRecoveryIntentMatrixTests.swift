import Testing
import Foundation
@testable import AIFeature
import Models
import Networking

// WP-AUDIO-02 — the whole matrix of "what did the listener want when the
// recovery window closed", asserted at the ACTOR.
//
// The actor holds two different things and used to hold them in one flag:
//
//  • the TRANSPORT — is `AVQueuePlayer` running — which a recovery MUST stop,
//    because a failed segment does not stop the segments queued behind it and
//    the refetch below it is a network round trip;
//  • the listener's INTENT — do they want audio — which the same recovery must
//    NOT destroy, because the actor suspends across that refetch and both
//    transports stay live in the window with no phase guard (the mini-player
//    shows a PLAY glyph while "Reconnecting…" is up, since `.recovering`
//    reports not-playing).
//
// `AudioRecoveryIntentTests` pins the two headline cases in full, with the
// emission ORDER each one owes. This file pins the whole grid instead: the
// instruction given inside the window (none / play / pause) against what the
// refetch then did (succeeded / threw), starting from both a playing and a
// paused listener. Every case makes the same three claims — inside the window
// the transport is stopped while the intent stands; when the window closes the
// transport, the intent and the announcement all agree on the listener's LATEST
// word; and the re-entrancy guard is released on the way out, whichever exit was
// taken.
//
// Real local audio through a real `AVQueuePlayer` (`AudioTransportFixtures`),
// with the refetch held open (`GatedRecoveryRepository`) so the in-window
// assertions land inside the window instead of racing it. Both fixtures live in
// `AudioTransportTruthTests.swift`.

@MainActor
@Suite("Audio recovery intent matrix")
struct AudioRecoveryIntentMatrixTests {

    @Test(
        "a recovery ends on the listener's latest instruction, whatever the refetch did",
        arguments: recoveryScenarios
    )
    func recoveryEndsOnTheListenersLatestInstruction(scenario: Scenario) async throws {
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(
            plan: fixture.plan,
            failsAfterRelease: scenario.refetchFails
        )
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        // Asserted, not merely awaited: without a subscriber the log below would
        // be about a stream nobody was listening to.
        #expect(await player.awaitSubscriberForTest())

        if scenario.playingWhenTheAssetExpired {
            await player.play()
            #expect(await AudioTransportFixtures.awaitRate(1, on: player), "playback never started")
        }
        #expect(await player.playbackIntentForTest == scenario.playingWhenTheAssetExpired)

        await repository.armGate()
        // Expiry-shaped: a URL failure the server answered. A connectivity code
        // no longer reaches the refetch at all (CL-084).
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let recovery = Task { await player.handleItemFailure(error: failure) }

        // Hold the test inside the window: the refetch is in flight and
        // `.recovering` has been announced. Bounded so a gate that never opens
        // FAILS the run instead of hanging a parallel suite.
        var turns = 0
        while await repository.recoveryFetchStarted == false, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await repository.recoveryFetchStarted, "the recovery refetch never started")

        // INSIDE the window. The transport is stopped — that is the claim
        // `.recovering` makes, and the model answers it by reporting not-playing
        // and parking the accrual — while the listener's instruction is
        // untouched by a stop they never asked for.
        #expect(
            await AudioTransportFixtures.awaitRate(0, on: player),
            "the recovery was announced over a running player"
        )
        #expect(await player.isPlaybackRequestedForTest == false)
        #expect(
            await player.playbackIntentForTest == scenario.playingWhenTheAssetExpired,
            "the recovery's own stop destroyed the listener's standing instruction"
        )
        #expect(await player.isRecoveringForTest)

        switch scenario.instruction {
        case .none:
            break
        case .play:
            // The listener taps the play glyph the mini-player is showing them.
            // The queue still holds the expired plan's items, so this really
            // starts audio.
            await player.play()
            #expect(
                await AudioTransportFixtures.awaitRate(1, on: player),
                "the play made during the recovery never started the queue"
            )
        case .pause:
            // The lock-screen pause target, which calls the actor with no phase
            // guard, exactly as it does outside a recovery.
            await player.pause()
        }

        await repository.openGate()
        await recovery.value
        #expect(await repository.gateTimedOut == false, "the gate timed out instead of opening")

        // THE CLAIM. Transport and intent agree, and both say what the listener
        // last asked for — not a copy of it taken before this recovery started.
        // An intent left set over a stopped transport is the heartbeat billing
        // invented minutes under a UI claiming playback; a transport left
        // running under a withdrawn one is audio with no control to stop it.
        #expect(
            await AudioTransportFixtures.awaitRate(scenario.wantsAudioAtTheEnd ? 1 : 0, on: player),
            "the recovery ended with a transport the listener had not asked for"
        )
        #expect(await player.isPlaybackRequestedForTest == scenario.wantsAudioAtTheEnd)
        #expect(await player.playbackIntentForTest == scenario.wantsAudioAtTheEnd)
        // Released on the way out of every one of these exits, not on a
        // remembered list of them. Left set, it would discard every later
        // failure for the life of this actor.
        #expect(await player.isRecoveringForTest == false, "the recovery kept its guard")

        // Finishes every continuation so the collector terminates.
        await player.stopForSessionBoundary()
        let seen = await collected.value
        let announced = try #require(seen.firstIndex(of: "recovering"))

        if scenario.refetchFails {
            let failed = try #require(
                seen[announced...].firstIndex(where: { $0.hasPrefix("error:") }),
                "the failed refetch was never announced"
            )
            // Whatever was claimed last before the terminal announcement has to
            // be a STOP: `.error` ends the session in the model — accrual
            // parked, heartbeat killed, failure bar dismissable — and announcing
            // that over a player still claiming playback is audio nothing in the
            // app can stop.
            #expect(
                seen[..<failed].last(where: { $0.hasPrefix("playing:") }) == "playing:false",
                "the failure was announced over a player still claiming playback"
            )
        } else {
            let reloaded = try #require(
                seen[announced...].firstIndex(of: "loaded"),
                "the recovery never announced the plan it fetched"
            )
            // The first claim after the reload is the recovery's answer to the
            // listener. When it owes silence there is none, and the only
            // `playing:` left in the log is the teardown's stop.
            #expect(
                seen[reloaded...].first(where: { $0.hasPrefix("playing:") })
                    == (scenario.wantsAudioAtTheEnd ? "playing:true" : "playing:false"),
                "the recovery announced a state the listener had not asked for"
            )
        }
    }
}

// MARK: - Cases
//
// At file scope because the suite is `@MainActor` and `@Test(arguments:)`
// evaluates its argument list outside that isolation.

/// What the listener says while "Reconnecting…" is on screen.
enum InWindowInstruction: String, Sendable {
    case none, play, pause
}

struct Scenario: Sendable, CustomStringConvertible {
    let playingWhenTheAssetExpired: Bool
    let instruction: InWindowInstruction
    let refetchFails: Bool

    /// What the listener is owed when the window closes.
    ///
    /// A failed refetch is terminal — there is no queue left to play, so the
    /// only honest end state is a stopped transport with no intent standing
    /// over it. Otherwise it is the last thing the listener asked for: their
    /// in-window instruction, or, if they gave none, whatever they were
    /// doing when the asset expired.
    var wantsAudioAtTheEnd: Bool {
        guard !refetchFails else { return false }
        switch instruction {
        case .play: return true
        case .pause: return false
        case .none: return playingWhenTheAssetExpired
        }
    }

    var description: String {
        let start = playingWhenTheAssetExpired ? "playing" : "paused"
        let outcome = refetchFails ? "refetch fails" : "refetch succeeds"
        return "\(start), says \(instruction.rawValue), \(outcome)"
    }
}

let recoveryScenarios: [Scenario] = [
    // Nothing said in the window: the listener's standing state is the
    // instruction, and it must survive the recovery's own stop.
    Scenario(playingWhenTheAssetExpired: false, instruction: .none, refetchFails: false),
    Scenario(playingWhenTheAssetExpired: false, instruction: .none, refetchFails: true),
    Scenario(playingWhenTheAssetExpired: true, instruction: .none, refetchFails: false),
    Scenario(playingWhenTheAssetExpired: true, instruction: .none, refetchFails: true),
    // Intent FORMED inside the window, from a listener who was paused.
    Scenario(playingWhenTheAssetExpired: false, instruction: .play, refetchFails: false),
    Scenario(playingWhenTheAssetExpired: false, instruction: .play, refetchFails: true),
    // Intent WITHDRAWN inside the window, by a listener who was playing.
    Scenario(playingWhenTheAssetExpired: true, instruction: .pause, refetchFails: false),
    Scenario(playingWhenTheAssetExpired: true, instruction: .pause, refetchFails: true)
]
