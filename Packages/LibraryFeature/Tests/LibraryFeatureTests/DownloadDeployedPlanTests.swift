import CoreKit
import Foundation
import Fixtures
import Models
import Networking
import Persistence
import Testing
@testable import LibraryFeature

// W1-AUDIO-DOWNLOADS target D (CL-002, CL-019): the DOWNLOAD consumer of
// `GET …/audio?mode=plan` decodes the body the deployed route sends.
//
// Each chapter's body is the deployed shape, served as RAW BYTES
// (`.success(Data(json.utf8))`, never `setStub(<Encodable>)`, which would
// round-trip the client model). Deployed source, backend `ef6f6a7ee`:
//   audio/route.ts:549 `new NextResponse(JSON.stringify(result.plan), …)` — the
//     body IS the plan, with no `{ plan }` envelope;
//   audio-narration-core.ts:537-561 — `AudioPlan { version, bookId,
//     chapterNumber, tone, variant, expiresAt, segments }`, each segment
//     `{ segmentId, type, url, contentLength, durationSeconds?, text?,
//     rangeSupported }`;
//   audio-narration-core.ts:639-667 — body segments carry no `text`, and
//     `segmentId` repeats across chapters ("summary") over per-chapter objects.
@MainActor
@Suite("Download — deployed plan contract")
struct DownloadDeployedPlanTests {

    static let bookId = "deployed-plan-book"
    static let account = "account-a"

    /// The deployed body for one chapter, whitespace-free as the route emits it.
    static func deployedPlanBody(chapter: Int) -> String {
        let base = "https://content.example.s3.us-east-1.amazonaws.com/book-content"
        return """
        {"version":1,"bookId":"\(bookId)","chapterNumber":\(chapter),"tone":"direct","variant":"medium","expiresAt":"2026-09-26T18:00:00.000Z","segments":[{"segmentId":"greeting-user-evening","type":"userGreeting","url":"\(base)/audio-segments/names/u1-evening.mp3?X-Amz-Expires=21600&X-Amz-Signature=abc","contentLength":40213,"durationSeconds":2.5,"text":"Good evening, Ada.","rangeSupported":true},{"segmentId":"chapter-number-\(chapter)","type":"chapterNumber","url":"\(base)/audio-segments/chapter-numbers/\(chapter).mp3?X-Amz-Signature=ghi","contentLength":30001,"text":"Chapter \(chapter).","rangeSupported":true},{"segmentId":"summary","type":"summary","url":"\(base)/audio/\(bookId)/\(chapter)/direct/medium/summary.mp3?X-Amz-Signature=jkl","contentLength":2400000,"durationSeconds":150,"rangeSupported":true}]}
        """
    }

    struct Stack {
        let manager: DownloadManager
        let resources: AccountPersistenceResources
        let api: MockAPIClient
    }

    static func makeStack(namespace: String) async throws -> Stack {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "DownloadDeployedPlanTests-\(UUID().uuidString)")
        let resources = try await InMemoryAccountPersistenceLoader(root: root)
            .load(storageNamespace: namespace)
        let defaults = UserDefaults(suiteName: UUID().uuidString) ?? .standard
        let preferences = AppPreferences(defaults: defaults, keyPrefix: "\(namespace).")
        preferences.downloadOverWifiOnly = false
        preferences.downloadStorageLimitGB = 0

        let api = MockAPIClient()
        let manifest = BookManifest(
            bookId: bookId,
            title: "Deployed Plan Book",
            author: "Tester",
            categories: [],
            tags: [],
            cover: nil,
            variantFamily: .unknown(""),
            chapters: [1, 2].map { number in
                BookManifestChapter(
                    chapterId: "ch-\(number)",
                    number: number,
                    title: "Chapter \(number)",
                    readingTimeMinutes: 5,
                    chapterKey: nil,
                    quizKey: nil
                )
            }
        )
        try await api.setStub(manifest, for: "/book/books/\(bookId)")
        for number in [1, 2] {
            try await api.setStub(
                OfflineAudioHarness.chapterResponse(number: number),
                for: "/book/books/\(bookId)/chapters/\(number)"
            )
            try await api.setStub(
                Fixtures.quizSession, for: "/book/books/\(bookId)/chapters/\(number)/quiz"
            )
            await api.setStub(
                .success(Data(deployedPlanBody(chapter: number).utf8)),
                for: "/book/books/\(bookId)/chapters/\(number)/audio"
            )
        }
        let manager = DownloadManager(
            resources: resources,
            apiClient: api,
            preferences: preferences,
            segmentSession: WritingSegmentDownloader(),
            downloadOperation: nil,
            isOnWifi: { true }
        )
        return Stack(manager: manager, resources: resources, api: api)
    }

    @Test("a two-chapter download decodes the deployed plan body and completes")
    func audioPhaseDecodesDeployedBody() async throws {
        let stack = try await Self.makeStack(namespace: "deployed-plan-\(UUID().uuidString)")

        var failure: String?
        var completed = false
        for await event in await stack.manager.downloadBook(bookId: Self.bookId, userId: Self.account) {
            if case .failed(let message) = event.phase { failure = message }
            if case .complete = event.phase { completed = true }
        }
        #expect(failure == nil, "the audio phase failed: \(failure ?? "")")
        #expect(completed)

        // Both chapters' plan records are written — the only thing that makes
        // the stored audio playable with no connection.
        let fileStore = stack.resources.downloadFileStore
        for chapter in [1, 2] {
            let key = DownloadedAudioPlanFile.key(bookId: Self.bookId, chapterNumber: chapter)
            #expect(fileStore.exists(key), "chapter \(chapter) has no plan record")
        }

        // Every audio request was the plan GET, one per chapter.
        let planRequests = await stack.api.recordedEndpoints.filter { $0.path.hasSuffix("/audio") }
        #expect(planRequests.count == 2)
        #expect(planRequests.allSatisfy { $0.query == [URLQueryItem(name: "mode", value: "plan")] })

        await stack.manager.cancelAll()
    }
}
