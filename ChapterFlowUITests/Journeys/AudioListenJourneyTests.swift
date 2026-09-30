import XCTest

/// W1-AUDIO-DOWNLOADS (CL-021) — a reader can start narration from the reader
/// and control it there.
///
/// Before this package `AudioPlayerModel.play` had no in-app caller: nothing
/// assigned `ReaderModel.onListen`, no other control existed, and the root
/// mini-player sits UNDER the reader's full-screen cover. This journey drives the
/// product's own controls end to end: open a book, start reading, tap Listen in
/// the reader, find the transport inside the reader, and open Now Playing from
/// it to see the chapter playing.
///
/// Hermetic: `CF_STUB_AUDIO=1` makes the stub server answer the plan route with
/// the deployed raw-plan shape whose segments are `file://` URLs to audio the app
/// generates on the simulator, and the entitlement route with a Pro account.
/// Nothing reaches the billable route or the network.
///
/// **Skipped on this branch, with the defect named.** The reader cover does not
/// inherit the player: `AppRootView` injects it with `.environment(…)` on the
/// tab view INSIDE the `.fullScreenCover` modifier (`AppRootView.swift:385`),
/// and a presentation takes its environment from where the presenting modifier
/// sits, not from views nested inside it. So `ReadingFlowView`'s
/// `@Environment(AudioPlayerModel.self)` reads `nil` and offers no Listen — this
/// journey, run at `86c6be2`, timed out waiting for it. The fix is one line in
/// `AppRootView.swift`, which W1-AUDIO-DOWNLOADS may not edit (W1-SOCIAL-CONTRACT
/// owns it this wave): append `.environment(model.sessionCoordinator.audioPlayerModel)`
/// to the `ReadingFlowView(…)` built inside the reader's `.fullScreenCover`
/// (after its closing parenthesis, `:414` at `86c6be2`). With that line and this
/// flag flipped the journey passes — see the W1-AUDIO-DOWNLOADS report. Re-measured
/// at `aad7f59` plus that line: iPhone 17 Pro / iOS 26.5, 1 passed, 0 skipped.
///
/// **On iPad it is blocked upstream of audio.** With the same line, iPad Pro
/// 13-inch (M5) timed out after 20 s waiting for Book Detail: the catalog cannot
/// open a book on iPad (`IPAD-JOURNEY-DETAIL-ENTRY`, docs/ios/IPAD-SUPPORT.md),
/// the pre-existing defect `IPadContextJourneyTests` already skips on. So on iPad
/// this journey skips on that same constant, and closing that defect runs it.
@MainActor
final class AudioListenJourneyTests: JourneyTestCase {

    /// Flip to `true` in the same commit that adds the `AppRootView` line above.
    static let readerCoverReceivesThePlayer = false

    override var journeyLaunchEnvironment: [String: String] {
        [JourneyRobot.stubAudioEnvironmentKey: "1"]
    }

    func testListenFromReaderShowsPlayingTransport() throws {
        guard Self.readerCoverReceivesThePlayer else {
            throw XCTSkip(
                """
                DEFERRED wiring (W1-AUDIO-DOWNLOADS, CL-021): the reader's \
                .fullScreenCover does not inherit the AudioPlayerModel that \
                AppRootView injects inside it (AppRootView.swift:385), so \
                ReadingFlowView offers no Listen. Needed: \
                .environment(model.sessionCoordinator.audioPlayerModel) on the \
                ReadingFlowView built in that cover (AppRootView.swift:414 at \
                86c6be2), then flip readerCoverReceivesThePlayer.
                """
            )
        }
        if UIDevice.current.userInterfaceIdiom == .pad,
           !IPadContextJourneyTests.runsJourneysBlockedByDetailEntry {
            throw XCTSkip(
                """
                BLOCKED by product defect IPAD-JOURNEY-DETAIL-ENTRY \
                (docs/ios/IPAD-SUPPORT.md): on iPad the Library catalog does not \
                open Book Detail, so no journey reaches the reader from it. \
                Measured for this journey on iPad Pro 13-inch (M5) at aad7f59 \
                plus the AppRootView line: timed out after 20 s waiting for \
                Book Detail. Not an audio defect; closing it is \
                IPadContextJourneyTests.runsJourneysBlockedByDetailEntry.
                """
            )
        }
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        robot.startNarrationFromReader()

        // The transport is inside the reader: the reader's own content is still
        // on screen with it.
        robot.waitForReadyReaderTransport()
        XCTAssertTrue(
            robot.positionScrubber.exists,
            "the transport appeared, but not inside the reader"
        )

        robot.openNowPlayingFromReaderTransport()

        // Now Playing is a full-screen cover: it must have a way back.
        robot.closeNowPlaying()
    }
}
