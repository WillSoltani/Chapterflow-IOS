import Testing
import Foundation
@testable import RichNotificationCore

/// Every bound, asserted at its edge: at the limit, one byte over, timed out,
/// and cancelled. No network, no sleeping, so no test here can hang.
@Suite("RichMedia — bounded loader")
struct BoundedRichMediaLoaderTests {

    /// A deliberately tiny budget so limits are reachable in a unit test.
    /// 1000 bytes on the wire; 4000 bytes decoded (= 1000 pixels).
    private static let budget = RichMediaBudget(
        maxByteCount: 1000,
        maxDecodedByteCount: 4000,
        deadline: 5,
        connectTimeout: 5,
        allowedHostSuffixes: ["chapterflow.ca"],
        allowedMIMETypes: ["image/jpeg", "image/png", "image/gif", "image/webp"]
    )

    private func load(
        _ script: ScriptedByteSource.Script,
        budget: RichMediaBudget = BoundedRichMediaLoaderTests.budget,
        url: URL = RichMediaFixtures.allowedURL,
        clock: ScriptedClock = ScriptedClock(offsets: [0])
    ) async -> (RichMediaOutcome, ScriptedByteSource) {
        let source = ScriptedByteSource(script)
        let loader = BoundedRichMediaLoader(budget: budget, source: source, now: clock.now)
        let outcome = await loader.load(AttachmentPreparation(sourceURL: url))
        return (outcome, source)
    }

    // MARK: - Populated: a bounded fetch that succeeds

    @Test("a small first-party PNG is fetched and measured")
    func fetchesSmallImage() async throws {
        let data = RichMediaFixtures.png(width: 20, height: 20, totalBytes: 200)
        let (outcome, _) = await load(.respond(head: RichMediaFixtures.head(contentLength: 200), chunks: [data]))

        let asset = try #require(outcome.asset)
        #expect(asset.data == data)
        #expect(asset.format == .png)
        #expect(asset.pixelWidth == 20)
        #expect(asset.pixelHeight == 20)
        // The type the app declares is the one it measured from the bytes.
        #expect(asset.uniformTypeIdentifier == "public.png")
        #expect(asset.suggestedFilename == "cf-notification-image.png")
    }

    @Test("a body split across chunks is reassembled intact")
    func reassemblesChunkedBody() async throws {
        let data = RichMediaFixtures.png(width: 10, height: 10, totalBytes: 300)
        let chunks: [Data] = [
            Data(data.prefix(50)),
            Data(data.dropFirst(50).prefix(100)),
            Data(data.dropFirst(150)),
        ]
        let (outcome, _) = await load(.respond(head: RichMediaFixtures.head(), chunks: chunks))
        #expect(try #require(outcome.asset).data == data)
    }

    // MARK: - Privacy bound: refused before a socket is opened

    @Test("a third-party host is refused without opening a connection")
    func thirdPartyHostNeverOpensAConnection() async throws {
        let url = try #require(URL(string: "https://tracker.example.com/pixel.png"))
        let (outcome, source) = await load(.mustNotBeCalled, url: url)

        #expect(outcome.refusal == .hostNotAllowed)
        #expect(await source.openCount == 0, "the media host must not learn the notification arrived")
    }

    @Test("URL-embedded credentials are refused without opening a connection")
    func embeddedCredentialsNeverOpenAConnection() async throws {
        let url = try #require(URL(string: "https://user:secret@cdn.chapterflow.ca/badge.png"))
        let (outcome, source) = await load(.mustNotBeCalled, url: url)

        #expect(outcome.refusal == .embeddedCredentials)
        #expect(await source.openCount == 0)
    }

    // MARK: - Size bound: declared

    @Test("a declared Content-Length over budget is refused before the body is read")
    func declaredSizeOverBudgetRefusedBeforeBody() async {
        // The body stream also throws if read at all, so reaching it would
        // surface as .transportFailure instead.
        let (outcome, source) = await load(
            .respondThenFailBody(
                head: RichMediaFixtures.head(contentLength: 1001),
                error: ScriptedByteSource.BodyWasRead()
            )
        )
        #expect(outcome.refusal == .declaredSizeOverBudget)
        #expect(source.bodyStarted.isSet == false, "no body byte may be read once the head breaks a bound")
        #expect(source.closed.isSet, "the transfer must be released even when only the head was read")
    }

    @Test("a head-level refusal always releases the transfer without reading a body", arguments: [
        RichMediaFixtures.head(status: 404),
        RichMediaFixtures.head(mimeType: "text/html"),
        RichMediaFixtures.head(mimeType: nil),
        RichMediaFixtures.head(contentLength: 5000),
    ])
    func headRefusalsNeverReadBody(head: RichMediaResponseHead) async {
        let (outcome, source) = await load(
            .respondThenFailBody(head: head, error: ScriptedByteSource.BodyWasRead())
        )
        #expect(outcome.refusal != nil)
        #expect(outcome.refusal != .transportFailure)
        #expect(source.bodyStarted.isSet == false)
        #expect(source.closed.isSet)
    }

    @Test("a completed fetch also releases the transfer")
    func successReleasesTransfer() async {
        let data = RichMediaFixtures.png(width: 10, height: 10)
        let (outcome, source) = await load(.respond(head: RichMediaFixtures.head(), chunks: [data]))
        #expect(outcome.asset != nil)
        #expect(source.bodyStarted.isSet)
        #expect(source.closed.isSet)
    }

    @Test("a declared Content-Length exactly at the limit is accepted")
    func declaredSizeAtLimitAccepted() async {
        let data = RichMediaFixtures.png(width: 10, height: 10, totalBytes: 1000)
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(contentLength: 1000), chunks: [data])
        )
        #expect(outcome.refusal == nil)
    }

    // MARK: - Size bound: actual bytes

    @Test("a body exactly at the byte limit is accepted")
    func bodyAtLimitAccepted() async throws {
        let data = RichMediaFixtures.png(width: 10, height: 10, totalBytes: 1000)
        #expect(data.count == 1000)
        let (outcome, _) = await load(.respond(head: RichMediaFixtures.head(), chunks: [data]))
        #expect(try #require(outcome.asset).data.count == 1000)
    }

    @Test("a body one byte over the limit is refused")
    func bodyOneByteOverLimitRefused() async {
        let data = RichMediaFixtures.png(width: 10, height: 10, totalBytes: 1001)
        let (outcome, _) = await load(.respond(head: RichMediaFixtures.head(), chunks: [data]))
        #expect(outcome.refusal == .bodySizeOverBudget)
    }

    @Test("a server that lies about Content-Length is still stopped by the streamed total")
    func dishonestContentLengthStillBounded() async {
        let data = RichMediaFixtures.png(width: 10, height: 10, totalBytes: 5000)
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(contentLength: 10), chunks: [data])
        )
        #expect(outcome.refusal == .bodySizeOverBudget)
    }

    @Test("an unbounded stream is abandoned at the limit rather than drained")
    func unboundedStreamAbandonedAtLimit() async {
        // 100 chunks of 200 bytes = 20 000 bytes offered against a 1000-byte budget.
        let chunk = Data([UInt8](repeating: 0x41, count: 200))
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(), chunks: [Data](repeating: chunk, count: 100))
        )
        #expect(outcome.refusal == .bodySizeOverBudget)
    }

    // MARK: - Memory bound

    @Test("an image whose decode is exactly at the ceiling is accepted")
    func decodeAtCeilingAccepted() async {
        // 50 × 20 = 1000 pixels × 4 = 4000 bytes = the ceiling.
        let data = RichMediaFixtures.png(width: 50, height: 20)
        let (outcome, _) = await load(.respond(head: RichMediaFixtures.head(), chunks: [data]))
        #expect(outcome.refusal == nil)
    }

    @Test("an image whose decode is over the ceiling is refused despite a tiny file")
    func decodeOverCeilingRefused() async {
        // 50 × 21 = 1050 pixels × 4 = 4200 bytes > 4000, in a file of ~30 bytes.
        let data = RichMediaFixtures.png(width: 50, height: 21)
        let (outcome, _) = await load(.respond(head: RichMediaFixtures.head(), chunks: [data]))
        #expect(outcome.refusal == .decodedSizeOverBudget)
        #expect(data.count < BoundedRichMediaLoaderTests.budget.maxByteCount,
                "the file is well within the byte budget — only the decode ceiling catches it")
    }

    @Test("a decompression-bomb header is refused before any decoder sees it")
    func decompressionBombRefused() async {
        let data = RichMediaFixtures.png(width: 32_000, height: 32_000)
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(), chunks: [data]),
            budget: .standard
        )
        #expect(outcome.refusal == .decodedSizeOverBudget)
    }

    // MARK: - Time bound

    @Test("the wall-clock deadline refuses at the response head")
    func deadlineExceededAtHead() async {
        let clock = ScriptedClock(offsets: [0, 5.1])
        let data = RichMediaFixtures.png(width: 10, height: 10)
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(), chunks: [data]),
            clock: clock
        )
        #expect(outcome.refusal == .deadlineExceeded)
    }

    @Test("the wall-clock deadline refuses mid-body")
    func deadlineExceededMidBody() async {
        // start = 0, head = 1, first chunk = 2, second chunk = 99.
        let clock = ScriptedClock(offsets: [0, 1, 2, 99])
        let piece = Data([UInt8](repeating: 0x00, count: 10))
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(), chunks: [piece, piece, piece]),
            clock: clock
        )
        #expect(outcome.refusal == .deadlineExceeded)
    }

    @Test("a fetch finishing exactly on the deadline is accepted")
    func deadlineAtLimitAccepted() async {
        let clock = ScriptedClock(offsets: [0, 5])
        let data = RichMediaFixtures.png(width: 10, height: 10)
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(), chunks: [data]),
            clock: clock
        )
        #expect(outcome.refusal == nil)
    }

    // MARK: - Cancellation

    @Test("a cancelled fetch reports cancellation, not failure")
    func cancellationIsDistinctFromFailure() async {
        let source = ScriptedByteSource(.mustNotBeCalled)
        let loader = BoundedRichMediaLoader(budget: Self.budget, source: source)
        // Cancel first, release second, so the loader always observes the
        // cancellation rather than racing it.
        let released = TestGate()
        let task = Task {
            await released.wait()
            return await loader.load(RichMediaFixtures.preparation())
        }
        task.cancel()
        released.open()

        let outcome = await task.value
        #expect(outcome.refusal == .cancelled)
        #expect(await source.openCount == 0, "a cancelled fetch must not start a transfer")
    }

    @Test("a CancellationError from the transport reports cancellation, not failure")
    func transportCancellationIsNotFailure() async {
        let (outcome, _) = await load(.failToOpen(CancellationError()))
        #expect(outcome.refusal == .cancelled)
    }

    @Test("a CancellationError mid-body reports cancellation, not failure")
    func bodyCancellationIsNotFailure() async {
        let (outcome, _) = await load(
            .respondThenFailBody(head: RichMediaFixtures.head(), error: CancellationError())
        )
        #expect(outcome.refusal == .cancelled)
    }

    // MARK: - Offline and transport failure

    @Test("an offline transport degrades to a named refusal, never a throw")
    func offlineDegradesToRefusal() async {
        let (outcome, _) = await load(.failToOpen(URLError(.notConnectedToInternet)))
        #expect(outcome.refusal == .transportFailure)
    }

    @Test("a body that fails mid-stream degrades to a named refusal")
    func midStreamFailureDegradesToRefusal() async {
        let (outcome, _) = await load(
            .respondThenFailBody(head: RichMediaFixtures.head(), error: URLError(.networkConnectionLost))
        )
        #expect(outcome.refusal == .transportFailure)
    }

    // MARK: - Error responses

    @Test("a non-2xx status is refused", arguments: [401, 403, 404, 409, 429, 500, 503])
    func nonSuccessStatusRefused(status: Int) async {
        let data = RichMediaFixtures.png(width: 10, height: 10)
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(status: status), chunks: [data])
        )
        #expect(outcome.refusal == .httpStatusNotOK)
    }

    // MARK: - Media type

    @Test("an unsupported declared media type is refused", arguments: [
        "text/html", "application/json", "image/svg+xml",
    ])
    func unsupportedMediaTypeRefused(mimeType: String) async {
        let data = RichMediaFixtures.png(width: 10, height: 10)
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(mimeType: mimeType), chunks: [data])
        )
        #expect(outcome.refusal == .unsupportedMediaType)
    }

    @Test("a missing Content-Type is refused rather than guessed")
    func missingContentTypeRefused() async {
        let data = RichMediaFixtures.png(width: 10, height: 10)
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(mimeType: nil), chunks: [data])
        )
        #expect(outcome.refusal == .unsupportedMediaType)
    }

    @Test("bytes that are not an image at all are refused")
    func nonImageBytesRefused() async {
        let (outcome, _) = await load(
            .respond(head: RichMediaFixtures.head(), chunks: [Data("<!doctype html>".utf8)])
        )
        #expect(outcome.refusal == .unsupportedMediaType)
    }

    @Test("bytes that disagree with the declared type are refused")
    func declaredTypeMismatchRefused() async {
        let (outcome, _) = await load(
            .respond(
                head: RichMediaFixtures.head(mimeType: "image/png"),
                chunks: [RichMediaFixtures.gif(width: 10, height: 10)]
            )
        )
        #expect(outcome.refusal == .declaredTypeMismatch)
    }

    // MARK: - Empty

    @Test("an empty body is refused as empty, not delivered as media", arguments: [
        [Data](), [Data()],
    ])
    func emptyBodyRefused(chunks: [Data]) async {
        let (outcome, _) = await load(.respond(head: RichMediaFixtures.head(), chunks: chunks))
        #expect(outcome.refusal == .emptyBody)
    }

    // MARK: - No media at all

    @Test("a payload with no image URL yields no preparation to load")
    func payloadWithoutImageYieldsNoPreparation() {
        let payload = PushPayload(
            typeRaw: "badge_earned",
            imageURL: nil,
            badgeKey: nil, badgeName: nil, bookId: nil, chapterNumber: nil, deepLink: nil
        )
        #expect(AttachmentPreparation.prepare(from: payload) == nil)
    }

    // MARK: - Honesty of the refusal vocabulary

    @Test("every refusal reason has a distinct, non-identifying diagnostic name")
    func refusalNamesAreDistinctAndNonIdentifying() {
        let names = RichMediaRefusal.allCases.map(\.rawValue)
        #expect(Set(names).count == names.count)
        for name in names {
            #expect(name.contains("://") == false)
            #expect(name.contains("chapterflow") == false)
        }
    }
}
