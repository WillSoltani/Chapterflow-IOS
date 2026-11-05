import Foundation
import Testing
@testable import SharedExtensionKit

/// V3-10 (W5-REFLECT-CAPTURE, red-team H): every answer the Share and Action
/// extensions report belongs to the attempt that asked for it, and Try Again
/// after an item the extension could not read asks the host again.
///
/// At the wave-5 base (cb1daad) `receive(_:sourceTitle:)` took no attempt id,
/// so a late answer from before Try Again settled the retry; and the request
/// was a pure function of the attachments, so Try Again after
/// `.unreadable(.unrecognizedItem)` loaded the same provider in the same slot
/// and got the same unreadable answer. The lead's red proof is
/// `~/cf-wt/_scratch/W5-REFLECT-CAPTURE/lead/red/LeadRedProofV310Tests.swift`.
///
/// `FakeHost` drives the resolver exactly as both view controllers do:
/// `begin` on the attachments the attempt read, load the request, report the
/// reading with the attempt's id, and load `next` while the update names one.
@Suite("Extension attempts (V3-10)")
struct ExtensionAttemptTests {

    // MARK: - A host that answers

    /// Attachments (`conformance[i]` = the type identifiers provider `i`
    /// claims) and the item each question gets back.
    struct FakeHost {
        let conformance: [[String]]
        var answers: [ExtensionPayloadRequest: Any] = [:]
        /// The questions each attempt asked, in order.
        private(set) var asked: [[ExtensionPayloadRequest]] = []

        init(_ conformance: [[String]], answers: [ExtensionPayloadRequest: Any] = [:]) {
            self.conformance = conformance
            self.answers = answers
        }

        /// One attempt, run the way `ShareViewController.loadSharedContent()`
        /// and `ActionViewController.loadSelectedText()` run it.
        mutating func run(_ resolver: inout ExtensionPayloadResolver, accepting: [ExtensionPayloadSlot]) {
            let attempt = resolver.attempt
            let table = conformance
            var log: [ExtensionPayloadRequest] = []
            defer { asked.append(log) }
            guard var request = resolver.begin(
                providerCount: table.count,
                accepting: accepting,
                conforms: { table[$0].contains($1) }
            ) else {
                resolver.receive(.nothingShared, attempt: attempt, sourceTitle: nil)
                return
            }
            while log.count <= table.count * ExtensionPayloadSlot.preference.count {
                log.append(request)
                let reading = ExtensionPayloadResolver.read(answers[request], as: request.slot)
                guard let next = resolver.receive(reading, attempt: attempt, sourceTitle: nil).next else { return }
                request = next
            }
            Issue.record("an attempt kept asking: \(log)")
        }
    }

    private static let url = "public.url"
    private static let text = "public.plain-text"

    private static func ask(_ index: Int, _ slot: ExtensionPayloadSlot) -> ExtensionPayloadRequest {
        ExtensionPayloadRequest(providerIndex: index, slot: slot)
    }

    // MARK: - Invariant 8: an answer belongs to its attempt

    @Test("a late answer from an earlier attempt is discarded, whatever it carries")
    func earlierAttemptsAnswerIsDiscarded() {
        var resolver = ExtensionPayloadResolver()
        let first = resolver.attempt
        let outcome1 = resolver.receive(.unrecognized, attempt: first, sourceTitle: nil)
        #expect(outcome1.changed)
        #expect(resolver.state == .unreadable(.unrecognizedItem))

        let outcome2 = resolver.retry()
        #expect(outcome2)
        let second = resolver.attempt
        #expect(second != first)
        #expect(resolver.state == .loading)

        // Attempt 1's provider calls back again, late: neither an unreadable
        // answer nor content of the attempt the reader abandoned settles the
        // attempt now running.
        let outcome3 = resolver.receive(.unrecognized, attempt: first, sourceTitle: nil)
        #expect(outcome3 == .unchanged)
        let outcome4 = resolver.receive(.nothingShared, attempt: first, sourceTitle: nil)
        #expect(outcome4 == .unchanged)
        let outcome5 = resolver.receive(.text("stale"), attempt: first, sourceTitle: "Old")
        #expect(outcome5 == .unchanged)
        #expect(resolver.state == .loading)

        // The current attempt's own answer is taken.
        let outcome6 = resolver.receive(.text("fresh"), attempt: second, sourceTitle: "New")
        #expect(outcome6.changed)
        #expect(resolver.state == .content(ExtensionPayload(text: "fresh", url: nil, sourceTitle: "New")))
    }

    @Test("an answer for an attempt that has not started is discarded too")
    func futureAttemptIsDiscarded() {
        var resolver = ExtensionPayloadResolver()
        let outcome7 = resolver.receive(.text("from nowhere"), attempt: resolver.attempt + 1, sourceTitle: nil)
        #expect(outcome7 == .unchanged)
        #expect(resolver.state == .loading)
    }

    @Test("an earlier attempt's answer does not move the current attempt's questions on")
    func staleAnswerDoesNotAdvanceTheFallback() {
        var resolver = ExtensionPayloadResolver()
        let table = [[Self.url, Self.text]]
        let conforms: (Int, String) -> Bool = { table[$0].contains($1) }
        _ = resolver.begin(providerCount: 1, accepting: [.url, .text], conforms: conforms)
        _ = resolver.deadlineExpired(attempt: resolver.attempt)
        let first = resolver.attempt
        let outcome8 = resolver.retry()
        #expect(outcome8)
        let outcome9 = resolver.begin(providerCount: 1, accepting: [.url, .text], conforms: conforms)
        #expect(outcome9 == Self.ask(0, .url))

        // Attempt 1's link slot reads blank, late. It names no fallback for
        // attempt 2, which is still waiting on its own link-slot answer.
        let outcome10 = resolver.receive(.nothingShared, attempt: first, sourceTitle: nil)
        #expect(outcome10 == .unchanged)
        let outcome11 = resolver.receive(.nothingShared, attempt: resolver.attempt, sourceTitle: nil)
        #expect(outcome11
                == ExtensionPayloadUpdate(changed: false, next: Self.ask(0, .text))
        )
    }

    @Test("a retry that finds nothing in the host settles nothing shared, asking nothing from the earlier attempt")
    func retryWithoutItemsDropsTheEarlierPlan() {
        var resolver = ExtensionPayloadResolver()
        let table = [[Self.url, Self.text]]
        _ = resolver.begin(providerCount: 1, accepting: [.url, .text], conforms: { table[$0].contains($1) })
        _ = resolver.deadlineExpired(attempt: resolver.attempt)
        let retried = resolver.retry()
        #expect(retried)

        // The controller re-read the host's input items and found none, so it
        // never called `begin`: attempt 1's questions must not be followed.
        let outcome = resolver.receive(.nothingShared, attempt: resolver.attempt, sourceTitle: nil)
        #expect(outcome == ExtensionPayloadUpdate(changed: true, next: nil))
        #expect(resolver.state == .nothingShared(sourceTitle: nil))
    }

    // MARK: - Try Again asks the host again, and not the question that failed

    @Test("Try Again after an unreadable item starts a new attempt that asks a question not yet failed")
    func retryAfterUnrecognizedAsksANewQuestion() {
        var host = FakeHost(
            [[Self.url], [Self.url], [Self.text]],
            answers: [
                // Provider 0 hands over no item, provider 2 an unreadable one.
                Self.ask(2, .text): NSNumber(value: 7),
                Self.ask(1, .url): URL(string: "https://example.com/chapter")!,
            ]
        )
        var resolver = ExtensionPayloadResolver()

        host.run(&resolver, accepting: [.url, .text])
        #expect(host.asked[0] == [Self.ask(0, .url), Self.ask(2, .text)])
        #expect(resolver.state == .unreadable(.unrecognizedItem))
        let failedAttempt = resolver.attempt

        let outcome12 = resolver.retry()
        #expect(outcome12)
        #expect(resolver.attempt == failedAttempt + 1)
        host.run(&resolver, accepting: [.url, .text])

        #expect(host.asked.count == 2, "Try Again did not ask the host again")
        #expect(host.asked[1].first != host.asked[0].first, "Try Again asked the question that just failed")
        #expect(host.asked[1] == [Self.ask(1, .url)])
        #expect(resolver.state == .content(
            ExtensionPayload(text: nil, url: "https://example.com/chapter", sourceTitle: nil)
        ))
    }

    @Test("a retry that skips an unreadable question and then reads blank is still unreadable, not empty")
    func skippedUnreadableIsNotEmpty() {
        var host = FakeHost(
            [[Self.url], [Self.url]],
            answers: [Self.ask(0, .url): NSNumber(value: 1), Self.ask(1, .url): "   "]
        )
        var resolver = ExtensionPayloadResolver()
        host.run(&resolver, accepting: [.url, .text])
        #expect(resolver.state == .unreadable(.unrecognizedItem))

        let outcome13 = resolver.retry()
        #expect(outcome13)
        host.run(&resolver, accepting: [.url, .text])
        #expect(host.asked[1] == [Self.ask(1, .url)])
        // Provider 0 is still unread; "nothing to save" would claim it empty.
        #expect(resolver.state == .unreadable(.unrecognizedItem))
        #expect(resolver.state.isRetryable)
    }

    /// The lead's red shape: one attachment that offers a link and text. An
    /// attempt asks both, so once both have failed there is no third
    /// question: the next Try Again starts a fresh round and asks the host
    /// again from re-read attachments, under a new attempt id, and takes the
    /// answer the host gives this time.
    @Test("once every question has failed, Try Again starts a fresh round under a new attempt")
    func exhaustedQuestionsStartAFreshRound() {
        var host = FakeHost([[Self.url, Self.text]])
        var resolver = ExtensionPayloadResolver()

        host.run(&resolver, accepting: [.url, .text])
        #expect(host.asked[0] == [Self.ask(0, .url), Self.ask(0, .text)])
        #expect(resolver.state == .unreadable(.unrecognizedItem))

        let outcome14 = resolver.retry()
        #expect(outcome14)
        host.answers[Self.ask(0, .url)] = "https://example.com/now-ready"
        host.run(&resolver, accepting: [.url, .text])

        #expect(host.asked[1] == [Self.ask(0, .url)])
        #expect(resolver.attempt == 2)
        #expect(resolver.state == .content(
            ExtensionPayload(text: nil, url: "https://example.com/now-ready", sourceTitle: nil)
        ))
    }

    @Test("Action extension: text only, no fallback, and Try Again asks the next text attachment")
    func actionRetryAsksTheNextTextAttachment() {
        var host = FakeHost(
            [[Self.url, Self.text], [Self.text]],
            answers: [Self.ask(0, .text): Data([0xFF, 0xFE]), Self.ask(1, .text): "Why do habits stick?"]
        )
        var resolver = ExtensionPayloadResolver()

        host.run(&resolver, accepting: [.text])
        // Never asked for a link, so there is nothing to fall back from.
        #expect(host.asked[0] == [Self.ask(0, .text)])
        #expect(resolver.state == .unreadable(.unrecognizedItem))

        let outcome15 = resolver.retry()
        #expect(outcome15)
        host.run(&resolver, accepting: [.text])
        #expect(host.asked[1] == [Self.ask(1, .text)])
        #expect(resolver.state == .content(
            ExtensionPayload(text: "Why do habits stick?", url: nil, sourceTitle: nil)
        ))
    }

    @Test("a retry after a timeout asks the same question again: the host never answered it")
    func timeoutRetryAsksAgain() {
        var host = FakeHost([[Self.url], [Self.url]])
        var resolver = ExtensionPayloadResolver()
        let table = host.conformance
        let outcome16 = resolver.begin(providerCount: 2, accepting: [.url, .text], conforms: { table[$0].contains($1) })
        #expect(outcome16
            == Self.ask(0, .url))
        let outcome17 = resolver.deadlineExpired(attempt: resolver.attempt)
        #expect(outcome17)
        let outcome18 = resolver.retry()
        #expect(outcome18)

        host.answers[Self.ask(0, .url)] = "https://example.com/slow"
        host.run(&resolver, accepting: [.url, .text])
        #expect(host.asked[0] == [Self.ask(0, .url)])
        #expect(resolver.state == .content(ExtensionPayload(text: nil, url: "https://example.com/slow", sourceTitle: nil)))
    }

    // MARK: - The controllers run it this way

    private static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// The extension targets have no `swift test`, so this is the reach into
    /// the controllers: each attempt re-reads the host's input items and lets
    /// the resolver choose its questions, every answer carries its attempt,
    /// and the next question of an attempt is the one the resolver names.
    @Test("both controllers start each attempt with begin, report with the attempt, and follow next")
    func controllersRunAttempts() throws {
        let controllers = [
            ("ShareExtension/ShareViewController.swift", "loadSharedContent()"),
            ("ActionExtension/ActionViewController.swift", "loadSelectedText()"),
        ]
        for (path, load) in controllers {
            let text = try String(contentsOf: Self.repoRoot.appendingPathComponent(path), encoding: .utf8)
            #expect(!text.contains("ExtensionPayloadResolver.request("), "\(path) picks its own request, so a retry repeats it")
            #expect(text.contains("resolver.begin("), "\(path) does not start the attempt in the resolver")
            #expect(text.contains("extensionContext?.inputItems"), "\(path) does not read the host's items")
            #expect(text.contains("resolver.receive(reading, attempt: attempt,"), "\(path) reports an answer without its attempt")
            #expect(text.contains("if let next = outcome.next"), "\(path) does not ask the attempt's next question")
            #expect(text.contains("guard resolver.retry() else { return }\n        present()\n        \(load)"),
                    "\(path) Try Again does not ask the host again")
        }
    }
}
