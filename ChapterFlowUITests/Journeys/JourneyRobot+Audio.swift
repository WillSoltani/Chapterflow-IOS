import XCTest

/// The narration surface (W1-AUDIO-DOWNLOADS, CL-021): the reader's Listen
/// control, the in-reader transport, and the Now Playing screen it opens.
///
/// Every step is a bounded wait that fails with what was on screen; nothing here
/// silently does nothing when its target never appears.
extension JourneyRobot {

    /// The launch-environment key that serves a narration plan and a Pro
    /// entitlement (`ChapterFlow/TestSupport/CFStubAudioRoutes.swift`). The plan's
    /// segments are `file://` URLs to audio generated on the device, so no
    /// journey ever reaches the billable plan route or the network.
    static let stubAudioEnvironmentKey = "CF_STUB_AUDIO"

    /// The toolbar's Listen control (`ReadingFlowView.listenControl`).
    var readerListenControl: XCUIElement {
        app.buttons["reader.listen"]
    }

    /// The transport mounted inside the reader cover (`ReadingFlowView.narrationTransport`).
    var readerAudioTransport: XCUIElement {
        app.buttons["reader.audioTransport"]
    }

    /// Now Playing's play/pause control, which names what the player is doing.
    var nowPlayingPauseControl: XCUIElement {
        app.buttons["Pause"]
    }

    /// Now Playing's forward skip: present only on that screen, so it tells the
    /// reader's mini-player apart from Now Playing itself.
    var nowPlayingSkipForward: XCUIElement {
        app.buttons["Skip forward 15 seconds"]
    }

    /// Taps Listen in the reader. The control is offered only once the account's
    /// Pro entitlement is server-confirmed, so its appearance is itself part of
    /// what is being proved.
    func startNarrationFromReader(file: StaticString = #filePath, line: UInt = #line) {
        tap(readerListenControl, "the reader's Listen control", timeout: 40, file: file, line: line)
    }

    /// Waits until the in-reader transport shows a chapter that is ready — not
    /// preparing and not failed.
    func waitForReadyReaderTransport(file: StaticString = #filePath, line: UInt = #line) {
        waitUntil("the in-reader transport to show a loaded chapter", timeout: 40, file: file, line: line) {
            let transport = self.readerAudioTransport
            guard transport.exists, transport.isHittable else { return false }
            let label = transport.label
            return label.hasPrefix("Audio player")
                && !label.contains("Preparing") && !label.contains("unavailable")
        }
    }

    /// Scrolls the frontmost scroll view until `element` can be tapped.
    ///
    /// Bounded twice over: at most `ceiling` swipes, then a waited assertion that
    /// fails naming how many it took. At AX5 Book Detail and Now Playing are
    /// both taller than the screen.
    func reveal(
        _ element: XCUIElement,
        _ description: String,
        ceiling: Int = 6,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        waitUntil("\(description) to be laid out", file: file, line: line) { element.exists }
        var swipes = 0
        while !element.isHittable, swipes < ceiling {
            guard checkBudget("scrolling to \(description)", file: file, line: line) else { return }
            app.scrollViews.firstMatch.swipeUp()
            swipes += 1
        }
        waitUntil("\(description) to be reachable — not after \(swipes) swipes", timeout: 10, file: file, line: line) {
            element.isHittable
        }
    }

    /// Opens Now Playing from the in-reader transport and waits for it to say
    /// the chapter is playing.
    func openNowPlayingFromReaderTransport(file: StaticString = #filePath, line: UInt = #line) {
        tap(readerAudioTransport, "the in-reader transport", file: file, line: line)
        waitUntil("Now Playing to report the chapter playing", timeout: 30, file: file, line: line) {
            self.nowPlayingSkipForward.exists && self.nowPlayingPauseControl.exists
        }
    }

    /// Closes Now Playing with its own control and waits to be back in the
    /// reader, the transport still there.
    func closeNowPlaying(file: StaticString = #filePath, line: UInt = #line) {
        tap(app.buttons["Close Now Playing"], "Now Playing's Close control", file: file, line: line)
        waitUntil("the reader and its transport to be back", timeout: 20, file: file, line: line) {
            !self.nowPlayingSkipForward.exists && self.readerAudioTransport.isHittable
        }
    }
}
