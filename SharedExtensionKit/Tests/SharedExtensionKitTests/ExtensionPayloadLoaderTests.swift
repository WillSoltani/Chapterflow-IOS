import Foundation
import Testing
@testable import SharedExtensionKit

/// V3-10 at the shipping seam (W5-REFLECT-CAPTURE remediation, red-team H9,
/// H10, H12): the loop both extension controllers run, executed with
/// attachments that reply when the test says so, including after Try Again.
///
/// Before ``ExtensionPayloadLoader`` each controller wrote this loop itself.
/// A controller that stamped a late reply with the CURRENT attempt, or that
/// loaded a retry from the attachments an earlier attempt read, compiled and
/// left every resolver test green, because the resolver only ever saw the
/// attempt id the controller chose. These tests drive the loader the
/// controllers now delegate to, so a reply that settles the wrong attempt, or
/// a question asked of the wrong attachments, fails here.
@MainActor
@Suite("Extension payload loader (V3-10)")
struct ExtensionPayloadLoaderTests {

    // MARK: - A host whose attachments reply on cue

    /// An attachment that holds every question until the test replies to it.
    final class HeldAttachment: ExtensionPayloadAttachment {
        let types: [String]
        private(set) var asked: [ExtensionPayloadRequest] = []
        private var pending: [@Sendable (ExtensionPayloadReading) -> Void] = []

        init(_ types: [String]) { self.types = types }

        func conforms(to typeIdentifier: String) -> Bool { types.contains(typeIdentifier) }

        func load(_ request: ExtensionPayloadRequest, reply: @escaping @Sendable (ExtensionPayloadReading) -> Void) {
            asked.append(request)
            pending.append(reply)
        }

        /// Replies to the oldest question still held.
        func reply(_ reading: ExtensionPayloadReading) {
            guard !pending.isEmpty else {
                Issue.record("replied with no question held")
                return
            }
            pending.removeFirst()(reading)
        }
    }

    /// The host the loader reads (one share per attempt, the last one
    /// repeating), the deadlines it armed and the redraws it asked for.
    @MainActor
    final class Host {
        var shares: [ExtensionPayloadShare?]
        private(set) var reads = 0
        var deadlines: [@MainActor @Sendable () -> Void] = []
        var redraws = 0

        init(_ shares: [ExtensionPayloadShare?]) { self.shares = shares }

        func read() -> ExtensionPayloadShare? {
            defer { reads += 1 }
            return shares[min(reads, shares.count - 1)]
        }

        /// Fires the deadline the `index`-th attempt armed.
        func fireDeadline(_ index: Int) {
            guard deadlines.indices.contains(index) else {
                Issue.record("attempt \(index + 1) armed no deadline")
                return
            }
            deadlines[index]()
        }
    }

    private static let url = "public.url"
    private static let text = "public.plain-text"

    private static func share(_ attachments: [HeldAttachment], title: String? = nil) -> ExtensionPayloadShare {
        ExtensionPayloadShare(attachments: attachments, sourceTitle: title)
    }

    private static func ask(_ index: Int, _ slot: ExtensionPayloadSlot) -> ExtensionPayloadRequest {
        ExtensionPayloadRequest(providerIndex: index, slot: slot)
    }

    /// A loader wired as the controllers wire it, except that the deadline
    /// fires when the test fires it and a reply is delivered at once (the
    /// test replies on the main actor).
    private static func loader(_ host: Host, accepting: [ExtensionPayloadSlot]) -> ExtensionPayloadLoader {
        ExtensionPayloadLoader(
            accepting: accepting,
            readHost: { host.read() },
            changed: { host.redraws += 1 },
            schedule: { delay, fire in
                #expect(delay == ExtensionPayloadResolver.deadline)
                host.deadlines.append(fire)
            },
            deliver: { work in MainActor.assumeIsolated { work() } }
        )
    }

    // MARK: - Invariant 8: a reply belongs to the attempt that asked (H9, H12)

    @Test("a late link from before Try Again does not settle the retry; the retry's own reply does")
    func lateContentFromAnEarlierAttemptIsDiscarded() {
        let first = HeldAttachment([Self.url])
        let second = HeldAttachment([Self.url])
        let host = Host([Self.share([first]), Self.share([second])])
        let loader = Self.loader(host, accepting: [.url, .text])

        loader.load()
        #expect(first.asked == [Self.ask(0, .url)])
        host.fireDeadline(0)
        #expect(loader.state == .unreadable(.timedOut))

        loader.retry()
        #expect(loader.state == .loading)
        #expect(second.asked == [Self.ask(0, .url)])

        // The first attempt's provider replies now, after the reader tapped
        // Try Again. It asked for attempt 1, so it settles nothing.
        first.reply(.url("https://example.com/stale"))
        #expect(loader.state == .loading, "a reply from before Try Again settled the retry")

        second.reply(.url("https://example.com/fresh"))
        #expect(loader.state == .content(
            ExtensionPayload(text: nil, url: "https://example.com/fresh", sourceTitle: nil)
        ))
    }

    @Test("a late unreadable reply from before Try Again does not end the retry as unreadable")
    func lateUnreadableFromAnEarlierAttemptIsDiscarded() {
        let first = HeldAttachment([Self.text])
        let second = HeldAttachment([Self.text])
        let host = Host([Self.share([first]), Self.share([second])])
        let loader = Self.loader(host, accepting: [.text])

        loader.load()
        host.fireDeadline(0)
        loader.retry()
        let redrawsBefore = host.redraws

        first.reply(.unrecognized)
        #expect(loader.state == .loading, "a reply from before Try Again ended the retry")
        #expect(host.redraws == redrawsBefore)

        second.reply(.text("Why do habits stick?"))
        #expect(loader.state == .content(ExtensionPayload(text: "Why do habits stick?", url: nil, sourceTitle: nil)))
        #expect(host.redraws == redrawsBefore + 1)
    }

    @Test("a late blank link from before Try Again does not move the retry on to its text question")
    func lateBlankFromAnEarlierAttemptAsksNothing() {
        let first = HeldAttachment([Self.url, Self.text])
        let second = HeldAttachment([Self.url, Self.text])
        let host = Host([Self.share([first]), Self.share([second])])
        let loader = Self.loader(host, accepting: [.url, .text])

        loader.load()
        host.fireDeadline(0)
        loader.retry()
        #expect(second.asked == [Self.ask(0, .url)])

        first.reply(.nothingShared)
        #expect(second.asked == [Self.ask(0, .url)], "a reply from before Try Again asked the retry's next question")
        #expect(first.asked == [Self.ask(0, .url)])
        #expect(loader.state == .loading)
    }

    @Test("an earlier attempt's deadline does not time out the retry; the retry's own deadline does")
    func earlierDeadlineIsDiscarded() throws {
        let first = HeldAttachment([Self.text])
        let second = HeldAttachment([Self.text])
        let host = Host([Self.share([first]), Self.share([second])])
        let loader = Self.loader(host, accepting: [.text])

        loader.load()
        first.reply(.unrecognized)
        #expect(loader.state == .unreadable(.unrecognizedItem))
        loader.retry()
        try #require(host.deadlines.count == 2, "Try Again armed no deadline of its own")

        host.fireDeadline(0)
        #expect(loader.state == .loading, "attempt 1's deadline timed out attempt 2")
        host.fireDeadline(1)
        #expect(loader.state == .unreadable(.timedOut))
    }

    // MARK: - Try Again asks the host again, from what it reads now (H10, H7, H11)

    @Test("every attempt re-reads the host and loads only from the attachments it read")
    func retryLoadsFromTheAttachmentsItReread() {
        let first = HeldAttachment([Self.text])
        let second = HeldAttachment([Self.text])
        let host = Host([Self.share([first]), Self.share([second])])
        let loader = Self.loader(host, accepting: [.text])

        loader.load()
        #expect(host.reads == 1)
        first.reply(.unrecognized)
        #expect(loader.state == .unreadable(.unrecognizedItem))

        loader.retry()
        #expect(host.reads == 2, "Try Again did not ask the host again")
        #expect(first.asked.count == 1, "the retry loaded from the attachments the first attempt read")
        #expect(second.asked == [Self.ask(0, .text)])

        second.reply(.text("Why do habits stick?"))
        #expect(loader.state == .content(ExtensionPayload(text: "Why do habits stick?", url: nil, sourceTitle: nil)))
    }

    @Test("Try Again does nothing unless the screen offers it")
    func retryOnlyFromTheRetryableState() {
        let only = HeldAttachment([Self.text])
        let host = Host([Self.share([only])])
        let loader = Self.loader(host, accepting: [.text])

        loader.load()
        loader.retry()
        #expect(host.reads == 1)
        #expect(only.asked.count == 1)
        #expect(loader.resolver.attempt == 1)
    }

    // MARK: - One attempt

    @Test("a blank link slot falls back to the text slot in the same attempt, labelled text")
    func linkSlotFallsBackToText() {
        let page = HeldAttachment([Self.url, Self.text])
        let host = Host([Self.share([page], title: "Atomic Habits")])
        let loader = Self.loader(host, accepting: [.url, .text])

        loader.load()
        page.reply(.nothingShared)
        #expect(page.asked == [Self.ask(0, .url), Self.ask(0, .text)])
        page.reply(.url("https://example.com/looks-like-a-link"))
        #expect(loader.state == .content(
            ExtensionPayload(text: "https://example.com/looks-like-a-link", url: nil, sourceTitle: "Atomic Habits")
        ))
    }

    @Test("a host with no item, or no attachment of a kind this extension takes, shared nothing")
    func nothingInTheHostIsNothingShared() {
        let empty = Host([nil])
        let loader = Self.loader(empty, accepting: [.url, .text])
        loader.load()
        #expect(loader.state == .nothingShared(sourceTitle: nil))
        #expect(empty.redraws == 1)

        let image = HeldAttachment(["public.image"])
        let host = Host([Self.share([image], title: "Photo")])
        let other = Self.loader(host, accepting: [.text])
        other.load()
        #expect(image.asked.isEmpty)
        #expect(other.state == .nothingShared(sourceTitle: "Photo"))
    }

    // MARK: - The attachment the extensions ship

    @Test("NSItemProvider loads the slot it is asked for and is read by the resolver")
    func itemProviderConformance() async throws {
        let provider = NSItemProvider(item: "Why do habits stick?" as NSString, typeIdentifier: Self.text)
        #expect(provider.conforms(to: Self.text))
        #expect(!provider.conforms(to: Self.url))

        let host = Host([ExtensionPayloadShare(attachments: [provider], sourceTitle: nil)])
        let loader = ExtensionPayloadLoader(
            accepting: [.url, .text],
            readHost: { host.read() },
            changed: { host.redraws += 1 },
            schedule: { _, fire in host.deadlines.append(fire) }
        )
        loader.load()
        // The provider replies on its own queue and the default delivery hops
        // to the main actor; bounded, so a provider that never replies fails
        // rather than hangs.
        for _ in 0..<500 where loader.state == .loading {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(loader.state == .content(ExtensionPayload(text: "Why do habits stick?", url: nil, sourceTitle: nil)))
    }
}
