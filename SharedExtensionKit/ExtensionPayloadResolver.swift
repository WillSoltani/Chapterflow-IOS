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
// This type is the whole decision, and it is pure: no UIKit, no I/O, no
// clock. The controllers own the providers and the timer and report what
// happened; the resolver says what the screen shows. Like the rest of this
// directory it is compiled into both extension targets AND into the
// `SharedExtensionKit` package, so `ExtensionPayloadResolverTests` runs the
// code that ships. It must not import anything under `Packages/` (RF4).

/// Which kind of item a provider is asked for.
enum ExtensionPayloadSlot: Equatable, Sendable {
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
struct ExtensionPayloadRequest: Equatable, Sendable {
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
    /// arrives later is still taken (see ``receive(_:sourceTitle:)``).
    static let deadline: TimeInterval = 5

    private(set) var state: ExtensionPayloadState = .loading

    /// Which load is current. The controller hands it to that load's deadline,
    /// so a deadline armed for an earlier attempt cannot fail a retry early.
    private(set) var attempt = 1

    // MARK: - Which attachment

    /// The attachment to load, or `nil` when none is of a kind this extension
    /// takes (the controller then reports ``ExtensionPayloadReading/nothingShared``).
    ///
    /// A URL is preferred over text wherever it sits among the attachments.
    /// `conforms(index, typeIdentifier)` answers for the host's provider at
    /// `index`; it is called synchronously and never kept.
    static func request(
        providerCount: Int,
        accepting accepted: [ExtensionPayloadSlot],
        conforms: (Int, String) -> Bool
    ) -> ExtensionPayloadRequest? {
        for slot in ExtensionPayloadSlot.preference where accepted.contains(slot) {
            for index in 0..<max(providerCount, 0) where conforms(index, slot.typeIdentifier) {
                return ExtensionPayloadRequest(providerIndex: index, slot: slot)
            }
        }
        return nil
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

    /// A provider answered. Returns whether the screen changes.
    ///
    /// - Content is taken while the screen is loading or showing that it
    ///   couldn't read the share. That is how a late payload replaces the
    ///   unreadable state: the reader has nothing to edit there, only a
    ///   retry, so nothing of theirs is lost.
    /// - Once content is on screen the first response has won. The reader may
    ///   be writing a note against it, so no later answer replaces it.
    /// - A blank or unreadable answer settles only a screen that is still
    ///   loading. Arriving after the deadline it changes nothing: the retry
    ///   stays on screen.
    @discardableResult
    mutating func receive(_ reading: ExtensionPayloadReading, sourceTitle: String?) -> Bool {
        switch reading {
        case .text(let text):
            return show(ExtensionPayload(text: text, url: nil, sourceTitle: sourceTitle))
        case .url(let url):
            return show(ExtensionPayload(text: nil, url: url, sourceTitle: sourceTitle))
        case .nothingShared:
            guard state == .loading else { return false }
            state = .nothingShared(sourceTitle: sourceTitle)
            return true
        case .unrecognized:
            guard state == .loading else { return false }
            state = .unreadable(.unrecognizedItem)
            return true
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
    /// new ``attempt``. The controller then asks the providers again and arms a
    /// new deadline for that attempt.
    @discardableResult
    mutating func retry() -> Bool {
        guard state.isRetryable else { return false }
        attempt += 1
        state = .loading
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
