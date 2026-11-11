import Foundation
import SwiftData

/// Records a single audio segment file that has been downloaded and stored locally.
///
/// Added in schema V7; `fileSize` became optional in ``FrozenSchemaV9``. The actual audio file lives in the FileStore under
/// the key `audio_<segmentId>`. Querying by `bookId` lets the DownloadManager
/// identify which segments still need downloading when resuming an interrupted run.
@Model
public final class CachedDownloadedSegment {
    /// Stable segment identifier — also the FileStore file key prefix.
    @Attribute(.unique) public var segmentId: String
    public var bookId: String
    public var chapterNumber: Int
    public var userId: String
    /// The file's size in bytes as measured when it landed, or `nil` when the
    /// file system would not say (V1-08). `nil` is unknown, never zero: storage
    /// totals and the cap treat a download holding such a segment as unmeasured.
    public var fileSize: Int64?
    public var downloadedAt: Date

    public init(
        segmentId: String,
        bookId: String,
        chapterNumber: Int,
        userId: String,
        fileSize: Int64?,
        downloadedAt: Date = Date()
    ) {
        self.segmentId = segmentId
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.userId = userId
        self.fileSize = fileSize
        self.downloadedAt = downloadedAt
    }

    /// The FileStore key used to store/retrieve the audio file for this segment.
    public static func fileStoreKey(segmentId: String) -> String {
        "audio_\(segmentId)"
    }
}
