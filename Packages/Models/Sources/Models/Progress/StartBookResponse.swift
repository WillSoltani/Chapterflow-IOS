/// Reply to `POST /book/me/books/{bookId}/start`.
///
/// The deployed route answers `200` with
/// `{bookId, entitlement{plan, proStatus, freeBookSlots, unlockedBookIds},
/// progress{pinnedBookVersion, currentChapterNumber, unlockedThroughChapterNumber,
/// completedChapters}}` (`app/app/api/book/me/books/[bookId]/start/route.ts:37-51`).
/// It carries no `state`: the reading state is read afterwards from
/// `GET /book/me/books/{bookId}/state` (``BookStateGetResponse``).
///
/// The `2xx` itself confirms the start, so decoding never fails on a missing or
/// malformed field. The type keeps only what a caller consumes: the chapter the
/// server moved the reader to. It stays `nil` (unknown, never a guessed chapter
/// 1) when the body does not name one. The contract bundle's thinner
/// `start-book.post` payload (no `proStatus`, `pinnedBookVersion` or
/// `completedChapters`) decodes the same way.
public struct StartBookResponse: Codable, Sendable, Equatable {
    /// `progress.currentChapterNumber` from the reply, or `nil` when the reply
    /// did not carry a usable (1-based) chapter number.
    public let currentChapterNumber: Int?

    public init(currentChapterNumber: Int?) {
        self.currentChapterNumber = currentChapterNumber
    }

    /// A confirmed start whose body could not be read at all (empty, not JSON,
    /// or not an object). The start still happened; the chapter is unknown.
    public static let unreadableBody = StartBookResponse(currentChapterNumber: nil)

    private enum RootKeys: String, CodingKey { case progress }
    private enum ProgressKeys: String, CodingKey { case currentChapterNumber }

    public init(from decoder: any Decoder) throws {
        let root = try? decoder.container(keyedBy: RootKeys.self)
        let progress = try? root?.nestedContainer(keyedBy: ProgressKeys.self, forKey: .progress)
        let number = progress?.decodeFirst(Int.self, keys: [.currentChapterNumber])
        currentChapterNumber = number.flatMap { $0 >= 1 ? $0 : nil }
    }

    public func encode(to encoder: any Encoder) throws {
        var root = encoder.container(keyedBy: RootKeys.self)
        guard let currentChapterNumber else { return }
        var progress = root.nestedContainer(keyedBy: ProgressKeys.self, forKey: .progress)
        try progress.encode(currentChapterNumber, forKey: .currentChapterNumber)
    }
}
