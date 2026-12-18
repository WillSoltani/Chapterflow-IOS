import Testing
import Foundation
@testable import AIFeature
import Models
import Networking

// WP-AUDIO-02 — a playback claim is only worth what the transport is doing.
//
// Every signal in this package is consumed as evidence: `.playingChanged(true)`
// starts the wall clock and the 30 s reporting loop, `.error` ENDS the session
// (`AudioPlayerModel.handle` parks the accrual, posts what was heard and kills
// the heartbeat), and the deployed route adds every millisecond it is handed
// (`app/app/api/book/_lib/book-metrics-repo.ts:111`). A signal the
// `AVQueuePlayer` does not actually back is therefore not a cosmetic bug: it is
// either invented reading time or audio playing out of the device with no
// transport anywhere in the app to stop it.
//
// These tests assert the two directions of that at the ACTOR, which is the only
// place the transport exists. They live in their own file because
// `AudioExpiryRecoveryTests` is at the 600-line budget.

@MainActor
@Suite("Audio transport truth")
struct AudioTransportTruthTests {

    // MARK: - A terminal failure really stops

    @Test("a failed item stops the player before it announces the failure")
    func itemFailureStopsThePlayerItAnnounces() async throws {
        // `handleItemFailure` answers every failure `isLikelyExpiry` rejects —
        // an AVFoundation-domain error, an item carrying no error at all — with
        // a terminal `.error`. It used to return there without touching
        // `AVQueuePlayer` or `isPlaybackRequested`, and a failed segment does
        // NOT stop the segments queued behind it: the model reported a stopped
        // player, the lock screen disagreed, listening stopped being credited,
        // and the failure bar (which offers dismiss once `!isPlaying`) let the
        // listener put away the only control that could have stopped the audio.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(plan: fixture.plan)
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)

        // Real playback, driven through the actor rather than described to the
        // model: `rate` is read straight off the `AVQueuePlayer`, so this is the
        // baseline that makes the assertions below mean something. Local audio,
        // because this really does start the queue (see `AudioTransportFixtures`).
        await model.player.play()
        #expect(
            await AudioTransportFixtures.awaitRate(1, on: model.player),
            "playback never started"
        )
        #expect(await model.player.isPlaybackRequestedForTest)

        // 30 s heard, then a segment fails with no error of its own — the
        // "Playback failed" case, which `isLikelyExpiry` rejects.
        clock.advance(30)
        await model.player.handleItemFailure(error: nil)

        // The transport is STOPPED, not merely described as stopped. Fails if
        // the actor stops pausing, whatever it goes on announcing. Bounded
        // rather than instantaneous because AVFoundation applies a rate change
        // on its own queue; a gate that gave up quietly would pass a player that
        // never stopped, and one that waited forever would hang a parallel run.
        #expect(
            await AudioTransportFixtures.awaitRate(0, on: model.player),
            "the failure was announced over a running player"
        )
        #expect(await model.player.isPlaybackRequestedForTest == false)

        // …and the model was told. Bounded so a lost announcement FAILS the run
        // instead of hanging it: the model observes the actor through an
        // `AsyncStream`, so the delivery needs turns of the main actor.
        var turns = 0
        while !model.phase.isFailure, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(model.phase.isFailure, "the actor never announced the failure")
        #expect(model.phase == .error("Playback failed"))
        #expect(model.isPlaying == false)
        #expect(model.hasListeningHeartbeatForTest == false)
        await model.awaitSessionPosts()

        // Two further reporting windows of silence, offered exactly as a live
        // heartbeat would offer them.
        for _ in 0..<2 {
            clock.advance(30)
            model.postAccruedListening("heartbeat")
            await model.awaitSessionPosts()
        }

        // The 30 s that were audible are posted once, and nothing after them.
        #expect(await repository.postedListeningSeconds == [30.0])
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        await model.stopForSessionBoundary()
    }

    // MARK: - A recovery really stops before it says it has

    @Test("a recovery stops the player before it announces the recovery")
    func recoveryStopsThePlayerBeforeItAnnouncesRecovery() async throws {
        // `.recovering` is a state assertion, not a spinner: the model answers it
        // with `isPlaying = false`, `parkListening()` and a paused lock screen.
        // The actor used to emit it and only THEN await the plan refetch, having
        // touched neither `AVQueuePlayer` nor `isPlaybackRequested` — the first
        // pause on the success path is inside `rebuildQueue`, on the far side of
        // the round trip. `isLikelyExpiry` then accepted ANY `NSURLErrorDomain` error,
        // so a connection dropped on one segment leaves the NEXT one audible for
        // the whole refetch (tens of seconds against a dead link) while the app
        // shows "Reconnecting…" and banks nothing — and the `!isRecovering` guard
        // discards the second failure that would otherwise correct it.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        // Asserted, not merely awaited: without a subscriber the ordering below
        // would be about a stream nobody was listening to.
        #expect(await player.awaitSubscriberForTest())

        // Real transport, so the assertions below are about an `AVQueuePlayer`
        // and not about a description of one.
        await player.play()
        #expect(await AudioTransportFixtures.awaitRate(1, on: player), "playback never started")
        #expect(await player.isPlaybackRequestedForTest)

        await repository.armGate()
        // Expiry-shaped: a URL failure the server answered. A connectivity code
        // no longer reaches the refetch at all (CL-084).
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let recovery = Task { await player.handleItemFailure(error: failure) }

        // Hold the test at the exact moment the old code was lying: the refetch
        // is in flight and `.recovering` has been announced. Bounded so a gate
        // that never opens FAILS the run instead of hanging a parallel suite.
        var turns = 0
        while await repository.recoveryFetchStarted == false, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await repository.recoveryFetchStarted, "the recovery refetch never started")

        // The claim is true while it is being made. The refetch is held open, so
        // this waits inside the window rather than racing past it.
        #expect(
            await AudioTransportFixtures.awaitRate(0, on: player),
            "the recovery was announced over a running player"
        )
        #expect(await player.isPlaybackRequestedForTest == false)

        await repository.openGate()
        await recovery.value
        // And what the listener asked for is restored. The recovery's own stop
        // cleared the transport REQUEST — asserted above, while the window was
        // open — and left the listener's INTENT standing; reconciling to it is
        // what keeps a recovered chapter from coming back silent.
        #expect(await player.isPlaybackRequestedForTest)
        #expect(await repository.gateTimedOut == false, "the gate timed out instead of opening")

        // Finishes every continuation so the collector terminates.
        await player.stopForSessionBoundary()
        let seen = await collected.value
        let stopped = try #require(seen.firstIndex(of: "playing:false"))
        let announced = try #require(seen.firstIndex(of: "recovering"))
        #expect(stopped < announced, "the recovery was announced over a running player")
        // Searched from the announcement, because index 0 is the `play()` that
        // set the baseline: the resume under test is the one the surviving
        // intent produces on the far side of the refetch.
        _ = try #require(seen[announced...].firstIndex(of: "playing:true"))
    }

    // MARK: - A recovery that fails stops what it restarted

    @Test("a recovery whose refetch fails stops the player that was restarted")
    func recoveryRefetchFailureStopsTheRestartedPlayer() async throws {
        // The `pause()` in the refetch-throws catch is NOT made redundant by the
        // one that opens the recovery: the actor suspends across the refetch, and
        // `play()` is reachable in that window with no phase guard —
        // `AudioPlayerModel.togglePlayPause` (the mini-player and the lock-screen
        // play target) and an interruption ending with `.shouldResume` both call
        // it. The queue still holds the expired plan's items, so that play really
        // restarts audio; the refetch then fails, nothing rebuilds the queue, and
        // an `.error` announced over it would end the session — parking the
        // accrual, killing the heartbeat and offering the listener a dismissable
        // failure bar — while audio kept coming out of the device.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(plan: fixture.plan, failsAfterRelease: true)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        #expect(await player.awaitSubscriberForTest())

        await player.play()
        await repository.armGate()
        // Expiry-shaped: a URL failure the server answered. A connectivity code
        // no longer reaches the refetch at all (CL-084).
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let recovery = Task { await player.handleItemFailure(error: failure) }

        var turns = 0
        while await repository.recoveryFetchStarted == false, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await repository.recoveryFetchStarted, "the recovery refetch never started")

        // The listener taps play while "Reconnecting…" is on screen.
        await player.play()
        #expect(await AudioTransportFixtures.awaitRate(1, on: player), "the restart never took")
        #expect(await player.isPlaybackRequestedForTest)

        await repository.openGate()
        await recovery.value

        // The terminal announcement is backed by a stopped transport.
        #expect(
            await AudioTransportFixtures.awaitRate(0, on: player),
            "the failure was announced over a running player"
        )
        #expect(await player.isPlaybackRequestedForTest == false)
        #expect(await repository.gateTimedOut == false, "the gate timed out instead of opening")

        await player.stopForSessionBoundary()
        let seen = await collected.value
        let announced = try #require(seen.firstIndex(where: { $0.hasPrefix("error:") }))
        let recovering = try #require(seen.firstIndex(of: "recovering"))
        // The restart under test is the one INSIDE the recovery window — index 0
        // is the `play()` that set the baseline, and matching that one would make
        // the recovery's own opening `pause()` satisfy the claim below.
        let restarted = try #require(seen[recovering..<announced].firstIndex(of: "playing:true"))
        // Requiring the stop between them is the whole claim: the player that was
        // running at `restarted` had been stopped by the time the failure was
        // announced.
        _ = try #require(seen[restarted..<announced].firstIndex(of: "playing:false"))
    }

    // MARK: - A rebuild that stops the audio says so

    @Test("a seek that rebuilds the queue announces the audio it stops")
    func seekAcrossSegmentsAnnouncesTheStopItMakes() async throws {
        // `rebuildQueue` opens with a stop, and it used to be a RAW
        // `player.pause()` that announced nothing. Every caller inherits that:
        // the audio really goes silent for the rebuild (a suspension point — the
        // in-segment `player.seek` — sits inside it), while the model, the lock
        // screen and the 30 s heartbeat all keep claiming playback and crediting
        // the gap to a route that adds every millisecond it is handed
        // (`book-metrics-repo.ts:111`).
        //
        // The restart was no better: `seekInternal` restored playback from
        // `timeControlStatus == .playing`, which answers NO for an item still
        // buffering (`.waitingToPlayAtSpecifiedRate`). A seek made in that state
        // stopped the audio for good, silently, under a UI still showing a pause
        // glyph — the listener's only way out being to tap a control that had
        // become a lie.
        //
        // Both halves are asserted here against a real `AVQueuePlayer` playing
        // real local audio: the stop is announced, and the transport comes back
        // to where the listener left it.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        #expect(await player.awaitSubscriberForTest())

        await player.play()
        #expect(await AudioTransportFixtures.awaitRate(1, on: player), "playback never started")

        // 70 s is inside the SECOND 60 s segment, so this is the rebuilding
        // branch of `seekInternal` rather than an in-segment seek.
        await player.seek(to: 70)

        #expect(
            await AudioTransportFixtures.awaitRate(1, on: player),
            "the seek left the audio stopped under a UI still claiming playback"
        )
        #expect(await player.isPlaybackRequestedForTest)

        // Finishes every continuation so the collector terminates.
        await player.stopForSessionBoundary()
        let seen = await collected.value

        let started = try #require(seen.firstIndex(of: "playing:true"))
        let stopped = try #require(
            seen[started...].firstIndex(of: "playing:false"),
            "the rebuild stopped the audio without saying so"
        )
        _ = try #require(
            seen[stopped...].firstIndex(of: "playing:true"),
            "the seek never announced the playback it restored"
        )
    }

    // MARK: - The other half of the play() guard

    @Test("play announces nothing when the queue holds nothing")
    func playRefusesAnEmptyQueue() async throws {
        // The `player.currentItem != nil` half of the guard in `play()`, which
        // `plan != nil` cannot stand in for: a plan can be loaded while the
        // queue holds no item — every segment dropped, a chapter whose segment
        // list came back empty, or a queue `AVQueuePlayer` has drained. An
        // announcement there starts the wall clock and the 30 s reporting loop
        // over silence, on a route that adds every millisecond it is handed
        // (`book-metrics-repo.ts:111`).
        //
        // A zero-segment plan is how that state is reached deterministically:
        // `rebuildQueue` inserts nothing, so `plan` is non-nil and
        // `currentItem` is nil — exactly the combination the second condition
        // exists for, and the one no other test puts the guard in.
        let repository = FakeAudioRepository(
            plan: .makeFake(bookId: "b-atomic-habits", chapterNumber: 1, segmentDurations: [])
        )
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)
        #expect(await player.currentState.plan?.segments.isEmpty == true)

        let updates = await player.updates()
        let collected = Task { () -> [String] in
            var seen: [String] = []
            for await update in updates {
                if case .playingChanged(let playing) = update {
                    seen.append("playing:\(playing)")
                }
            }
            return seen
        }
        // Asserted, not merely awaited: without a subscriber the emptiness
        // below would be about a stream nobody was listening to.
        #expect(await player.awaitSubscriberForTest())

        await player.play()
        // Neither the intent nor the transport moved.
        #expect(await player.isPlaybackRequestedForTest == false)
        #expect(await player.currentState.rate == 0)

        // Finishes every continuation so the collector terminates.
        await player.stopForSessionBoundary()
        let seen = await collected.value
        // Teardown announces `playing:false`; what never happened is an
        // announcement that this player STARTED.
        #expect(seen == ["playing:false"])
    }
}

// MARK: - Fixtures

/// A plan whose segments are REAL local audio.
///
/// **The rule for this whole suite, not just this file:** a real `AVQueuePlayer`
/// is never pointed at a remote URL. `AudioNarrationPlan.makeFake` builds
/// `https://audio.example.com/…` segments, and every successful `loadChapter`
/// inserts those into the actor's live `AVQueuePlayer` — which then does real DNS
/// and real HTTP from inside the test process, for as many items as the plan has,
/// on whatever network the machine happens to have. That is slow when the network
/// is up and a multi-second stall per item when it is not.
///
/// It also breaks the tests themselves: `AVQueuePlayer` drops items it cannot
/// load, so a plan of unreachable `https` URLs empties the queue a little while
/// after the load, and `play()` — which refuses an empty queue by design — stops
/// being callable. Under parallel suite load that window is easily wide enough to
/// reach, which made the RESTART the recovery tests depend on vanish and the run
/// fail for a reason that had nothing to do with the actor.
enum AudioTransportFixtures {

    /// Real local assets, and the directory holding them.
    struct LocalAudio {
        let plan: AudioNarrationPlan
        let directory: URL

        /// Deletes the assets. Every caller `defer`s this on the line after it
        /// takes the fixture, so a failing assertion cannot leak the directory.
        func cleanUp() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Writes silent LPCM WAVs and returns a plan whose segments play them.
    ///
    /// One file per distinct duration, and the file is as long as the segment
    /// says it is: the timeline is built from those hints, so a seek that lands
    /// inside a segment has to land inside real audio.
    ///
    /// - Returns: the plan and the directory holding it; the caller deletes the
    ///   directory when the test ends.
    static func silentPlan(
        bookId: String = "b-atomic-habits",
        chapterNumber: Int = 1,
        segmentDurations: [Double] = [60, 60]
    ) throws -> LocalAudio {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "AudioTransportTruth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var filesByDuration: [Double: URL] = [:]
        for seconds in segmentDurations where filesByDuration[seconds] == nil {
            let file = directory.appending(path: "silence-\(Int(seconds * 1000)).wav")
            try writeSilence(to: file, seconds: seconds)
            filesByDuration[seconds] = file
        }

        let plan = AudioNarrationPlan(
            bookId: bookId,
            chapterNumber: chapterNumber,
            chapterTitle: "The Habit Loop",
            bookTitle: "Atomic Habits",
            coverEmoji: "⚛️",
            coverColor: "#3B82F6",
            segments: segmentDurations.enumerated().map { index, seconds in
                AudioSegment(
                    segmentId: "silence-\(index)",
                    kind: index == 0 ? .userGreeting : .summary,
                    url: filesByDuration[seconds] ?? directory.appending(path: "missing.wav"),
                    durationSeconds: seconds
                )
            }
        )
        return LocalAudio(plan: plan, directory: directory)
    }

    /// Waits, bounded, for the actor's `AVQueuePlayer` to report `rate`.
    ///
    /// Real audio settles asynchronously — `AVPlayer` applies a rate change on
    /// its own queue — so a read taken the instant the actor returns can still
    /// see the previous rate, which is a flake and not a finding. The bound is
    /// wall-clock (~2 s) and the caller ASSERTS the result: a gate that gave up
    /// quietly would pass a player that never stopped, and one that waited
    /// forever would hang a parallel run instead of failing it.
    static func awaitRate(_ expected: Float, on player: AudioPlayer) async -> Bool {
        for _ in 0..<2_000 {
            if await player.currentState.rate == expected { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await player.currentState.rate == expected
    }

    private static func writeSilence(to url: URL, seconds: Double) throws {
        let sampleRate = 8_000
        let dataSize = Int(Double(sampleRate) * seconds) * 2  // 16-bit mono
        var data = Data()
        func ascii(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        ascii("RIFF"); u32(UInt32(36 + dataSize)); ascii("WAVE")
        ascii("fmt "); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        ascii("data"); u32(UInt32(dataSize))
        data.append(Data(count: dataSize))
        try data.write(to: url)
    }
}

/// Flattens the actor's stream into an ordered log of what it CLAIMED.
///
/// Order is the assertion in both recovery tests — a stop that arrives after the
/// claim it was supposed to make true is exactly the defect — so the log keeps
/// the sequence rather than a set.
enum AudioTransportLog {
    static func collect(_ updates: AsyncStream<AudioPlaybackUpdate>) async -> [String] {
        var seen: [String] = []
        for await update in updates {
            switch update {
            case .playingChanged(let playing): seen.append("playing:\(playing)")
            case .recovering: seen.append("recovering")
            case .planLoaded: seen.append("loaded")
            case .error(let message): seen.append("error:\(message)")
            // A terminal failure that carries its phase (CL-084) is the same
            // claim as `.error`, and is logged as one.
            case .failed(let phase): seen.append("error:\(phase.statusMessage ?? "")")
            default: break
            }
        }
        return seen
    }
}

/// An ``AudioRepository`` whose RECOVERY refetch is held open until the test
/// opens it.
///
/// The window between "`.recovering` announced" and "plan refetched" is where
/// the actor's claim about the transport either is or is not true, and it is
/// invisible to every fake that answers immediately: the model-level
/// `expiryRecoverySilenceIsNotCredited` calls `model.handle(.recovering)`
/// directly and can never observe an `AVQueuePlayer` at all. Holding the fetch
/// open is what makes that window assertable.
actor GatedRecoveryRepository: AudioRepository {

    private let plan: AudioNarrationPlan
    /// When true the held fetch THROWS once opened, which is the recovery's
    /// catch branch — the terminal `.error` over a queue nothing will rebuild.
    private let failsAfterRelease: Bool

    /// How long the held fetch waits to be opened, in 1 ms polls. Raised by a
    /// test that has to make several bounded assertions (each with a wall-clock
    /// bound of its own) while the fetch is still parked: a fixture that gave up
    /// underneath them would end the recovery early and quietly change what the
    /// test is about. It is still a BOUND — a gate nobody opens fails the run
    /// rather than hanging a parallel suite.
    private let holdBound: Int

    private var gateArmed = false
    private var gateOpen = false

    /// True once the gated (recovery) fetch is actually in flight. The tests
    /// wait on this rather than on a delay, so the assertions land inside the
    /// window instead of racing it.
    private(set) var recoveryFetchStarted = false
    /// True if the gate hit its bound instead of being opened. Asserted false by
    /// every test: a fixture that gives up quietly would let the run proceed on a
    /// false premise, and one that waited forever would hang a parallel suite
    /// rather than fail it.
    private(set) var gateTimedOut = false

    init(plan: AudioNarrationPlan, failsAfterRelease: Bool = false, holdBound: Int = 3_000) {
        self.plan = plan
        self.failsAfterRelease = failsAfterRelease
        self.holdBound = holdBound
    }

    /// Arms the gate AFTER the initial load, so only the recovery refetch is
    /// held. Arming rather than counting calls keeps the fixture honest if
    /// anything else (a prefetch) ever fetches in between.
    func armGate() { gateArmed = true }

    func openGate() { gateOpen = true }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        guard gateArmed else { return plan }
        recoveryFetchStarted = true
        // Bounded wait: `holdBound` × 1 ms polls (~3 s by default). `while` over
        // an `await` inside an actor is what lets `openGate()` run at all.
        var waited = 0
        while !gateOpen, waited < holdBound {
            waited += 1
            try? await Task.sleep(for: .milliseconds(1))
        }
        guard gateOpen else {
            gateTimedOut = true
            throw URLError(.timedOut)
        }
        if failsAfterRelease { throw URLError(.networkConnectionLost) }
        return plan
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: KeyedListeningIncrement
    ) async throws {}

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool { true }
}
