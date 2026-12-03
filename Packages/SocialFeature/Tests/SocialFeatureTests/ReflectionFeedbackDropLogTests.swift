import Foundation
import OSLog
import Testing
@testable import SocialFeature

/// V2-14 invariant 4's "logged" half at the construction the app ships
/// (W5-REFLECT-CAPTURE round-3 red-team D4).
///
/// `ReflectionFeedbackTests` proves the relay hands every dropped event's
/// reason to its `reportDrop` sink, but it builds the feedback repository with
/// a recording sink of its own. The sink production uses is the one
/// ``LiveSocialRepository`` passes, and replacing it with `{ _ in }` left every
/// suite green. This test streams through `LiveSocialRepository.reflectionFeedback`
/// and reads the process's own unified log back, so a drop the shipped
/// repository does not log fails here.
@Suite("V2-14 dropped feedback events reach the shipped log")
struct ReflectionFeedbackDropLogTests {

    /// The events `malformedEventDroppedAnswerKept` drops, in the order the
    /// relay reports them, and the text none of them may carry into the log.
    private static let noise = "data: {not json\n\n" + #"data: {"type":"mystery","text":"x"}"# + "\n\n"
        + #"data: {"type":"token"}"# + "\n\n" + "data: plain words\n\n"
    private static let reasons = ["unreadable event", "unknown event type", "token without text", "unreadable event"]

    /// The `ReflectionFeedback` log lines this process wrote at or after `start`.
    private static func loggedLines(since start: Date) throws -> [OSLogEntryLog] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let entries = try store.getEntries(
            at: store.position(date: start),
            matching: NSPredicate(
                format: "subsystem == %@ AND category == %@", "com.chapterflow.ios", "ReflectionFeedback"
            )
        )
        return entries.compactMap { $0 as? OSLogEntryLog }
    }

    @Test("the repository the app ships logs each dropped event's reason, and never the event's text")
    func shippedRepositoryLogsEveryDrop() async throws {
        let body = FeedbackFixture.token(FeedbackFixture.tokens[0]) + Self.noise
            + FeedbackFixture.token(FeedbackFixture.tokens[1]) + FeedbackFixture.done(FeedbackFixture.fullText)
        let (client, _) = try FeedbackHTTPStub.client([.stream(body)])
        let social = try LiveSocialRepository(client: client, storageNamespace: freshStorageNamespace())
        let feedback = try #require(social.reflectionFeedback)

        let start = Date()
        var updates: [ReflectionFeedbackUpdate] = []
        for try await update in feedback.streamFeedback(
            bookId: FeedbackFixture.bookId,
            chapterN: FeedbackFixture.chapterN,
            exampleId: FeedbackFixture.exampleId,
            reflectionText: FeedbackFixture.reflection
        ) { updates.append(update) }
        #expect(updates == FeedbackFixture.tokens.map(ReflectionFeedbackUpdate.token) + [.complete(FeedbackFixture.fullText)])

        // Every drop is reported before the stream finishes; the log store is
        // read back a bounded number of times (each read scans the process's
        // whole log, about two seconds under load), in case the entries
        // surface a moment later.
        let expected = Self.reasons.map { "ReflectionFeedback: dropped an event (\($0))" }
        let expectedCounts = Dictionary(grouping: expected, by: { $0 }).mapValues(\.count)
        var lines: [OSLogEntryLog] = []
        for read in 0..<10 {
            if read > 0 { try await Task.sleep(for: .milliseconds(200)) }
            lines = try Self.loggedLines(since: start)
            let found = Dictionary(grouping: lines, by: \.composedMessage).mapValues(\.count)
            if expectedCounts.allSatisfy({ found[$0.key, default: 0] >= $0.value }) { break }
        }
        let messages = lines.map(\.composedMessage)
        // At least the drops of this stream: nothing else in this process
        // streams noise through a LiveSocialRepository today, but a concurrent
        // test that did could only add lines.
        for reason in Set(expected) {
            #expect(
                messages.filter { $0 == reason }.count >= expected.filter { $0 == reason }.count,
                "the shipped repository did not log \"\(reason)\": \(messages)"
            )
        }
        #expect(lines.allSatisfy { $0.level == .error })
        #expect(messages.allSatisfy { !$0.contains("plain words") && !$0.contains("mystery") })
    }
}
