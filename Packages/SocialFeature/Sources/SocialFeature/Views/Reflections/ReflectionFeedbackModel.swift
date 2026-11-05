import Foundation
import Observation
import CoreKit
import os

// MARK: - What feedback is asked for

/// The reflection one feedback request is about: a server-confirmed reflection
/// on one example, as the route reads it.
public struct ReflectionFeedbackTarget: Hashable, Sendable {
    public let exampleId: String
    /// The reflection text, trimmed as the route trims it (`route.ts:51`).
    public let text: String
}

/// The feedback part's fixed copy, in one place so tests read what the screen
/// says. Nothing here calls the feedback saved: the route caches it server-side
/// (`route.ts:176-192`), but no read the app makes returns it (invariant 7).
enum ReflectionFeedbackCopy {
    static let request = String(localized: "Get AI feedback")
    static let requestAccessibility = String(localized: "Get AI feedback on this reflection")
    static let requestHint = String(localized: "Sends this reflection to ChapterFlow's AI processor.")
    static let heading = String(localized: "AI feedback")
    static let arriving = String(localized: "AI feedback is arriving…")
    static let incomplete = String(localized: "AI feedback incomplete")
    static let partialNote = String(localized: "Only part of the feedback arrived.")
    static let retry = String(localized: "Try again")
    static let retryAccessibility = String(localized: "Ask for AI feedback again")

    static func arrivingAccessibility(_ partial: String) -> String {
        partial.isEmpty ? arriving : String(localized: "AI feedback, still arriving: \(partial)")
    }

    static func completeAccessibility(_ text: String) -> String {
        String(localized: "AI feedback: \(text)")
    }

    static func incompleteAccessibility(partial: String, error: UserFacingError) -> String {
        partial.isEmpty
            ? String(localized: "AI feedback unavailable. \(error.title). \(error.message)")
            : String(localized: "AI feedback incomplete. \(partialNote) \(partial). \(error.title). \(error.message)")
    }
}

// MARK: - ReflectionFeedbackModel

/// AI feedback on the chapter's saved reflections (V2-14), behind the OD-09
/// AI-processing consent.
///
/// - Consent: ``target(for:)`` names nothing and ``request(_:)`` sends nothing
///   unless the account agreed to the AI-processing disclosure
///   (`AIProcessingConsent`, keyed by the repository's ``ReflectionFeedbackRepository/consentNamespace``).
///   Without it the view draws no control at all (invariant 1).
/// - Eligible: only a reflection the server confirmed (``ReflectionRowStatus/saved``)
///   that names its example and whose trimmed text is 20 to 2000 UTF-16 units
///   (`route.ts:60-65`, JS `.length`).
/// - Complete only on the route's `done` or its cached reply. A stream that
///   ends early, or an `error` event, leaves what arrived marked incomplete
///   with reviewed copy (never the server's message) and, when the failure is
///   retryable, a retry that sends a new request (invariant 3). An HTTP refusal
///   reads through `UserFacingError.mapping`: the daily slot's 429
///   `rate_limited` is ``UserFacingError/Category/dailyLimitReached``, a 403
///   `chapter_locked` / `book_not_started` is ``UserFacingError/Category/lockedContent``,
///   503 `ai_unavailable` is ``UserFacingError/Category/serviceUnavailable``.
/// - A request is not cancelled when the part disappears: the route claims the
///   example's daily slot before it streams, so abandoning the stream would
///   spend the reader's one attempt for nothing.
@Observable
@MainActor
public final class ReflectionFeedbackModel {

    public enum Phase: Equatable, Sendable {
        case idle
        /// Tokens are arriving; `partial` is what arrived so far. Not complete.
        case streaming(partial: String)
        /// The route's terminal answer (`done`, or the cached reply).
        case complete(text: String)
        /// No complete feedback: `partial` is what arrived (possibly nothing),
        /// `error` the reviewed reason.
        case incomplete(partial: String, error: UserFacingError)
    }

    /// The route's minimum (`route.ts:60`).
    public static let minimumLength = ReflectionsModel.minimumLength
    /// The route's maximum (`route.ts:63`).
    public static let maximumLength = 2000

    private static let log = Logger(subsystem: "com.chapterflow.ios", category: "ReflectionFeedback")

    public let bookId: String
    public let chapterN: Int
    @ObservationIgnored let repository: any ReflectionFeedbackRepository
    @ObservationIgnored let consent: AIProcessingConsent

    /// Each asked-about reflection's phase; absent is ``Phase/idle``.
    public private(set) var phases: [ReflectionFeedbackTarget: Phase] = [:]

    /// - Parameter consent: the durable AI-processing consent store; production
    ///   uses the standard suite, which Ask-the-Book writes.
    public init(
        repository: any ReflectionFeedbackRepository,
        bookId: String,
        chapterN: Int,
        consent: AIProcessingConsent = AIProcessingConsent()
    ) {
        self.repository = repository
        self.bookId = bookId
        self.chapterN = chapterN
        self.consent = consent
    }

    // MARK: - Gate

    /// Whether this account agreed to the AI-processing disclosure.
    public var isConsented: Bool {
        consent.isGranted(forAccount: repository.consentNamespace)
    }

    /// What `row` may ask feedback on, or `nil` when no control may be drawn
    /// for it: no consent, or a row the route would refuse.
    public func target(for row: ReflectionRow) -> ReflectionFeedbackTarget? {
        guard isConsented else { return nil }
        return Self.eligibleTarget(row)
    }

    /// `row`'s target when it is eligible, regardless of consent.
    static func eligibleTarget(_ row: ReflectionRow) -> ReflectionFeedbackTarget? {
        guard row.status == .saved,
              row.feedbackText == nil,
              let exampleId = row.exampleId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !exampleId.isEmpty else { return nil }
        let text = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (minimumLength...maximumLength).contains(text.utf16.count) else { return nil }
        return ReflectionFeedbackTarget(exampleId: exampleId, text: text)
    }

    public func phase(for target: ReflectionFeedbackTarget) -> Phase {
        phases[target] ?? .idle
    }

    /// Whether ``request(_:)`` would send a request for `target` now: with
    /// consent, never while one streams or after complete feedback, and after a
    /// failure only when it is retryable.
    public func canRequest(_ target: ReflectionFeedbackTarget) -> Bool {
        guard isConsented else { return false }
        switch phase(for: target) {
        case .idle: return true
        case .streaming, .complete: return false
        case .incomplete(_, let error): return error.recovery == .retry
        }
    }

    // MARK: - Request

    /// Sends one new feedback request for `target` and streams it into its
    /// phase. A retry is this same call: a new request, never a replay.
    /// Returns the task reading the answer, or `nil` when nothing was sent.
    @discardableResult
    public func request(_ target: ReflectionFeedbackTarget) -> Task<Void, Never>? {
        guard canRequest(target) else {
            if !isConsented {
                Self.log.error("ReflectionFeedbackModel: no AI-processing consent; nothing sent")
            }
            return nil
        }
        phases[target] = .streaming(partial: "")
        let stream = repository.streamFeedback(
            bookId: bookId,
            chapterN: chapterN,
            exampleId: target.exampleId,
            reflectionText: target.text
        )
        return Task { await self.read(stream, for: target) }
    }

    private func read(
        _ stream: AsyncThrowingStream<ReflectionFeedbackUpdate, any Error>,
        for target: ReflectionFeedbackTarget
    ) async {
        var partial = ""
        do {
            for try await update in stream {
                switch update {
                case .token(let text):
                    partial += text
                    phases[target] = .streaming(partial: partial)
                case .complete(let text):
                    phases[target] = .complete(text: text)
                    return
                }
            }
            // The repository throws when no complete feedback arrived; a clean
            // finish without it is still not complete.
            phases[target] = .incomplete(partial: partial, error: UserFacingError(category: .serviceUnavailable))
        } catch {
            guard let reviewed = UserFacingError.mapping(error) else {
                // Cancelled: nothing failed on the server's side that this
                // attempt knows of. What arrived is still not complete.
                phases[target] = partial.isEmpty
                    ? .idle
                    : .incomplete(partial: partial, error: UserFacingError(category: .serviceUnavailable))
                return
            }
            phases[target] = .incomplete(partial: partial, error: reviewed)
        }
    }

    #if DEBUG
    /// Previews only: shows `target` in `phase` without a request.
    func previewPhase(_ phase: Phase, for target: ReflectionFeedbackTarget) {
        phases[target] = phase
    }
    #endif
}
