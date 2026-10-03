import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import EngagementFeature

/// W3-NOTEBOOK (CR2-persistence-schema-and-data-actors-06, read half) — every
/// page, or no list.
///
/// The deployed route pages at 500 (`app/app/api/book/me/notebook/route.ts:39-41`,
/// `NOTEBOOK_DEFAULT_PAGE_SIZE = 500`) and answers
/// `{ entries, items, totalCount: filtered.length, nextCursor, hasMore }`
/// (`:175-181`). At the base the client read `entries` once, so an account with
/// 750 entries saw 500 and nothing said the rest existed.
@Suite("Notebook pagination", .serialized)
struct NotebookPaginationTests {

    private typealias Support = NotebookUnifiedOutboxTests

    private static func entries(_ count: Int) -> [NotebookEntry] {
        (0..<count).map { index in
            NotebookEntry(
                entryId: "highlight:\(UUID().uuidString.lowercased())", bookId: "deep-work", chapterId: nil,
                type: .highlight, content: "passage \(index)", quote: "passage \(index)",
                createdAt: "2026-09-01T00:00:00.000Z", updatedAt: "2026-09-01T00:00:00.000Z",
                chapterNumber: 1, tags: [], mutable: true
            )
        }
    }

    @Test("750 entries over two pages yield 750; a failing second page fails the read and nothing is cached as complete")
    func followsEveryPageOrFailsTheRead() async throws {
        let all = Self.entries(750)
        let server = Support.Server(entries: all)
        let container = try Support.container()
        let repo = NotebookRepository(apiClient: server, accountId: Support.account, modelContainer: container)

        let read = try await repo.fetchEntries()

        #expect(read.count == 750)
        #expect(read.map(\.entryId) == all.map(\.entryId))
        let reads = await server.reads()
        #expect(reads.count == 2)
        #expect(reads[0].query.isEmpty)
        #expect(reads[1].query == [URLQueryItem(name: "cursor", value: "500")])
        // The Notebook list never asks for captures.
        #expect(reads.allSatisfy { !$0.query.contains { $0.name == "include" } })

        // A second account, same pages, whose second page fails.
        let failing = Support.Server(entries: all)
        await failing.failPage(1, with: .server(code: "boom", message: "", requestId: nil))
        let other = NotebookRepository(apiClient: failing, accountId: "account-b", modelContainer: container)
        await #expect(throws: AppError.self) { try await other.fetchEntries() }
        // The first page was never kept as the notebook.
        #expect(await other.cachedEntries() == nil)
    }

    @Test("an offline later page falls back to the cached complete list, never to a partial one")
    func offlineLaterPageFallsBackToTheCache() async throws {
        let all = Self.entries(750)
        let server = Support.Server(entries: all)
        let container = try Support.container()
        let repo = NotebookRepository(apiClient: server, accountId: Support.account, modelContainer: container)
        _ = try await repo.fetchEntries()

        await server.setEntries(all + Self.entries(10))
        await server.failPage(1, with: .offline)
        let read = try await repo.fetchEntries(forceRefresh: true)

        #expect(read.count == 750)
    }

    @Test("a page that says hasMore with no cursor, or a total the pages do not add up to, fails the read")
    func malformedPagingFailsTheRead() async throws {
        let truncated = NotebookRepository(
            apiClient: PagingClient(json: #"{"entries":[],"totalCount":3,"hasMore":true}"#),
            accountId: Support.account
        )
        await #expect(throws: AppError.self) { try await truncated.fetchEntries() }

        let short = NotebookRepository(
            apiClient: PagingClient(json: #"{"entries":[{"id":"highlight:a","type":"highlight","bookId":"b","createdAt":"2026-09-01T00:00:00.000Z"}],"totalCount":2,"nextCursor":null,"hasMore":false}"#),
            accountId: Support.account
        )
        await #expect(throws: AppError.self) { try await short.fetchEntries() }

        // totalCount counts what the server SENT: a malformed element the lossy
        // decode drops is not a missing page.
        let lossy = NotebookRepository(
            apiClient: PagingClient(json: #"{"entries":[{"id":"highlight:a","type":"highlight","bookId":"b","createdAt":"2026-09-01T00:00:00.000Z"},{"nope":1}],"totalCount":2,"nextCursor":null,"hasMore":false}"#),
            accountId: Support.account
        )
        #expect(try await lossy.fetchEntries().map(\.entryId) == ["highlight:a"])
    }

    /// Answers every request with one fixed JSON body.
    private struct PagingClient: APIClientProtocol {
        let json: String
        func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
            try JSONCoding.decoder.decode(T.self, from: Data(json.utf8))
        }
    }
}
