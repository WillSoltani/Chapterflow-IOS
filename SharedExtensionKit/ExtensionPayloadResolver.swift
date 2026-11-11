import Foundation

// MARK: - ExtensionPayloadResolver
//
// What the Share and Action extensions make of whatever the host app hands
// them, and when (CR2-third-party-extensions-policy-06, CL-151).
//
// Both view controllers used to decide this themselves, and nothing executed
// the decision. Three things were wrong with it:
// - A provider that had not answered by the deadline was resolved to the same
//   state as a share that carried nothing, so a reader who had just selected a
//   passage was told nothing was selected.
// - Only `String` and `URL` items were understood. An item handed over as
//   `Data` or as attributed text became "nothing" as well.
// - The first resolution won outright, so a payload that arrived a moment
//   after the deadline was dropped while the reader looked at that wrong state
//   with no way to try again.
//
// Three more were wrong after that (V3-10): an answer was not tied to the
// attempt that asked for it, so a late answer from before Try Again could
// settle the retry; Try Again after an unreadable item asked the host the
// very question that had just failed; and a URL slot that read blank never
// fell back to the text the host also offered. The resolver now owns each
// attempt's questions (``ExtensionPayloadResolver/begin(providerCount:accepting:conforms:)``)
// and every answer carries its attempt.
//
// This type is the whole decision, and it is pure: no UIKit, no I/O, no
// clock. ``ExtensionPayloadLoader`` (below) owns the providers and the timer
// and reports what happened; the resolver says what the screen shows. Like the rest of this
// directory it is compiled into both extension targets AND into the
// `SharedExtensionKit` package, so `ExtensionPayloadResolverTests` runs the
// code that ships. It must not import anything under `Packages/` (RF4).

/// Which kind of item a provider is asked for.
enum ExtensionPayloadSlot: Hashable, Sendable {
    case url
    case text

    /// The uniform type identifier the provider is asked to load:
    /// `UTType.url` and `UTType.plainText`, spelled out so this file needs
    /// nothing beyond Foundation.
    var typeIdentifier: String {
        switch self {
        case .url: "public.url"
        case .text: "public.plain-text"
        }
    }

    /// The order slots are tried in: a link over text, so a page shared
    /// together with its title or a quote is saved as the page.
    static let preference: [ExtensionPayloadSlot] = [.url, .text]
}

/// Which attachment to load, and as what.
struct ExtensionPayloadRequest: Hashable, Sendable {
    let providerIndex: Int
    let slot: ExtensionPayloadSlot

    var typeIdentifier: String { slot.typeIdentifier }
}

/// What one provider answered, already coerced. Produced by
/// ``ExtensionPayloadResolver/read(_:as:)`` on whatever queue the provider
/// calls back on, so it carries values only.
enum ExtensionPayloadReading: Equatable, Sendable {
    /// Text to save, exactly as handed over.
    case text(String)
    /// A link to save, trimmed.
    case url(String)
    /// The host handed over nothing savable: no attachment of a kind this
    /// extension takes, or an item that reads as blank.
    case nothingShared
    /// The host handed over something this extension could not read: no item
    /// at all from a provider that claimed one, or an item of no readable kind.
    case unrecognized
}

/// What the host shared, ready for the screen.
struct ExtensionPayload: Equatable, Sendable {
    var text: String?
    var url: String?
    var sourceTitle: String?
}

/// Why the extension could not read what was shared. Both are worth a retry.
enum ExtensionPayloadUnreadableReason: Equatable, Sendable {
    /// No answer before ``ExtensionPayloadResolver/deadline``.
    case timedOut
    /// An answer this extension could not turn into text or a link.
    case unrecognizedItem
}

/// What a reported answer did: whether the screen changed, and the next
/// question of the same attempt, if any (V3-10).
struct ExtensionPayloadUpdate: Equatable, Sendable {
    /// Whether the screen changed, so the controller redraws.
    let changed: Bool
    /// The question to ask next IN THE SAME ATTEMPT, with that attempt's id:
    /// the text slot after a URL slot that read blank or unreadable. `nil`
    /// when the attempt asks nothing more.
    let next: ExtensionPayloadRequest?

    static let unchanged = ExtensionPayloadUpdate(changed: false, next: nil)
}

/// What the screen shows.
enum ExtensionPayloadState: Equatable, Sendable {
    /// Still waiting for the host.
    case loading
    /// Something to save. Once here the screen is the reader's: they may be
    /// writing a note or about to tap Save, so nothing replaces it.
    case content(ExtensionPayload)
    /// The host truly shared nothing this extension can save. A retry would
    /// ask the same attachments the same question, so none is offered.
    case nothingShared(sourceTitle: String?)
    /// The host shared something and this extension could not read it. This is
    /// NOT "nothing shared": the reader did share something, so the screen says
    /// it couldn't read it and offers a retry.
    case unreadable(ExtensionPayloadUnreadableReason)

    /// Whether the screen offers Try Again.
    var isRetryable: Bool {
        if case .unreadable = self { return true }
        return false
    }
}

/// The decision itself: one value per extension launch, owned by the view
/// controller, which reports each event and redraws when a call returns `true`.
struct ExtensionPayloadResolver: Equatable, Sendable {

    /// How long a host provider gets before the screen says it couldn't read
    /// the share. A provider that never calls back must not leave the reader on
    /// a spinner; the deadline ends the wait, not the attempt: an answer that
    /// arrives later is still taken (see ``receive(_:attempt:sourceTitle:)``).
    static let deadline: TimeInterval = 5

    private(set) var state: ExtensionPayloadState = .loading

    /// Which load is current. The controller hands it to that load's deadline
    /// and to every answer that load reports, so neither a deadline nor an
    /// answer from an earlier attempt can settle a retry (V3-10, invariant 8).
    private(set) var attempt = 1

    /// The questions the current attempt asks, in order: the preferred slot,
    /// then the text slot as its fallback. Empty until ``begin(providerCount:accepting:conforms:)``.
    private var plan: [ExtensionPayloadRequest] = []
    /// The question of ``plan`` the current attempt is waiting on.
    private var step = 0
    /// Whether the current attempt knows of an unreadable answer: one of its
    /// own, or one an earlier attempt got to a question this attempt skips.
    /// A blank answer after it is then not mistaken for a share that carried
    /// nothing (unknown is not empty).
    private var attemptSawUnreadable = false
    /// Every question the host has already answered without anything to
    /// save, in any attempt of this round. A retry asks something else first.
    private var answeredEmpty: Set<ExtensionPayloadRequest> = []
    /// The questions of ``answeredEmpty`` whose answer was unreadable rather
    /// than blank.
    private var answeredUnreadable: Set<ExtensionPayloadRequest> = []

    // MARK: - Which attachment

    /// Starts the current attempt's questions from the host's providers as
    /// they are NOW (the loader re-reads `NSExtensionContext.inputItems`
    /// for every attempt) and returns the attachment to load first, or `nil`
    /// when none is of a kind this extension takes (the controller then
    /// reports ``ExtensionPayloadReading/nothingShared``).
    ///
    /// A URL is preferred over text wherever it sits among the attachments.
    /// `conforms(index, typeIdentifier)` answers for the host's provider at
    /// `index`; it is called synchronously and never kept.
    ///
    /// An attempt asks at most one question per slot, in
    /// ``ExtensionPayloadSlot/preference`` order: the URL slot first, then the
    /// text slot as its fallback (see ``receive(_:attempt:sourceTitle:)``).
    /// A question the host already answered with nothing to save, in an
    /// earlier attempt, is skipped in favour of the next provider of that
    /// slot, so Try Again after an unreadable item does not ask the host the
    /// question it just failed. Once every question the attachments allow has
    /// been answered that way, the round starts over: the reader asked to try
    /// again, and asking the host again is all there is left to ask.
    mutating func begin(
        providerCount: Int,
        accepting accepted: [ExtensionPayloadSlot],
        conforms: (Int, String) -> Bool
    ) -> ExtensionPayloadRequest? {
        let all = Self.candidates(providerCount: providerCount, accepting: accepted, conforms: conforms)
        var questions = Self.plan(from: all, skipping: answeredEmpty)
        if questions.isEmpty, !all.isEmpty {
            answeredEmpty.removeAll()
            answeredUnreadable.removeAll()
            questions = Self.plan(from: all, skipping: [])
        }
        plan = questions
        step = 0
        attemptSawUnreadable = !answeredUnreadable.isEmpty
        return plan.first
    }

    /// Every (provider, slot) pair the host can be asked, in preference order.
    private static func candidates(
        providerCount: Int,
        accepting accepted: [ExtensionPayloadSlot],
        conforms: (Int, String) -> Bool
    ) -> [ExtensionPayloadRequest] {
        ExtensionPayloadSlot.preference.filter(accepted.contains).flatMap { slot in
            (0..<max(providerCount, 0))
                .filter { conforms($0, slot.typeIdentifier) }
                .map { ExtensionPayloadRequest(providerIndex: $0, slot: slot) }
        }
    }

    /// The first candidate of each slot that is not in `skipped`.
    private static func plan(
        from candidates: [ExtensionPayloadRequest],
        skipping skipped: Set<ExtensionPayloadRequest>
    ) -> [ExtensionPayloadRequest] {
        ExtensionPayloadSlot.preference.compactMap { slot in
            candidates.first { $0.slot == slot && !skipped.contains($0) }
        }
    }

    // MARK: - Coercion

    /// Turns a provider's item into text or a link.
    ///
    /// Understood: `URL`/`NSURL`, `String`/`NSString`, `NSAttributedString`
    /// (its characters) and `Data`/`NSData` holding UTF-8. Anything else, and
    /// no item at all, is ``ExtensionPayloadReading/unrecognized``; it is never
    /// read as an empty share. From the URL slot, text that is a single
    /// scheme-bearing link reads as a link and any other text is kept as text
    /// rather than dropped. From the text slot everything reads as text.
    static func read(_ item: Any?, as slot: ExtensionPayloadSlot) -> ExtensionPayloadReading {
        guard let item else { return .unrecognized }

        if let url = item as? URL {
            return reading(ofURL: url.absoluteString, as: slot)
        }
        if let url = item as? NSURL, let absolute = url.absoluteString {
            return reading(ofURL: absolute, as: slot)
        }

        let string: String
        if let attributed = item as? NSAttributedString {
            string = attributed.string
        } else if let plain = item as? String {
            string = plain
        } else if let bridged = item as? NSString {
            string = bridged as String
        } else if let data = item as? Data {
            guard let decoded = String(data: data, encoding: .utf8) else { return .unrecognized }
            string = decoded
        } else {
            return .unrecognized
        }

        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .nothingShared }
        if slot == .url, isLink(trimmed) {
            return .url(trimmed)
        }
        return .text(string)
    }

    private static func reading(ofURL absolute: String, as slot: ExtensionPayloadSlot) -> ExtensionPayloadReading {
        let trimmed = absolute.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .nothingShared }
        return slot == .url ? .url(trimmed) : .text(trimmed)
    }

    /// One token with a scheme. Whitespace rules out prose that merely
    /// contains a colon ("Note: …"), which `URL(string:)` would otherwise
    /// percent-encode into a "link".
    private static func isLink(_ candidate: String) -> Bool {
        guard candidate.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: candidate),
              let scheme = url.scheme, !scheme.isEmpty
        else { return false }
        return true
    }

    // MARK: - Events

    /// A provider answered the question of `answered`, the attempt that asked
    /// it. Returns whether the screen changes and what to ask next.
    ///
    /// - An answer from an earlier attempt is discarded whatever it carries:
    ///   the reader tapped Try Again and the host is being asked again, so
    ///   only this attempt's answers count (V3-10, invariant 8).
    /// - Content is taken while the screen is loading or showing that it
    ///   couldn't read the share. That is how a late payload replaces the
    ///   unreadable state: the reader has nothing to edit there, only a
    ///   retry, so nothing of theirs is lost.
    /// - Once content is on screen the first response has won. The reader may
    ///   be writing a note against it, so no later answer replaces it.
    /// - A URL slot that reads blank or unreadable is not the end of the
    ///   attempt when a text slot exists: the update names the text-slot
    ///   question to ask next, and its answer is labelled text, never a link
    ///   (invariant 9).
    /// - A blank or unreadable answer that ends the attempt settles only a
    ///   screen that is still loading. Arriving after the deadline it changes
    ///   nothing: the retry stays on screen. An attempt with an unreadable
    ///   answer in it ends unreadable, never "nothing shared".
    @discardableResult
    mutating func receive(
        _ reading: ExtensionPayloadReading,
        attempt answered: Int,
        sourceTitle: String?
    ) -> ExtensionPayloadUpdate {
        guard answered == attempt else { return .unchanged }
        let asked = step < plan.count ? plan[step] : nil

        switch reading {
        case .text(let text):
            return ExtensionPayloadUpdate(
                changed: show(ExtensionPayload(text: text, url: nil, sourceTitle: sourceTitle)),
                next: nil
            )
        case .url(let url) where asked?.slot == .text:
            // Asked for text, so it is text, whatever it looks like.
            return ExtensionPayloadUpdate(
                changed: show(ExtensionPayload(text: url, url: nil, sourceTitle: sourceTitle)),
                next: nil
            )
        case .url(let url):
            return ExtensionPayloadUpdate(
                changed: show(ExtensionPayload(text: nil, url: url, sourceTitle: sourceTitle)),
                next: nil
            )
        case .nothingShared, .unrecognized:
            if let asked { answeredEmpty.insert(asked) }
            if reading == .unrecognized {
                attemptSawUnreadable = true
                if let asked { answeredUnreadable.insert(asked) }
            }
            if asked?.slot == .url, step + 1 < plan.count, plan[step + 1].slot == .text {
                step += 1
                return ExtensionPayloadUpdate(changed: false, next: plan[step])
            }
            step = plan.count
            guard state == .loading else { return .unchanged }
            state = attemptSawUnreadable
                ? .unreadable(.unrecognizedItem)
                : .nothingShared(sourceTitle: sourceTitle)
            return ExtensionPayloadUpdate(changed: true, next: nil)
        }
    }

    /// The deadline armed for `attempt` fired. Returns whether the screen
    /// changes: only a load that is current and still waiting turns into the
    /// retryable unreadable state.
    @discardableResult
    mutating func deadlineExpired(attempt expired: Int) -> Bool {
        guard expired == attempt, state == .loading else { return false }
        state = .unreadable(.timedOut)
        return true
    }

    /// The reader tapped Try Again. Returns whether a new load should start:
    /// only from the unreadable state, which then goes back to loading under a
    /// new ``attempt``. The controller then re-reads the host's input items,
    /// calls ``begin(providerCount:accepting:conforms:)`` for the new attempt
    /// and arms a new deadline for it. The previous attempt's questions are
    /// dropped here, so nothing it is still waiting on can settle this one.
    @discardableResult
    mutating func retry() -> Bool {
        guard state.isRetryable else { return false }
        attempt += 1
        state = .loading
        plan = []
        step = 0
        attemptSawUnreadable = false
        return true
    }

    private mutating func show(_ payload: ExtensionPayload) -> Bool {
        switch state {
        case .loading, .unreadable:
            state = .content(payload)
            return true
        case .content, .nothingShared:
            return false
        }
    }
}

// MARK: - ExtensionPayloadLoader
//
// The impure half both controllers used to write out themselves, and nothing
// executed (V3-10 remediation): read the host's items for an attempt, arm that
// attempt's deadline, load each question from THOSE items, and report every
// reply with the attempt that asked. A controller that stamped a late reply
// with the current attempt, or loaded a retry from the attachments an earlier
// attempt read, compiled and passed every resolver test, so the loop lives
// here, where `ExtensionPayloadLoaderTests` drives it with providers that
// reply after Try Again. The controllers supply the host, the redraw and
// nothing else.

/// One attachment of the host's share, as the loader asks it.
protocol ExtensionPayloadAttachment {
    func conforms(to typeIdentifier: String) -> Bool
    /// Loads `request` and hands back the coerced reading, on any queue, at
    /// any time, or never.
    func load(_ request: ExtensionPayloadRequest, reply: @escaping @Sendable (ExtensionPayloadReading) -> Void)
}

extension NSItemProvider: ExtensionPayloadAttachment {
    func conforms(to typeIdentifier: String) -> Bool {
        hasItemConformingToTypeIdentifier(typeIdentifier)
    }

    func load(_ request: ExtensionPayloadRequest, reply: @escaping @Sendable (ExtensionPayloadReading) -> Void) {
        let slot = request.slot
        loadItem(forTypeIdentifier: request.typeIdentifier, options: nil) { item, _ in
            reply(ExtensionPayloadResolver.read(item, as: slot))
        }
    }
}

/// What one attempt read from the host's `NSExtensionContext.inputItems`.
struct ExtensionPayloadShare {
    var attachments: [any ExtensionPayloadAttachment]
    var sourceTitle: String?

    /// Which of the host item's two titles names the share when both are set.
    enum TitleOrder: Sendable {
        /// The item's content text, then its title (Share).
        case contentTextFirst
        /// The item's title, then its content text (Action).
        case titleFirst
    }

    /// What `context` hands over NOW: its first input item's attachments and
    /// title, or `nil` when it handed over no item. The loader calls this once
    /// per attempt, so nothing an earlier attempt read reaches a retry (V3-10).
    @MainActor
    static func reading(_ context: NSExtensionContext?, titles: TitleOrder) -> ExtensionPayloadShare? {
        guard let item = context?.inputItems.first as? NSExtensionItem else { return nil }
        let content = item.attributedContentText?.string
        let title = item.attributedTitle?.string
        return ExtensionPayloadShare(
            attachments: (item.attachments ?? []).map { $0 as any ExtensionPayloadAttachment },
            sourceTitle: titles == .contentTextFirst ? (content ?? title) : (title ?? content)
        )
    }
}

/// Runs the attempts of one extension launch against the host.
@MainActor
final class ExtensionPayloadLoader {
    /// Runs `fire` on the main actor after `delay` seconds.
    typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void
    /// Runs `work` on the main actor; called from whatever queue a provider replies on.
    typealias Deliver = @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void

    private(set) var resolver = ExtensionPayloadResolver()
    var state: ExtensionPayloadState { resolver.state }

    private let accepting: [ExtensionPayloadSlot]
    private let readHost: @MainActor () -> ExtensionPayloadShare?
    private let changed: @MainActor () -> Void
    private let schedule: Schedule
    private let deliver: Deliver
    /// The attachments the CURRENT attempt read; every question it asks is
    /// loaded from these and from nothing an earlier attempt read.
    private var attachments: [any ExtensionPayloadAttachment] = []

    /// - Parameters:
    ///   - readHost: reads the host's input items as they are now; called
    ///     once per attempt. `nil` when the host handed over no item.
    ///   - changed: the screen changed; redraw from ``state``.
    init(
        accepting: [ExtensionPayloadSlot],
        readHost: @escaping @MainActor () -> ExtensionPayloadShare?,
        changed: @escaping @MainActor () -> Void,
        schedule: @escaping Schedule = ExtensionPayloadLoader.mainQueueSchedule,
        deliver: @escaping Deliver = ExtensionPayloadLoader.mainQueueDeliver
    ) {
        self.accepting = accepting
        self.readHost = readHost
        self.changed = changed
        self.schedule = schedule
        self.deliver = deliver
    }

    /// The loader both controllers ship. The controller hands over its live
    /// extension context and nothing it read from it: every attempt reads
    /// `host()`'s input items afresh through ``ExtensionPayloadShare/reading(_:titles:)``,
    /// so no controller holds an earlier attempt's items for Try Again to
    /// replay (V3-10, invariant 8). `ExtensionPayloadLoaderTests` executes this
    /// path with a context whose items change between attempts.
    convenience init(
        accepting: [ExtensionPayloadSlot],
        titles: ExtensionPayloadShare.TitleOrder,
        host: @escaping @MainActor () -> NSExtensionContext?,
        changed: @escaping @MainActor () -> Void,
        schedule: @escaping Schedule = ExtensionPayloadLoader.mainQueueSchedule,
        deliver: @escaping Deliver = ExtensionPayloadLoader.mainQueueDeliver
    ) {
        self.init(
            accepting: accepting,
            readHost: { ExtensionPayloadShare.reading(host(), titles: titles) },
            changed: changed,
            schedule: schedule,
            deliver: deliver
        )
    }

    /// Production deadline: the main queue, after `delay` seconds.
    static func mainQueueSchedule(_ delay: TimeInterval, _ fire: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { fire() } }
    }

    /// Production delivery: the main queue, from whatever queue a provider replied on.
    nonisolated static func mainQueueDeliver(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    /// Starts the current attempt: arms its deadline, re-reads the host and
    /// asks the first question the resolver chooses.
    func load() {
        let attempt = resolver.attempt
        schedule(ExtensionPayloadResolver.deadline) { [weak self] in
            guard let self, self.resolver.deadlineExpired(attempt: attempt) else { return }
            self.changed()
        }
        guard let share = readHost() else {
            attachments = []
            report(.nothingShared, attempt: attempt, sourceTitle: nil)
            return
        }
        let found = share.attachments
        attachments = found
        guard let request = resolver.begin(
            providerCount: found.count,
            accepting: accepting,
            conforms: { found[$0].conforms(to: $1) }
        ) else {
            report(.nothingShared, attempt: attempt, sourceTitle: share.sourceTitle)
            return
        }
        ask(request, attempt: attempt, sourceTitle: share.sourceTitle)
    }

    /// Try Again: only from the retryable state, under a new attempt that
    /// asks the host again.
    func retry() {
        guard resolver.retry() else { return }
        changed()
        load()
    }

    private func ask(_ request: ExtensionPayloadRequest, attempt: Int, sourceTitle: String?) {
        // `attempt == resolver.attempt` always holds today: `load()` asks with
        // the attempt it just read, and `report` asks only for a `next` that
        // `receive` returns, which it does only for the current attempt. The
        // check is defensive and no test can tell it apart (red-team L1): a
        // stale question must never be loaded from the current attempt's
        // attachments.
        guard attempt == resolver.attempt, attachments.indices.contains(request.providerIndex) else { return }
        let deliver = self.deliver
        attachments[request.providerIndex].load(request) { [weak self] reading in
            deliver { self?.report(reading, attempt: attempt, sourceTitle: sourceTitle) }
        }
    }

    private func report(_ reading: ExtensionPayloadReading, attempt: Int, sourceTitle: String?) {
        let outcome = resolver.receive(reading, attempt: attempt, sourceTitle: sourceTitle)
        if outcome.changed {
            changed()
        }
        if let next = outcome.next {
            ask(next, attempt: attempt, sourceTitle: sourceTitle)
        }
    }
}
