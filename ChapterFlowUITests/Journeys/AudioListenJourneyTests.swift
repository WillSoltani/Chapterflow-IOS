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
@MainActor
final class AudioListenJourneyTests: JourneyTestCase {

    override var journeyLaunchEnvironment: [String: String] {
        [JourneyRobot.stubAudioEnvironmentKey: "1"]
    }

    func testListenFromReaderShowsPlayingTransport() throws {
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
