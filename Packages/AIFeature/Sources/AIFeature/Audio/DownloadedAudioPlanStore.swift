import Foundation
import Models
import Persistence

/// The narration plan of a chapter that has actually been DOWNLOADED.
///
/// A downloaded chapter is bytes plus an order. `DownloadManager` stores the
/// bytes (`audio_<segmentId>`, `CachedDownloadedSegment.fileStoreKey`), but the
/// plan — the sequence, the roles, the durations, the titles — used to exist
/// only in the response of a live plan fetch. A chapter whose every segment was
/// on the device therefore still could not start with the radio off, and none of
/// it may be invented: the order and the roles ARE the chapter.
///
/// This is that missing half. It is written by the producer that already fetched
/// the plan — the download itself — and read back by
/// ``AudioRepository/downloadedPlan(bookId:chapterNumber:)``.
///
/// Three rules the format exists to keep:
///
/// * **No presigned URL is ever written to disk.** `Endpoints.getAudioPlanFreshURLs`
///   forbids caching them across sessions, and a cached one is expired by the
///   time it would be used. The record stores segment IDENTITY only, and every
///   URL is re-derived at READ time from the file actually present. That also
///   removes a race: a plan can only be returned for segments the device holds
///   at the instant it is asked, so an eviction between the check and the queue
///   rebuild cannot fall back to a dead remote URL.
/// * **One owner for the download store.** These files live in
///   `DownloadManager`'s root, so their names are enumerable by book prefix and
///   that owner can size them in its inventory and reclaim them on delete. A
///   file it cannot count, evict or delete is exactly what removing
///   `downloadChapter` was about; the same rule has to hold for metadata.
/// * **A stream is not a download.** Nothing writes here on a plan fetch.
///   Playing a chapter online leaves no segment bytes behind, so a plan cached
///   from a stream could never make that chapter playable offline — and, because
///   the deployed route personalises the greeting segment by time of day
///   (`audio/route.ts:573`), a plan cached at 9am names a greeting a download
///   performed at 8pm never fetched.
public enum DownloadedAudioPlanStore {

    /// The shared prefix of every plan record, used to recognise them in the
    /// download root.
    public static let fileNamePrefix = "audio-plan_"

    /// The file name holding one chapter's plan record.
    ///
    /// The book id is reduced to path-safe characters so an id carrying `/` or
    /// `..` cannot escape the store, and a digest of the FULL id is appended so
    /// two different ids cannot reduce to one name and serve each other's
    /// chapters.
    ///
    /// The digest is FNV-1a, not `Hasher`: `Hasher` is seeded per process, so a
    /// name derived from it would not survive a relaunch — which is the only
    /// moment this record exists for.
    public static func fileName(bookId: String, chapterNumber: Int) -> String {
        "\(bookFileNamePrefix(bookId: bookId))\(chapterNumber).json"
    }

    /// The prefix shared by every chapter record of one book.
    public static func bookFileNamePrefix(bookId: String) -> String {
        let safe = String(bookId.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        var digest: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in Data(bookId.utf8) {
            digest ^= UInt64(byte)
            digest = digest &* 0x100_0000_01b3
        }
        return "\(fileNamePrefix)\(safe.prefix(48))_\(String(digest, radix: 36))_"
    }

    /// Every plan record this store holds for one book.
    ///
    /// Enumerated rather than derived from a chapter list so the download owner
    /// can reclaim records left by an interrupted run, or by an older build,
    /// without needing a manifest it may no longer have.
    public static func fileNames(bookId: String, in store: FileStore) -> [String] {
        let prefix = bookFileNamePrefix(bookId: bookId)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: store.root.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }
    }

    /// Total bytes this book's plan records occupy, so the storage figure the
    /// user is shown counts what deleting the download would really free.
    public static func storedBytes(bookId: String, in store: FileStore) -> Int64 {
        fileNames(bookId: bookId, in: store).reduce(Int64(0)) { total, name in
            let attributes = try? FileManager.default
                .attributesOfItem(atPath: store.url(for: name).path)
            return total + ((attributes?[.size] as? Int64) ?? 0)
        }
    }

    /// Records the plan of a chapter being downloaded. Best effort by contract:
    /// a failure here costs a later offline start, never the transfer itself.
    @discardableResult
    public static func save(_ plan: AudioNarrationPlan, in store: FileStore) -> Bool {
        do {
            let data = try JSONEncoder().encode(Record(plan))
            try store.write(
                data,
                named: fileName(bookId: plan.bookId, chapterNumber: plan.chapterNumber)
            )
            return true
        } catch {
            return false
        }
    }

    /// Removes every plan record of one book. Returns the names it removed.
    @discardableResult
    public static func removeAll(bookId: String, in store: FileStore) -> [String] {
        let names = fileNames(bookId: bookId, in: store)
        for name in names { try? store.remove(named: name) }
        return names
    }

    /// Rebuilds one chapter's plan from its record, resolving every segment to
    /// the file that is on disk RIGHT NOW.
    ///
    /// Returns `nil` — "not playable offline", never "not downloaded" — when
    /// there is no record, when the record belongs to another chapter, or when
    /// any one segment file is missing. A partial download is not a download
    /// (AGENTS §15), and answering otherwise would send playback at URLs the
    /// record deliberately does not contain.
    public static func load(
        bookId: String,
        chapterNumber: Int,
        in store: FileStore,
        resolveSegmentURL: (String) -> URL?
    ) -> AudioNarrationPlan? {
        guard let data = try? store.read(named: fileName(bookId: bookId, chapterNumber: chapterNumber)),
              let record = try? JSONDecoder().decode(Record.self, from: data)
        else { return nil }
        // The name is a sanitised derivation, so verify the identity the record
        // actually carries rather than trusting the file it was found under.
        guard record.bookId == bookId,
              record.chapterNumber == chapterNumber,
              !record.segments.isEmpty
        else { return nil }

        var segments: [AudioSegment] = []
        segments.reserveCapacity(record.segments.count)
        for segment in record.segments {
            guard let url = resolveSegmentURL(segment.segmentId) else { return nil }
            segments.append(AudioSegment(
                segmentId: segment.segmentId,
                kind: segment.kind,
                url: url,
                durationSeconds: segment.durationSeconds
            ))
        }
        return AudioNarrationPlan(
            bookId: record.bookId,
            chapterNumber: record.chapterNumber,
            chapterTitle: record.chapterTitle,
            bookTitle: record.bookTitle,
            coverEmoji: record.coverEmoji,
            coverColor: record.coverColor,
            segments: segments
        )
    }

    // MARK: - Record

    /// The stored shape. Deliberately NOT `AudioNarrationPlan`: that type
    /// carries a non-optional presigned `url` per segment, and encoding it is
    /// what would put short-lived credentials on disk.
    private struct Record: Codable {
        /// Bumped when the shape changes. An unreadable or older record decodes
        /// to `nil`, which costs one plan fetch — never a wrong plan.
        let version: Int
        let bookId: String
        let chapterNumber: Int
        let chapterTitle: String?
        let bookTitle: String?
        let coverEmoji: String?
        let coverColor: String?
        let segments: [Segment]

        struct Segment: Codable {
            let segmentId: String
            let kind: AudioSegmentKind
            let durationSeconds: Double?
        }

        init(_ plan: AudioNarrationPlan) {
            version = 1
            bookId = plan.bookId
            chapterNumber = plan.chapterNumber
            chapterTitle = plan.chapterTitle
            bookTitle = plan.bookTitle
            coverEmoji = plan.coverEmoji
            coverColor = plan.coverColor
            segments = plan.segments.map {
                Segment(
                    segmentId: $0.segmentId,
                    kind: $0.kind,
                    durationSeconds: $0.durationSeconds
                )
            }
        }
    }
}
