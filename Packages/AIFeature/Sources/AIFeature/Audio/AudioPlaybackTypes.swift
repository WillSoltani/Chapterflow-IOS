import Foundation
import Models

/// Point-in-time snapshot of ``AudioPlayer`` state for UI hydration.
public struct AudioPlayerSnapshot: Sendable {
    public let globalTime: Double
    public let timeline: AudioTimeline
    public let segmentIndex: Int
    public let isPlaying: Bool
    public let rate: Float
    public let plan: AudioNarrationPlan?
}

/// Playback phase broadcast by ``AudioPlayer`` via its `AsyncStream`.
public enum AudioPlaybackUpdate: Sendable {
    /// A chapter's plan is loaded and the queue is built.
    ///
    /// `downloaded` is what the actor RESOLVED for the chapter this update
    /// carries — never what a caller wanted. It rides on the update because it
    /// changes underneath the model: an auto-advance loads the next chapter
    /// inside the actor, and expiry recovery refetches from the network, so a
    /// flag read once at `play()` goes stale and keeps "plays without a
    /// connection" on screen over a chapter that is streaming.
    ///
    /// It defaults to `false` so a producer that has nothing to say cannot
    /// accidentally over-claim: under-claiming costs a badge, over-claiming
    /// sends a listener offline on a promise the device cannot keep.
    case planLoaded(AudioNarrationPlan, AudioTimeline, downloaded: Bool = false)
    case timeUpdated(globalTime: Double, segmentIndex: Int)
    case playingChanged(Bool)
    case rateChanged(Float)
    case segmentChanged(Int)
    case chapterEnded(bookId: String, chapterNumber: Int)
    case error(String)
    case recovering
}

/// Sleep-timer option presented in the UI and stored in ``AudioPlayerModel``.
public enum SleepTimerOption: Sendable, Equatable, CaseIterable, Hashable {
    case off
    case endOfChapter
    case minutes(Int)

    public static let allCases: [SleepTimerOption] = [
        .off, .endOfChapter,
        .minutes(5), .minutes(10), .minutes(15), .minutes(20),
        .minutes(30), .minutes(45), .minutes(60)
    ]

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .endOfChapter: return "End of chapter"
        case .minutes(let minutes): return "\(minutes) min"
        }
    }
}
