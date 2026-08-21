import AIFeature
import Foundation
import Models
import Persistence

// MARK: - The plan a downloaded chapter needs to start offline
//
// WP-AUDIO-OFFLINE-01 (drift ledger: audio-plan.get [offline_playback]).
//
// `DownloadManager` already fetches every chapter's narration plan on its way to
// the segments, and it is the ONLY thing that ever sees that plan for a
// downloaded book. The order the segments are narrated in, their roles and their
// durations cannot be invented later and cannot be re-fetched with no
// connection — so the transfer writes them down here, in the file store it
// already owns, and this file is the only writer.
//
// What is deliberately NOT written: the presigned URLs. They expire within the
// hour, so a cache of them would send a chapter that says "playable offline" at
// a dead host. Every URL is re-derived at READ time from the file the download
// owner is holding at that instant.
//
// Because the record lives in the download file store, it is counted by
// `DownloadInventory.reconcile` — which adds `totalBytes(bookId:in:)` below to
// `record.totalBytes` — and reclaimed by `DownloadManager.deleteBookDownload`
// and the LRU pass that calls it, exactly like the audio files beside it. There
// is no second store and no second writer — that is the invariant WP-DL-02
// spent three rounds establishing.

/// One chapter's narration identities, as the download recorded them.
struct DownloadedAudioPlanRecord: Codable, Sendable, Equatable {

    /// One segment, in narration order (the array's order IS the order).
    struct Segment: Codable, Sendable, Equatable {
        let segmentId: String
        let kind: AudioSegmentKind
        let durationSeconds: Double?
        /// The PATH of the object this segment's bytes were fetched from — the
        /// storage key, with the presigning query deliberately dropped because
        /// it differs on every request and expires.
        ///
        /// It is the only thing recorded here that identifies the AUDIO rather
        /// than the slot it was filed under, and it does two jobs. It carries
        /// the file's format (see ``DownloadedAudioPlanFile/mediaType(forPath:)``),
        /// and it is what lets a reader notice that two chapters filed
        /// DIFFERENT audio under one file name — see
        /// ``DownloadedAudioPlanStore``.
        let sourcePath: String?
    }

    let bookId: String
    let chapterNumber: Int
    let chapterTitle: String?
    let bookTitle: String?
    let coverEmoji: String?
    let coverColor: String?
    let segments: [Segment]

    init(plan: AudioNarrationPlan) {
        bookId = plan.bookId
        chapterNumber = plan.chapterNumber
        chapterTitle = plan.chapterTitle
        bookTitle = plan.bookTitle
        coverEmoji = plan.coverEmoji
        coverColor = plan.coverColor
        segments = plan.segments.map { segment in
            Segment(
                segmentId: segment.segmentId,
                kind: segment.kind,
                durationSeconds: segment.durationSeconds,
                sourcePath: segment.url.path.isEmpty ? nil : segment.url.path
            )
        }
    }
}

// MARK: - Where the record lives, and what it costs

/// Naming, enumeration, sizing and removal of the plan records — the four
/// things that make them ordinary downloaded bytes rather than a hidden store.
enum DownloadedAudioPlanFile {

    /// Every record starts with this, so a book's records are enumerable from
    /// the directory alone. That matters for an INTERRUPTED run: its leftovers
    /// have no row anywhere, and bytes nothing can enumerate are bytes nothing
    /// can reclaim.
    static let prefix = "audioplan_"
    private static let suffix = ".json"

    static func key(bookId: String, chapterNumber: Int) -> String {
        "\(bookPrefix(bookId: bookId))\(chapterNumber)\(suffix)"
    }

    static func bookPrefix(bookId: String) -> String {
        "\(prefix)\(encoded(bookId))_"
    }

    /// Percent-encoding down to alphanumerics keeps the mapping INJECTIVE: two
    /// different book ids cannot produce the same file name, and the `_`
    /// separator cannot appear inside the encoded id (it encodes to `%5F`).
    private static func encoded(_ bookId: String) -> String {
        bookId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? bookId
    }

    /// Every record file name in this account's store, whatever book it is for.
    static func allKeys(in fileStore: FileStore) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: fileStore.root.path
        )) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }
    }

    /// The record file names this account holds for one book.
    static func keys(bookId: String, in fileStore: FileStore) -> [String] {
        let prefix = bookPrefix(bookId: bookId)
        return allKeys(in: fileStore).filter { $0.hasPrefix(prefix) }
    }

    /// What this book's plan records occupy, re-read from disk like every other
    /// number in the inventory.
    static func totalBytes(bookId: String, in fileStore: FileStore) -> Int64 {
        keys(bookId: bookId, in: fileStore).reduce(Int64(0)) { total, key in
            let attributes = try? FileManager.default.attributesOfItem(
                atPath: fileStore.url(for: key).path
            )
            return total + ((attributes?[.size] as? Int64) ?? 0)
        }
    }

    /// Removes every plan record for this book, including an interrupted run's.
    static func removeAll(bookId: String, in fileStore: FileStore) {
        for key in keys(bookId: bookId, in: fileStore) {
            try? fileStore.remove(named: key)
        }
    }

    /// Writes one chapter's record. Called only by the transfer that stores the
    /// segments, in the same run.
    static func write(_ plan: AudioNarrationPlan, in fileStore: FileStore) throws {
        let data = try JSONEncoder().encode(DownloadedAudioPlanRecord(plan: plan))
        try fileStore.write(data, named: key(bookId: plan.bookId, chapterNumber: plan.chapterNumber))
    }

    /// The media type a downloaded segment's extensionless file needs before
    /// `AVURLAsset` will open it at all, taken from the recorded source path.
    ///
    /// The hint must be RIGHT, not merely present. Measured on this toolchain:
    /// an extensionless local file with no hint fails to open at all
    /// (`AVFoundationErrorDomain -11828`, "This media format is not
    /// supported"), and a hint naming the WRONG container — `audio/mpeg` over
    /// MPEG-4 bytes — fails too (`-11800`). Neither silently mis-plays, which is
    /// why the recorded path is used rather than a constant.
    ///
    /// The default arm covers a path with no extension and one this table does
    /// not know, and it is not a guess about an unknown file: every storage key
    /// the deployed route writes ends in `.mp3` and is written with
    /// `ContentType: "audio/mpeg"` (`audio-narration-core.ts:100-114` and
    /// `.../audio/route.ts:143, :338, :611`, read at backend `ef6f6a7ee`), so a
    /// path this table cannot name is an MP3 unless that route changes — and if
    /// it does, the recorded path of the new format is what is used. Being
    /// wrong there costs a refusal, not a mis-play.
    static func mediaType(forPath sourcePath: String?) -> String {
        let pathExtension = sourcePath.map {
            URL(fileURLWithPath: $0).pathExtension.lowercased()
        }
        switch pathExtension {
        case "m4a", "m4b", "mp4": return "audio/mp4"
        case "aac", "adts": return "audio/aac"
        case "wav", "wave": return "audio/wav"
        case "aif", "aiff": return "audio/aiff"
        case "flac": return "audio/flac"
        case "caf": return "audio/x-caf"
        case "opus", "ogg": return "audio/ogg"
        default: return "audio/mpeg"
        }
    }
}

// MARK: - The read-only window AIFeature looks through

/// Rebuilds a downloaded chapter's plan from the files on disk RIGHT NOW.
///
/// Read-only by construction: it holds the download file store and nothing that
/// can write to it. It is handed to `AudioPlayer` as an
/// ``DownloadedAudioPlanProviding``, so AIFeature can play what the download
/// owner stored without ever reaching into the download directory itself.
public struct DownloadedAudioPlanStore: DownloadedAudioPlanProviding {

    private let fileStore: FileStore

    /// - Parameter fileStore: the ACCOUNT's download file store
    ///   (`AccountPersistenceResources.downloadFileStore`). It is namespaced per
    ///   account, so one account can never be handed another's downloads.
    public init(fileStore: FileStore) {
        self.fileStore = fileStore
    }

    public func downloadedAudio(
        bookId: String,
        chapterNumber: Int
    ) async -> DownloadedAudioAvailability {
        availability(bookId: bookId, chapterNumber: chapterNumber)
    }

    // MARK: - Whose bytes are in that file?
    //
    // The download store files a segment's audio under
    // `CachedDownloadedSegment.fileStoreKey(segmentId:)` — "audio_<segmentId>",
    // and NOTHING else. That name is not unique to a chapter, and the deployed
    // backend emits body segment ids that are constant across a book's chapters:
    // "summary", "takeaways", "recap" (`audio-narration-core.ts:283, :298,
    // :305`, read at backend `ef6f6a7ee`) over per-chapter storage keys
    // (`chapterBodySegmentS3Key(bookId, chapterNumber, tone, variant, seg)`).
    // Downloading a multi-chapter book therefore writes every chapter's summary
    // to ONE file and the last chapter wins, and the shared name "book-intro" is
    // contested across books the same way.
    //
    // Measured, not inferred: a two-chapter download leaves `audio_summary`
    // holding chapter 2's audio while chapter 1's row and record still name it.
    // Playing that offline would narrate the WRONG CHAPTER — a silent
    // wrong-content failure, which is worse than the silence this package
    // exists to remove.
    //
    // Fixing the file naming is the download owner's, needs an on-disk
    // migration of every existing download, and is recorded and routed as
    // audio-plan.get [segment_identity] in the contract drift ledger. Until it
    // lands, this reader FAILS CLOSED: a segment whose recorded source object
    // differs between any two records on this device is unattributable, and an
    // unattributable chapter is never called playable. `undetermined` is the
    // honest absence — the owner was asked and could not say whose bytes those
    // are — and it is the one absence that promises the listener nothing.

    /// Segment ids whose recorded source object is NOT the same in every plan
    /// record on this device, and whose single file therefore cannot be
    /// attributed to any one chapter.
    private func contestedSegmentIds() -> Set<String> {
        var sources: [String: String] = [:]
        var contested: Set<String> = []
        for key in DownloadedAudioPlanFile.allKeys(in: fileStore) {
            guard let data = try? fileStore.read(named: key),
                  let record = try? JSONDecoder().decode(
                      DownloadedAudioPlanRecord.self, from: data
                  )
            else { continue }
            for segment in record.segments {
                // A record that names no source cannot vouch for the file, so it
                // cannot clear it either.
                guard let path = segment.sourcePath else {
                    contested.insert(segment.segmentId)
                    continue
                }
                if let seen = sources[segment.segmentId] {
                    if seen != path { contested.insert(segment.segmentId) }
                } else {
                    sources[segment.segmentId] = path
                }
            }
        }
        return contested
    }

    /// The same answer, synchronously — the whole read is a file read and a few
    /// existence checks, so there is nothing to suspend on.
    func availability(bookId: String, chapterNumber: Int) -> DownloadedAudioAvailability {
        let key = DownloadedAudioPlanFile.key(bookId: bookId, chapterNumber: chapterNumber)
        guard fileStore.exists(key) else { return .absent(.notDownloaded) }
        guard let data = try? fileStore.read(named: key),
              let record = try? JSONDecoder().decode(DownloadedAudioPlanRecord.self, from: data)
        else {
            // The record is here and unreadable. That is not "not downloaded":
            // the segments may all be present, and telling the listener to
            // download a book they already have would be a claim nothing
            // measured. `undetermined` is the honest answer (AGENTS §13).
            return .absent(.undetermined)
        }
        guard !record.segments.isEmpty else { return .absent(.incomplete) }

        let contested = contestedSegmentIds()
        guard record.segments.allSatisfy({ !contested.contains($0.segmentId) }) else {
            return .absent(.undetermined)
        }

        var segments: [AudioSegment] = []
        var mediaTypes: [String: String] = [:]
        for segment in record.segments {
            let fileKey = CachedDownloadedSegment.fileStoreKey(segmentId: segment.segmentId)
            // EVERY segment, or nothing. A chapter missing one segment would
            // otherwise start, play what survived and stop mid-sentence — and
            // report itself as available offline while doing it.
            guard fileStore.exists(fileKey) else { return .absent(.incomplete) }
            segments.append(AudioSegment(
                segmentId: segment.segmentId,
                kind: segment.kind,
                // Re-derived HERE rather than stored: an eviction between the
                // check above and the queue rebuild is the only window left, and
                // a stored URL would additionally have been a presigned one that
                // expired hours ago.
                url: fileStore.url(for: fileKey),
                durationSeconds: segment.durationSeconds
            ))
            mediaTypes[segment.segmentId] = DownloadedAudioPlanFile.mediaType(
                forPath: segment.sourcePath
            )
        }

        return .playable(DownloadedAudioChapter(
            plan: AudioNarrationPlan(
                bookId: record.bookId,
                chapterNumber: record.chapterNumber,
                chapterTitle: record.chapterTitle,
                bookTitle: record.bookTitle,
                coverEmoji: record.coverEmoji,
                coverColor: record.coverColor,
                segments: segments
            ),
            mediaTypes: mediaTypes
        ))
    }
}
