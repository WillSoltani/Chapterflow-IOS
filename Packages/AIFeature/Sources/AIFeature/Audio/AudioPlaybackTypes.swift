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
    case planLoaded(AudioNarrationPlan, AudioTimeline)
    case timeUpdated(globalTime: Double, segmentIndex: Int)
    case playingChanged(Bool)
    case rateChanged(Float)
    case segmentChanged(Int)
    case chapterEnded(bookId: String, chapterNumber: Int)
    case error(String)
    /// A terminal failure that already knows its phase — the offline phases a
    /// mid-chapter connectivity loss lands in, and a refresh that could not be
    /// made (CL-084). Handled exactly like ``error(_:)``: the transport is
    /// stopped BEFORE this is emitted, and the model stops measuring.
    case failed(AudioPlayerPhase)
    case recovering
    /// The actor stopped on its own and will start nothing by itself: the
    /// chapter ended with no auto-advance, or the sleep timer stopped it.
    /// Follows the `.playingChanged(false)` of that stop. The model answers by
    /// releasing the audio session (CL-020).
    case playbackEnded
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

// MARK: - What a download can play, asked READ-ONLY
//
// WP-AUDIO-OFFLINE-01 (drift ledger: audio-plan.get [offline_playback]).
//
// `DownloadManager` / `DownloadInventory` own every downloaded byte: what is
// stored, what it costs, what deleting reclaims. This file is the one-way
// window AIFeature looks through — a protocol AIFeature declares and something
// in LibraryFeature (or the composition root) implements. There is deliberately
// NO write side. An earlier attempt at offline playback wrote its own plan store
// from AIFeature and produced exactly the defect WP-DL-02 removed: bytes on disk
// that no inventory counted and no "delete downloads" reclaimed.

/// A chapter whose audio is on this device right now, ready to be queued.
///
/// The plan's segment URLs are LOCAL FILE URLs, re-derived at read time from the
/// files the download owner actually holds — never a stored presigned URL, which
/// expires within the hour and would send a "playable offline" chapter at a dead
/// remote host.
public struct DownloadedAudioChapter: Sendable, Equatable {

    /// The plan, in the order the chapter is narrated in.
    public let plan: AudioNarrationPlan

    /// Segment id → the media type its file holds, as the download recorded it.
    ///
    /// Not decoration, and not a guess. The download store names its files
    /// after the audio object they hold and with **no extension**, and
    /// `AVURLAsset` refuses such a
    /// URL outright (`AVFoundationErrorDomain -11828`, "This media format is not
    /// supported") — the downloaded bytes are unplayable without a type hint.
    /// The hint has to be RIGHT, not merely present: a hint naming the wrong
    /// container fails to open too (`audio/mpeg` over MPEG-4 bytes was measured
    /// as `-11800`), so what is passed is the type that segment's own download
    /// recorded.
    public let mediaTypes: [String: String]

    public init(plan: AudioNarrationPlan, mediaTypes: [String: String]) {
        self.plan = plan
        self.mediaTypes = mediaTypes
    }
}

/// Why a chapter cannot be played from this device's downloads.
///
/// `undetermined` is not a synonym for `notDownloaded`, and keeping them apart
/// is the honest-state rule (unknown != empty): a store that could not be read
/// has not told us the chapter is missing, so nothing may tell the listener to
/// download something they may already have.
public enum DownloadedAudioAbsence: Sendable, Equatable {
    /// No download record for this chapter exists.
    case notDownloaded
    /// A record exists, but the device no longer holds every segment it names —
    /// an interrupted transfer, or an eviction that took part of a book.
    case incomplete
    /// The download owner could not be asked, or could not answer.
    case undetermined
}

/// What the download owner says about one chapter's audio.
public enum DownloadedAudioAvailability: Sendable, Equatable {
    case playable(DownloadedAudioChapter)
    case absent(DownloadedAudioAbsence)

    /// The absence to report for a load that had to go to the network.
    ///
    /// `playable` never reaches a fetch — it returns before one — so it maps to
    /// `undetermined` rather than to a claim this path did not establish.
    public var absence: DownloadedAudioAbsence {
        switch self {
        case .playable: return .undetermined
        case .absent(let absence): return absence
        }
    }
}

/// The read-only view of the download owner's audio.
///
/// Implementations MUST rebuild from what is on disk at the moment they are
/// asked and MUST answer `.absent(.incomplete)` unless every segment the chapter
/// names is still present: a partially evicted chapter that reported itself
/// playable would start, play what survived, and stop mid-sentence.
public protocol DownloadedAudioPlanProviding: Sendable {
    func downloadedAudio(bookId: String, chapterNumber: Int) async -> DownloadedAudioAvailability
}

/// Where the audio in the queue came from.
///
/// Derived from the plan that is actually loaded rather than tracked alongside
/// it, so the badge cannot claim a download while remote segments are playing.
public enum AudioPlaybackSource: Sendable, Equatable {
    case streaming
    case download

    /// The badge the player surfaces, or `nil` when there is nothing to say.
    ///
    /// Streaming is the unremarkable case and says nothing; a chapter coming off
    /// the device is worth stating, because it is what makes the audio keep
    /// working when the connection does not.
    public var badgeText: String? {
        switch self {
        case .streaming: return nil
        case .download: return "Downloaded"
        }
    }

    public var badgeSymbolName: String? {
        switch self {
        case .streaming: return nil
        case .download: return "arrow.down.circle.fill"
        }
    }
}

/// A chapter load that failed, carrying what the download owner said.
///
/// The error alone cannot tell the listener what to do: "you're offline" is the
/// same sentence whether the book was never downloaded (download it), whether
/// part of the download is gone (download it again), or whether the store could
/// not be read at all (nothing to promise). The availability established BEFORE
/// the fetch is what separates them, so it travels with the failure.
struct AudioChapterLoadFailure: Error {
    let underlying: any Error
    let absence: DownloadedAudioAbsence
}
