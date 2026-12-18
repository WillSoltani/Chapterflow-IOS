import AIFeature
import CryptoKit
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
// and the storage-cap eviction that calls it (oldest-completed first), exactly
// like the audio files beside it. There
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
        /// and it is what the stored file is NAMED after — see
        /// ``DownloadedSegmentIdentity`` — so a reader can find this segment's
        /// own bytes rather than whichever chapter wrote its slot last.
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

// MARK: - What a downloaded segment file is named after

/// The name a downloaded segment's bytes are filed under: the audio OBJECT they
/// were fetched from, not the role the plan gave them.
///
/// The distinction is the whole point. A `segmentId` names a SLOT in one
/// chapter's narration — the deployed backend gives every chapter of a book the
/// same body ids ("summary", "takeaways", "recap": `audio-narration-core.ts:283,
/// :298, :305` at backend `ef6f6a7ee`) over per-chapter storage keys, and one
/// id, "book-intro", over a per-book key. Naming the file from the id alone
/// therefore wrote every chapter's summary to ONE file, and the last chapter
/// downloaded won: the app claimed a book's audio was fully stored while only
/// one chapter's bodies were on disk, the storage figure counted that single
/// file once per row that named it, and playing it offline would have narrated
/// the WRONG CHAPTER.
///
/// The source object path is what identifies the audio, and it is stable across
/// requests — the presigning query is not part of it. Hashing it keeps the file
/// name short and legal whatever the key looks like; the id is a pure function
/// of the path, so the download that writes a file and the reader that looks for
/// it derive the same name with nothing durable in between.
///
/// The prefix is what separates an object-keyed name from one written by a build
/// before this: no segment id the backend emits begins with it, so
/// ``isObjectKeyed(_:)`` can tell a name that identifies its audio from one that
/// cannot.
enum DownloadedSegmentIdentity {

    static let objectPrefix = "obj_"

    /// The storage id for an object path, or `nil` when the plan named no
    /// object — which is not a name to guess at, only a refusal to make.
    static func storageId(forSourcePath sourcePath: String?) -> String? {
        guard let sourcePath, !sourcePath.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(sourcePath.utf8))
        return objectPrefix + digest.map { String(format: "%02x", $0) }.joined().prefix(40)
    }

    /// The storage id for a plan segment, from the path of the URL it was
    /// fetched from.
    static func storageId(for segment: AudioSegment) -> String? {
        storageId(forSourcePath: segment.url.path)
    }

    /// Whether this stored name identifies the audio it holds.
    ///
    /// False for every segment file written before this package: those names
    /// carry a role, and the bytes behind them cannot be attributed to a chapter
    /// at all.
    static func isObjectKeyed(_ storageId: String) -> Bool {
        storageId.hasPrefix(objectPrefix)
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

    /// Where a 404 from the plan route is remembered for one chapter (V8-03).
    /// Under ``prefix`` with the record suffix, so it is enumerated, counted and
    /// reclaimed with the book's plan records; never read as a plan record.
    static func noAudioKey(bookId: String, chapterNumber: Int) -> String {
        "\(bookPrefix(bookId: bookId))\(chapterNumber).noaudio\(suffix)"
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
    /// number in the inventory, or `nil` when any record's size cannot be read
    /// (unknown, never counted as 0: V1-08).
    static func totalBytes(bookId: String, in fileStore: FileStore) -> Int64? {
        var total: Int64 = 0
        for key in keys(bookId: bookId, in: fileStore) {
            guard let size = DownloadFileSize.read(at: fileStore.url(for: key)) else { return nil }
            total += size
        }
        return total
    }

    /// Removes every plan record for this book, including an interrupted run's.
    static func removeAll(bookId: String, in fileStore: FileStore) {
        for key in keys(bookId: bookId, in: fileStore) {
            try? fileStore.remove(named: key)
        }
    }

    /// The storage ids of this chapter's recorded segments when the record
    /// reads back and EVERY file it names is on the device, else `nil`.
    ///
    /// A chapter that answers here needs no plan GET on a later run (CL-083):
    /// a fresh plan is only ever wanted for fresh URLs to fetch what is
    /// missing, and nothing is.
    static func storedSegmentIds(bookId: String, chapterNumber: Int, in fileStore: FileStore) -> Set<String>? {
        guard let data = try? fileStore.read(named: key(bookId: bookId, chapterNumber: chapterNumber)),
              let record = try? JSONDecoder().decode(DownloadedAudioPlanRecord.self, from: data),
              !record.segments.isEmpty else { return nil }
        var ids: Set<String> = []
        for segment in record.segments {
            guard let storageId = DownloadedSegmentIdentity.storageId(forSourcePath: segment.sourcePath),
                  fileStore.exists(CachedDownloadedSegment.fileStoreKey(segmentId: storageId))
            else { return nil }
            ids.insert(storageId)
        }
        return ids
    }

    /// Whether an earlier run was told this chapter has no narration (404).
    static func isRememberedWithoutAudio(bookId: String, chapterNumber: Int, in fileStore: FileStore) -> Bool {
        fileStore.exists(noAudioKey(bookId: bookId, chapterNumber: chapterNumber))
    }

    /// Remembers a 404 from the plan route for one chapter, so no later run asks
    /// again. Best effort: a marker that cannot be written only costs a later
    /// run that same request, so it does not fail a transfer that is intact.
    static func rememberNoAudio(bookId: String, chapterNumber: Int, in fileStore: FileStore) {
        let note = #"{"chapterNumber":\#(chapterNumber),"answer":"no_audio"}"#
        _ = try? fileStore.write(Data(note.utf8), named: noAudioKey(bookId: bookId, chapterNumber: chapterNumber))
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
    private let holdsDownload: (@Sendable (String) async -> Bool)?

    /// - Parameters:
    ///   - fileStore: the ACCOUNT's download file store
    ///     (`AccountPersistenceResources.downloadFileStore`). It is namespaced
    ///     per account, so one account can never be handed another's downloads.
    ///   - holdsDownload: asks the download owner whether this account holds a
    ///     download for a book at all. It is what separates "this chapter was
    ///     never downloaded" from "there is a download here whose audio this
    ///     build cannot use", and those two need OPPOSITE things said to the
    ///     listener. A book downloaded by a build before this package has no
    ///     plan record, and telling its owner to download what the Downloads
    ///     screen already lists would be an instruction nothing measured
    ///     (AGENTS §15). With no owner to ask, a missing record is
    ///     `undetermined` — unknown is not empty.
    public init(
        fileStore: FileStore,
        holdsDownload: (@Sendable (String) async -> Bool)? = nil
    ) {
        self.fileStore = fileStore
        self.holdsDownload = holdsDownload
    }

    public func downloadedAudio(
        bookId: String,
        chapterNumber: Int
    ) async -> DownloadedAudioAvailability {
        let answer = availability(bookId: bookId, chapterNumber: chapterNumber)
        // Only the "no record at all" answer needs the owner: every other one
        // was read off this device's own files.
        guard case .absent(.notDownloaded) = answer else { return answer }
        guard let holdsDownload else { return .absent(.undetermined) }
        return await holdsDownload(bookId) ? .absent(.undetermined) : answer
    }

    // MARK: - Whose bytes are in that file?
    //
    // Answered by the NAME the download owner filed them under. A downloaded
    // segment's file is named from the audio OBJECT it was fetched from
    // (``DownloadedSegmentIdentity``), so the file a record points at holds that
    // record's audio and nothing else. The segment id alone could not do that
    // job: the deployed backend gives a book's chapters identical body segment
    // ids — "summary", "takeaways", "recap" (`audio-narration-core.ts:283,
    // :298, :305`, read at backend `ef6f6a7ee`) — over PER-CHAPTER storage keys
    // (`chapterBodySegmentS3Key(bookId, chapterNumber, tone, variant, seg)`),
    // and "book-intro" is one id over a per-book key.
    //
    // A record that names NO source object is the one case left that cannot be
    // attributed. It is answered `undetermined`, never `notDownloaded`: the
    // owner was asked and could not say whose bytes those are, and that is the
    // one absence which promises the listener nothing.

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

        var segments: [AudioSegment] = []
        var mediaTypes: [String: String] = [:]
        for segment in record.segments {
            // No source object recorded, so no file on this device can be shown
            // to hold THIS segment's audio.
            guard let storageId = DownloadedSegmentIdentity.storageId(
                forSourcePath: segment.sourcePath
            ) else { return .absent(.undetermined) }
            let fileKey = CachedDownloadedSegment.fileStoreKey(segmentId: storageId)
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
