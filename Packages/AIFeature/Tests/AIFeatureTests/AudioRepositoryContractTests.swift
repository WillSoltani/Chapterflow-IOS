import CoreKit
import Foundation
import Models
import Networking
import Testing
@testable import AIFeature

// W1-AUDIO-DOWNLOADS target C (CL-002, CL-019): the LISTENING consumer of
// `GET …/audio?mode=plan` decodes the body the deployed route sends.
//
// The body below is byte-copied from the package brief's success fixture (the
// same bytes as `Packages/Models/Tests/ModelsTests/Resources/audio_plan_deployed.json`).
// Deployed source, backend `ef6f6a7ee`:
//   audio/route.ts:549 `new NextResponse(JSON.stringify(result.plan), …)` — raw plan, no envelope;
//   audio-narration-core.ts:537-561 — segments carry `type`, never `kind`;
//   audio-narration-core.ts:639-667 — `durationSeconds` / `text` optional per segment.
//
// The stub is RAW BYTES (`.success(Data(json.utf8))`). `setStub(<Encodable>)`
// would encode the client model and decode it back, which passes whatever the
// wire looks like.
enum DeployedAudioPlanBody {
    static let json = """
    {"version":1,"bookId":"atomic-habits","chapterNumber":2,"tone":"direct","variant":"medium","expiresAt":"2026-09-26T18:00:00.000Z","segments":[{"segmentId":"greeting-user-evening","type":"userGreeting","url":"https://content.example.s3.us-east-1.amazonaws.com/book-content/audio-segments/names/u1-evening.mp3?X-Amz-Expires=21600&X-Amz-Signature=abc","contentLength":40213,"durationSeconds":2.5,"text":"Good evening, Ada.","rangeSupported":true},{"segmentId":"book-intro","type":"bookIntro","url":"https://content.example.s3.us-east-1.amazonaws.com/book-content/audio-segments/book-intros/atomic-habits.mp3?X-Amz-Signature=def","contentLength":90112,"text":"Atomic Habits, by James Clear.","rangeSupported":true},{"segmentId":"chapter-number-2","type":"chapterNumber","url":"https://content.example.s3.us-east-1.amazonaws.com/book-content/audio-segments/chapter-numbers/2.mp3?X-Amz-Signature=ghi","contentLength":30001,"text":"Chapter two.","rangeSupported":true},{"segmentId":"summary","type":"summary","url":"https://content.example.s3.us-east-1.amazonaws.com/book-content/audio/atomic-habits/2/direct/medium/summary.mp3?X-Amz-Signature=jkl","contentLength":2400000,"durationSeconds":150,"rangeSupported":true},{"segmentId":"takeaways","type":"takeaways","url":"https://content.example.s3.us-east-1.amazonaws.com/book-content/audio/atomic-habits/2/direct/medium/takeaways.mp3?X-Amz-Signature=mno","contentLength":960000,"durationSeconds":60,"rangeSupported":true}]}
    """
}

@Suite("Audio repository — deployed plan contract")
struct AudioRepositoryContractTests {

    @Test("LiveAudioRepository.fetchPlan decodes the deployed raw plan body")
    func liveFetchPlanDecodesDeployedBody() async throws {
        let client = MockAPIClient()
        await client.setStub(
            .success(Data(DeployedAudioPlanBody.json.utf8)),
            for: "/book/books/atomic-habits/chapters/2/audio"
        )
        let repository = LiveAudioRepository(client: client)

        let plan = try await repository.fetchPlan(bookId: "atomic-habits", chapterNumber: 2)

        #expect(plan.bookId == "atomic-habits")
        #expect(plan.chapterNumber == 2)
        #expect(plan.segments.map(\.segmentId) == [
            "greeting-user-evening", "book-intro", "chapter-number-2", "summary", "takeaways",
        ])
        #expect(plan.segments.map(\.kind.rawValue) == [
            "userGreeting", "bookIntro", "chapterNumber", "summary", "takeaways",
        ])
        #expect(plan.segments.map(\.durationSeconds) == [2.5, nil, nil, 150, 60])

        // The request is the billable plan GET, `mode=plan` and nothing else.
        let sent = await client.recordedEndpoints
        #expect(sent.count == 1)
        #expect(sent.first?.query == [URLQueryItem(name: "mode", value: "plan")])
    }
}
