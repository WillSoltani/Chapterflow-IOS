import Foundation
import Testing
@testable import SharedExtensionKit

/// CR2-third-party-extensions-policy-06 and CL-151: what the Share and Action
/// extensions do with whatever the host hands them, and when.
///
/// Before `ExtensionPayloadResolver` this decision lived in two view
/// controllers and nothing executed it. A provider that did not answer within
/// the deadline was resolved to the same state as a share that carried
/// nothing, so the reader read "didn't receive any text" or "No text selected"
/// about a passage they had just selected. An item that arrived as `Data` or
/// as attributed text was coerced with `as? String`, failed, and became
/// "nothing" too. And the first resolution won outright, so a payload that
/// arrived a moment after the deadline was thrown away while the reader looked
/// at that wrong empty state with no way to try again.
///
/// These tests run the decision the extensions ship, compiled from the same
/// file the Xcode extension targets compile.
@Suite("Extension payload resolver")
struct ExtensionPayloadResolverTests {

    // MARK: - A deadline is not an empty share

    @Test("an expired deadline is a retryable unreadable state, never nothing-to-save")
    func deadlineIsUnreadableNotEmpty() {
        var resolver = ExtensionPayloadResolver()
        #expect(resolver.state == .loading)

        let changed = resolver.deadlineExpired(attempt: resolver.attempt)

        #expect(changed)
        #expect(resolver.state == .unreadable(.timedOut))
        #expect(resolver.state.isRetryable)
        if case .nothingShared = resolver.state {
            Issue.record("a host that did not answer in time was reported as having shared nothing")
        }
    }

    @Test("a share that truly carried nothing is its own state, and not retryable")
    func trulyEmptyShareIsNothingShared() {
        var resolver = ExtensionPayloadResolver()

        let changed1 = resolver.receive(.nothingShared, attempt: resolver.attempt, sourceTitle: "Safari").changed
        #expect(changed1)

        #expect(resolver.state == .nothingShared(sourceTitle: "Safari"))
        #expect(!resolver.state.isRetryable)
        // The deadline that fires afterwards does not turn a real answer into
        // a timeout.
        let changed2 = resolver.deadlineExpired(attempt: resolver.attempt)
        #expect(!changed2)
        #expect(resolver.state == .nothingShared(sourceTitle: "Safari"))
    }

    @Test("an item the extension cannot read is unreadable and retryable, not empty")
    func unrecognizedItemIsUnreadable() {
        var resolver = ExtensionPayloadResolver()

        let changed3 = resolver.receive(.unrecognized, attempt: resolver.attempt, sourceTitle: nil).changed
        #expect(changed3)

        #expect(resolver.state == .unreadable(.unrecognizedItem))
        #expect(resolver.state.isRetryable)
    }

    @Test("a deadline from an earlier attempt does not cut a retry short")
    func staleDeadlineIsIgnored() {
        var resolver = ExtensionPayloadResolver()
        let first = resolver.attempt
        let changed4 = resolver.deadlineExpired(attempt: first)
        #expect(changed4)
        let changed5 = resolver.retry()
        #expect(changed5)
        #expect(resolver.attempt != first)
        #expect(resolver.state == .loading)

        // The first attempt's timer is long gone in practice, but a second
        // expiry carrying its token must not fail the attempt now running.
        let changed6 = resolver.deadlineExpired(attempt: first)
        #expect(!changed6)
        #expect(resolver.state == .loading)

        let changed7 = resolver.deadlineExpired(attempt: resolver.attempt)
        #expect(changed7)
        #expect(resolver.state == .unreadable(.timedOut))
    }

    // MARK: - Late payloads

    @Test("a payload that arrives after the deadline replaces the unreadable state")
    func latePayloadReplacesUnreadable() {
        var resolver = ExtensionPayloadResolver()
        let changed8 = resolver.deadlineExpired(attempt: resolver.attempt)
        #expect(changed8)

        let changed = resolver.receive(.text("A passage worth keeping."), attempt: resolver.attempt, sourceTitle: "Books").changed

        #expect(changed)
        #expect(resolver.state == .content(
            ExtensionPayload(text: "A passage worth keeping.", url: nil, sourceTitle: "Books")
        ))
    }

    @Test("a late answer that is still unreadable or empty leaves the retry on screen")
    func lateNonContentKeepsUnreadable() {
        var resolver = ExtensionPayloadResolver()
        let changed9 = resolver.deadlineExpired(attempt: resolver.attempt)
        #expect(changed9)

        let changed10 = resolver.receive(.nothingShared, attempt: resolver.attempt, sourceTitle: nil).changed
        #expect(!changed10)
        let changed11 = resolver.receive(.unrecognized, attempt: resolver.attempt, sourceTitle: nil).changed
        #expect(!changed11)
        #expect(resolver.state == .unreadable(.timedOut))
    }

    /// Content is the only state with anything for the reader to edit (the
    /// note field, the Save button), so it is the state a late payload must
    /// never replace: the reader's note would be drawn against a different
    /// passage, or lost.
    @Test("first response wins once content is on screen")
    func firstContentWins() {
        var resolver = ExtensionPayloadResolver()
        let changed12 = resolver.receive(.text("first"), attempt: resolver.attempt, sourceTitle: "A").changed
        #expect(changed12)

        let changed13 = resolver.receive(.text("second"), attempt: resolver.attempt, sourceTitle: "B").changed
        #expect(!changed13)
        let changed14 = resolver.receive(.url("https://example.com/late"), attempt: resolver.attempt, sourceTitle: "B").changed
        #expect(!changed14)
        let changed15 = resolver.receive(.nothingShared, attempt: resolver.attempt, sourceTitle: nil).changed
        #expect(!changed15)
        let changed16 = resolver.receive(.unrecognized, attempt: resolver.attempt, sourceTitle: nil).changed
        #expect(!changed16)
        let changed17 = resolver.deadlineExpired(attempt: resolver.attempt)
        #expect(!changed17)
        let changed18 = resolver.retry()
        #expect(!changed18)

        #expect(resolver.state == .content(ExtensionPayload(text: "first", url: nil, sourceTitle: "A")))
    }

    @Test("a retry reloads: back to loading, and the next payload is shown")
    func retryReturnsToLoading() {
        var resolver = ExtensionPayloadResolver()
        let changed19 = resolver.receive(.unrecognized, attempt: resolver.attempt, sourceTitle: nil).changed
        #expect(changed19)
        let before = resolver.attempt

        let changed20 = resolver.retry()
        #expect(changed20)

        #expect(resolver.state == .loading)
        #expect(resolver.attempt == before + 1)
        let changed21 = resolver.receive(.url("https://example.com/a"), attempt: resolver.attempt, sourceTitle: nil).changed
        #expect(changed21)
        #expect(resolver.state == .content(
            ExtensionPayload(text: nil, url: "https://example.com/a", sourceTitle: nil)
        ))
    }

    @Test("retry is offered only from the unreadable state")
    func retryOnlyFromUnreadable() {
        var loading = ExtensionPayloadResolver()
        let changed22 = loading.retry()
        #expect(!changed22)
        #expect(loading.state == .loading)
        #expect(loading.attempt == 1)

        var empty = ExtensionPayloadResolver()
        let changed23 = empty.receive(.nothingShared, attempt: empty.attempt, sourceTitle: nil).changed
        #expect(changed23)
        let changed24 = empty.retry()
        #expect(!changed24)
        #expect(empty.state == .nothingShared(sourceTitle: nil))
    }

    // MARK: - Item coercion

    @Test("String, NSString, NSAttributedString and UTF-8 Data all read as text")
    func textLikeItemsCoerceToText() {
        let passage = "Habits are the compound interest of self-improvement."
        let items: [Any] = [
            passage,
            NSString(string: passage),
            NSAttributedString(string: passage),
            Data(passage.utf8),
            NSData(data: Data(passage.utf8)),
        ]
        for item in items {
            #expect(
                ExtensionPayloadResolver.read(item, as: .text) == .text(passage),
                "\(type(of: item)) did not read as the shared text"
            )
        }
    }

    @Test("a URL reads as a link from the URL slot, and as its text from the text slot")
    func urlItemsCoerce() {
        let link = "https://example.com/article?id=7"
        let url = URL(string: link)!
        #expect(ExtensionPayloadResolver.read(url, as: .url) == .url(link))
        #expect(ExtensionPayloadResolver.read(NSURL(string: link)!, as: .url) == .url(link))
        #expect(ExtensionPayloadResolver.read(link, as: .url) == .url(link))
        #expect(ExtensionPayloadResolver.read(Data(link.utf8), as: .url) == .url(link))
        #expect(ExtensionPayloadResolver.read(NSAttributedString(string: link), as: .url) == .url(link))
        #expect(ExtensionPayloadResolver.read(url, as: .text) == .text(link))
    }

    @Test("text handed over in the URL slot that is not a link is kept as text")
    func nonLinkTextInURLSlotIsText() {
        let words = "not a link at all"
        #expect(ExtensionPayloadResolver.read(words, as: .url) == .text(words))
    }

    @Test("an item of no readable kind is unrecognized, not empty")
    func unreadableItems() {
        #expect(ExtensionPayloadResolver.read(nil, as: .text) == .unrecognized)
        #expect(ExtensionPayloadResolver.read(NSNumber(value: 7), as: .text) == .unrecognized)
        #expect(ExtensionPayloadResolver.read(Data([0xFF, 0xFE, 0xFD]), as: .text) == .unrecognized)
        #expect(ExtensionPayloadResolver.read(Data([0xFF, 0xFE, 0xFD]), as: .url) == .unrecognized)
    }

    @Test("an item that reads as blank is a share that carried nothing")
    func blankItemsAreNothingShared() {
        #expect(ExtensionPayloadResolver.read("  \n\t", as: .text) == .nothingShared)
        #expect(ExtensionPayloadResolver.read(Data(), as: .text) == .nothingShared)
        #expect(ExtensionPayloadResolver.read(NSAttributedString(string: " "), as: .url) == .nothingShared)
    }

    // MARK: - Which provider is asked

    private static func conformance(_ table: [[String]]) -> (Int, String) -> Bool {
        { index, type in table[index].contains(type) }
    }

    /// The first question a fresh launch asks: the shipping
    /// ``ExtensionPayloadResolver/begin(providerCount:accepting:conforms:)``,
    /// which both controllers call (V3-10 retired the static `request`).
    private static func firstQuestion(
        providerCount: Int,
        accepting accepted: [ExtensionPayloadSlot],
        conforms: (Int, String) -> Bool
    ) -> ExtensionPayloadRequest? {
        var resolver = ExtensionPayloadResolver()
        return resolver.begin(providerCount: providerCount, accepting: accepted, conforms: conforms)
    }

    @Test("a URL is preferred over text, wherever it sits among the attachments")
    func urlPreferredOverText() {
        let table = [["public.plain-text"], ["public.url"]]
        let request = Self.firstQuestion(
            providerCount: table.count,
            accepting: [.text, .url],
            conforms: Self.conformance(table)
        )
        #expect(request == ExtensionPayloadRequest(providerIndex: 1, slot: .url))
        #expect(request?.typeIdentifier == "public.url")
    }

    @Test("text is asked for when no attachment is a URL")
    func textWhenNoURL() {
        let table = [["public.image"], ["public.plain-text"]]
        let request = Self.firstQuestion(
            providerCount: table.count,
            accepting: [.url, .text],
            conforms: Self.conformance(table)
        )
        #expect(request == ExtensionPayloadRequest(providerIndex: 1, slot: .text))
        #expect(request?.typeIdentifier == "public.plain-text")
    }

    @Test("a slot the extension does not accept is never asked for")
    func onlyAcceptedSlots() {
        let table = [["public.url"], ["public.plain-text"]]
        #expect(
            Self.firstQuestion(
                providerCount: table.count,
                accepting: [.text],
                conforms: Self.conformance(table)
            ) == ExtensionPayloadRequest(providerIndex: 1, slot: .text)
        )
        #expect(
            Self.firstQuestion(
                providerCount: 1,
                accepting: [.text],
                conforms: Self.conformance([["public.url"]])
            ) == nil
        )
    }

    @Test("no readable attachment means nothing to ask for")
    func noReadableAttachment() {
        #expect(
            Self.firstQuestion(
                providerCount: 0,
                accepting: [.url, .text],
                conforms: { _, _ in true }
            ) == nil
        )
        #expect(
            Self.firstQuestion(
                providerCount: 1,
                accepting: [.url, .text],
                conforms: Self.conformance([["public.image"]])
            ) == nil
        )
    }

    // MARK: - The URL slot falls back to text (V3-10, red-team I)

    /// A page shared with an empty link item and its text beside it: at the
    /// wave-5 base the attempt ended "nothing to save" with the text unread.
    private static func startedWithLinkAndText(
        _ table: [[String]] = [["public.url"], ["public.plain-text"]]
    ) -> (ExtensionPayloadResolver, ExtensionPayloadRequest?) {
        var resolver = ExtensionPayloadResolver()
        let first = resolver.begin(
            providerCount: table.count,
            accepting: [.url, .text],
            conforms: Self.conformance(table)
        )
        return (resolver, first)
    }

    @Test("a URL slot that reads blank falls back to the text slot, and the capture is text")
    func blankURLSlotFallsBackToText() {
        var (resolver, first) = Self.startedWithLinkAndText()
        #expect(first == ExtensionPayloadRequest(providerIndex: 0, slot: .url))

        let blank = resolver.receive(
            ExtensionPayloadResolver.read("   ", as: .url), attempt: resolver.attempt, sourceTitle: "Safari"
        )
        #expect(blank == ExtensionPayloadUpdate(changed: false, next: ExtensionPayloadRequest(providerIndex: 1, slot: .text)))
        #expect(resolver.state == .loading, "a blank link slot ended the attempt before the text was read")

        let fallback = resolver.receive(
            ExtensionPayloadResolver.read("quoted passage", as: .text), attempt: resolver.attempt, sourceTitle: "Safari"
        )
        #expect(fallback == ExtensionPayloadUpdate(changed: true, next: nil))
        #expect(resolver.state == .content(ExtensionPayload(text: "quoted passage", url: nil, sourceTitle: "Safari")))
    }

    @Test("a URL slot that reads unreadable falls back to text from the same attachment")
    func unreadableURLSlotFallsBackToText() {
        var (resolver, first) = Self.startedWithLinkAndText([["public.url", "public.plain-text"]])
        #expect(first == ExtensionPayloadRequest(providerIndex: 0, slot: .url))

        let update = resolver.receive(
            ExtensionPayloadResolver.read(nil, as: .url), attempt: resolver.attempt, sourceTitle: nil
        )
        #expect(update.next == ExtensionPayloadRequest(providerIndex: 0, slot: .text))
        #expect(resolver.state == .loading)
        resolver.receive(.text("the passage"), attempt: resolver.attempt, sourceTitle: nil)
        #expect(resolver.state == .content(ExtensionPayload(text: "the passage", url: nil, sourceTitle: nil)))
    }

    @Test("a fallback answer is labelled text even when it reads like a link")
    func fallbackIsNeverALink() {
        var (resolver, _) = Self.startedWithLinkAndText()
        resolver.receive(.nothingShared, attempt: resolver.attempt, sourceTitle: nil)
        // Whatever reading the controller reports for the text-slot question,
        // the capture is text: the reader shared text, not this link.
        resolver.receive(.url("https://example.com/quoted"), attempt: resolver.attempt, sourceTitle: nil)
        #expect(resolver.state == .content(
            ExtensionPayload(text: "https://example.com/quoted", url: nil, sourceTitle: nil)
        ))
        #expect(
            ExtensionPayloadResolver.read(URL(string: "https://example.com/quoted")!, as: .text)
                == .text("https://example.com/quoted")
        )
    }

    @Test("a URL slot that reads a link asks nothing more")
    func linkEndsTheAttempt() {
        var (resolver, _) = Self.startedWithLinkAndText()
        let update = resolver.receive(.url("https://example.com/a"), attempt: resolver.attempt, sourceTitle: nil)
        #expect(update == ExtensionPayloadUpdate(changed: true, next: nil))
        #expect(resolver.state == .content(ExtensionPayload(text: nil, url: "https://example.com/a", sourceTitle: nil)))
    }

    @Test("without a text attachment there is no fallback: blank is nothing, unreadable stays unreadable")
    func noTextAttachmentNoFallback() {
        var (blank, _) = Self.startedWithLinkAndText([["public.url"]])
        let outcome1 = blank.receive(.nothingShared, attempt: blank.attempt, sourceTitle: "Notes")
        #expect(outcome1
            == ExtensionPayloadUpdate(changed: true, next: nil))
        #expect(blank.state == .nothingShared(sourceTitle: "Notes"))

        var (unread, _) = Self.startedWithLinkAndText([["public.url"]])
        let outcome2 = unread.receive(.unrecognized, attempt: unread.attempt, sourceTitle: nil)
        #expect(outcome2.next == nil)
        #expect(unread.state == .unreadable(.unrecognizedItem))
    }

    @Test("an unreadable link slot then a blank text slot is unreadable, never nothing shared")
    func unreadableThenBlankIsUnreadable() {
        var (resolver, _) = Self.startedWithLinkAndText()
        resolver.receive(.unrecognized, attempt: resolver.attempt, sourceTitle: nil)
        let update = resolver.receive(.nothingShared, attempt: resolver.attempt, sourceTitle: nil)
        #expect(update == ExtensionPayloadUpdate(changed: true, next: nil))
        #expect(resolver.state == .unreadable(.unrecognizedItem))
    }

    @Test("a text-slot answer that is blank ends the attempt; the text slot never falls back")
    func textSlotDoesNotFallBack() {
        var resolver = ExtensionPayloadResolver()
        let first = resolver.begin(
            providerCount: 2,
            accepting: [.text],
            conforms: Self.conformance([["public.url"], ["public.plain-text"]])
        )
        #expect(first == ExtensionPayloadRequest(providerIndex: 1, slot: .text))
        let outcome3 = resolver.receive(.nothingShared, attempt: resolver.attempt, sourceTitle: nil)
        #expect(outcome3
            == ExtensionPayloadUpdate(changed: true, next: nil))
        #expect(resolver.state == .nothingShared(sourceTitle: nil))
    }

    // MARK: - The controllers delegate (red-team E)

    /// The repository root, from this file's own location:
    /// `<root>/SharedExtensionKit/Tests/SharedExtensionKitTests/<this file>`.
    private static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
    }

    private static let controllers = [
        "ShareExtension/ShareViewController.swift",
        "ActionExtension/ActionViewController.swift",
    ]

    /// Every coercion the resolver owns. A controller that casts the host's
    /// item itself has gone back to deciding what the item means, and the
    /// casts it used to make are exactly the ones that turned `Data` and
    /// attributed text into "nothing".
    private static let forbiddenDecisions = [
        "as? String",
        "as? NSString",
        "as? URL",
        "as? NSURL",
        "as? Data",
        "as? NSAttributedString",
        "hasResolvedPayload",
        "payloadDeadline",
    ]

    @Test("no as? String decision and no hasResolvedPayload race remain; both controllers call the resolver")
    func controllersDelegateToTheResolver() throws {
        for path in Self.controllers {
            let text = try Self.source(path)
            for decision in Self.forbiddenDecisions {
                #expect(!text.contains(decision), "\(path) still decides for itself: \(decision)")
            }
            // V3-10 remediation: the controllers reach the resolver through
            // `ExtensionPayloadLoader`, which `ExtensionPayloadLoaderTests`
            // executes; `ExtensionAttemptTests` bans a loop of their own.
            #expect(text.contains("ExtensionPayloadLoader("), "\(path) does not call the resolver through the loader")
        }
        // ...and the loader they delegate to is the one making these calls,
        // in the file the extension targets compile.
        let loader = try Self.source("SharedExtensionKit/ExtensionPayloadResolver.swift")
        let loop = try #require(loader.range(of: "// MARK: - ExtensionPayloadLoader"))
        let body = String(loader[loop.lowerBound...])
        for call in [
            // The resolver chooses each attempt's questions, so the loader
            // starts an attempt with `begin` and never picks the request.
            "resolver.begin(",
            "ExtensionPayloadResolver.read(",
            "ExtensionPayloadResolver.deadline",
            "resolver.deadlineExpired(attempt: attempt)",
            "resolver.receive(reading, attempt: attempt,",
            "resolver.retry()",
        ] {
            #expect(body.contains(call), "ExtensionPayloadLoader does not call the resolver: \(call)")
        }
        #expect(!body.contains("ExtensionPayloadResolver.request("))
    }

    @Test("both screens draw the unreadable state with a retry")
    func screensOfferTheRetry() throws {
        for path in ["ShareExtension/ShareView.swift", "ActionExtension/ActionView.swift"] {
            let text = try Self.source(path)
            #expect(text.contains("case .unreadable"), "\(path) has no unreadable state")
            #expect(text.contains("Couldn't read what was shared"), "\(path) does not say it couldn't read the share")
            #expect(text.contains("onRetry"), "\(path) offers no retry")
        }
    }
}
