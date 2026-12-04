import Foundation

import SwiftUI

// MARK: - The announcement seam (CL-059)

/// How urgently VoiceOver should speak an announcement.
public enum CFAnnouncementPriority: Sendable, Hashable {
    /// Queued behind speech already in progress.
    case normal
    /// Interrupts lower-priority speech. Errors use this.
    case high
}

/// One sentence for VoiceOver to speak, with its priority.
public struct CFAnnouncement: Sendable, Hashable {
    public let text: String
    public let priority: CFAnnouncementPriority

    public init(_ text: String, priority: CFAnnouncementPriority = .normal) {
        self.text = text
        self.priority = priority
    }
}

/// The one place the app posts a VoiceOver announcement.
///
/// A transient message (a toast, a receipt, a confirmation) is drawn and then
/// taken away on a timer. A VoiceOver user whose focus is elsewhere never meets
/// it unless it is spoken, so every timed message site announces once, through
/// this seam, when its message appears.
///
/// Injectable so a package test can observe what a site posted: views read it
/// from the environment (``SwiftUI/EnvironmentValues/cfAnnouncer``), models take
/// it in their initialiser. ``system`` is the production poster and the only
/// `AccessibilityNotification` call in the app; tests pass a spy built with
/// ``init(deliver:)``.
///
/// Posting proves only that the app asked VoiceOver to speak. A simulator runs
/// no VoiceOver, so whether the words are heard is a device check, never a
/// package test.
public struct CFAnnouncer: Sendable {

    private let deliver: @MainActor @Sendable (CFAnnouncement) -> Void

    /// An announcer that hands every announcement to `deliver`.
    public init(deliver: @escaping @MainActor @Sendable (CFAnnouncement) -> Void) {
        self.deliver = deliver
    }

    /// Asks VoiceOver to speak `text`. Blank text is never posted: an empty
    /// announcement is silence that looks like work.
    @MainActor
    public func announce(_ text: String, priority: CFAnnouncementPriority = .normal) {
        post(CFAnnouncement(text, priority: priority))
    }

    /// Posts `announcement` unless its text is blank.
    @MainActor
    public func post(_ announcement: CFAnnouncement) {
        guard !announcement.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        deliver(announcement)
    }

    /// The production poster: `AccessibilityNotification.Announcement`, with
    /// high speech priority for ``CFAnnouncementPriority/high``.
    public static let system = CFAnnouncer { announcement in
        var spoken = AttributedString(announcement.text)
        if announcement.priority == .high {
            spoken.accessibilitySpeechAnnouncementPriority = .high
        }
        AccessibilityNotification.Announcement(spoken).post()
    }
}

public extension EnvironmentValues {
    /// The announcer views post through. Production uses ``CFAnnouncer/system``.
    @Entry var cfAnnouncer: CFAnnouncer = .system
}

// MARK: - Announce when a message appears

private struct CFAnnouncementModifier: ViewModifier {
    let text: String?
    let priority: CFAnnouncementPriority
    @Environment(\.cfAnnouncer) private var announcer

    func body(content: Content) -> some View {
        content.onChange(of: text, initial: true) { _, newText in
            guard let newText else { return }
            announcer.announce(newText, priority: priority)
        }
    }
}

public extension View {
    /// Announces `text` once when this view appears with it, and once each time
    /// it changes to a new non-`nil` value. `nil` announces nothing.
    ///
    /// Put it on the message itself (inside the `if` that shows it) or pass the
    /// shown text and `nil` otherwise, so the announcement is exactly the
    /// message appearing — never a re-render, never a token of a stream.
    func cfAnnouncement(_ text: String?, priority: CFAnnouncementPriority = .normal) -> some View {
        modifier(CFAnnouncementModifier(text: text, priority: priority))
    }
}

// MARK: - Dismissal policy (CL-059)

/// When a transient message may leave the screen.
///
/// Pure, so the rule is provable without a renderer: an error never disappears
/// while VoiceOver runs — the user may not have reached it yet — and stays
/// until a labelled Dismiss control or a newer message replaces it. Every other
/// message keeps the timing its site already had.
public enum CFMessageDismissalPolicy {

    /// The delay after which a message is taken away, or `nil` when it stays
    /// until dismissed or replaced.
    public static func autoDismissDelay(
        base: Duration,
        isError: Bool,
        voiceOverRunning: Bool
    ) -> Duration? {
        persists(isError: isError, voiceOverRunning: voiceOverRunning) ? nil : base
    }

    /// Whether a message outlives its site's own timer.
    public static func persists(isError: Bool, voiceOverRunning: Bool) -> Bool {
        isError && voiceOverRunning
    }
}

// MARK: - Message presenter (CL-059)

/// A message as a presenter shows it.
public struct CFTransientMessage: Sendable, Hashable {
    public let text: String
    public let isError: Bool
    /// What VoiceOver speaks for it: the text, prefixed for an error.
    public let spokenText: String

    public init(text: String, isError: Bool, spokenText: String? = nil) {
        self.text = text
        self.isError = isError
        self.spokenText = spokenText ?? text
    }
}

/// Turns a site's own message state (a value its model sets and clears on a
/// timer) into what is on screen, applying ``CFMessageDismissalPolicy``.
///
/// The site keeps its model and its timer; it feeds each change here and draws
/// ``displayed``. A new message is shown and announced once (high priority for
/// an error). The model clearing its value takes the message away, except an
/// error under VoiceOver, which stays — with ``offersDismiss`` true, so the
/// site draws a labelled Dismiss control — until ``dismiss()`` or a newer
/// message.
public struct CFMessagePresenter: Sendable, Equatable {

    /// The message on screen, or `nil`.
    public private(set) var displayed: CFTransientMessage?
    /// `true` while ``displayed`` is held past its site's timer.
    public private(set) var isHeld = false

    public init() {}

    /// The site's message changed to `message` (`nil`: its timer cleared it).
    /// Returns the announcement to post, if any.
    public mutating func sourceChanged(
        to message: CFTransientMessage?,
        voiceOverRunning: Bool
    ) -> CFAnnouncement? {
        guard let message else {
            if let current = displayed,
               CFMessageDismissalPolicy.persists(isError: current.isError, voiceOverRunning: voiceOverRunning) {
                isHeld = true
            } else {
                displayed = nil
                isHeld = false
            }
            return nil
        }
        displayed = message
        isHeld = false
        return CFAnnouncement(message.spokenText, priority: message.isError ? .high : .normal)
    }

    /// Whether the site should draw its labelled Dismiss control.
    public var offersDismiss: Bool { isHeld }

    /// The user dismissed the message.
    public mutating func dismiss() {
        displayed = nil
        isHeld = false
    }
}
