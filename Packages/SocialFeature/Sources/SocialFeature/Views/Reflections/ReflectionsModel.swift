import Foundation
import Observation
import CoreKit
import Models

// MARK: - What a row may claim

/// What the app knows about one reflection, and nothing more (CL-114,
/// invariants 6 and 7).
public enum ReflectionRowStatus: Equatable, Sendable {
    /// The server holds this text: a history read returned it, or a save
    /// answer carried the stored item.
    case saved
    /// The server answered 2xx without the stored item (the deployed server
    /// until W8), and no history read has returned the text yet.
    case sentUnconfirmed
    /// Not confirmed to have reached the server. Retried on a later load.
    case notSavedYet
    /// Will not be sent: the server refused it (`reason` is its message), or it
    /// was queued before reflections named their example (`reason` says so).
    case notSaved(reason: String)
}

/// One reflection as the part lists it.
public struct ReflectionRow: Identifiable, Equatable, Sendable {
    public let id: String
    /// The example it answers; `nil` only for an item queued before
    /// reflections named their example.
    public let exampleId: String?
    public let text: String
    public let date: Date
    public let status: ReflectionRowStatus
    /// Cached AI feedback, only ever from a history item that carries one
    /// (invariant 4). A local item never shows feedback.
    public let feedbackText: String?

    /// A reflection the server listed.
    init(server reflection: ChapterReflection) {
        id = "server-\(reflection.reflectionId)"
        exampleId = reflection.exampleId
        text = reflection.text
        date = reflection.lastWritten
        status = .saved
        feedbackText = reflection.feedbackText
    }

    /// A reflection only this device holds.
    init(local item: PendingReflectionItem) {
        id = "local-\(item.localId)"
        exampleId = item.exampleId
        text = item.text
        date = item.createdAt
        feedbackText = nil
        switch item.syncState {
        case .pending:
            status = item.exampleId == nil ? .notSaved(reason: ReflectionsCopy.notLinked) : .notSavedYet
        case .sent, .synced:
            // `.synced` is a base-format state no history read has confirmed.
            status = .sentUnconfirmed
        case .rejected:
            status = .notSaved(reason: item.rejection?.message ?? ReflectionsCopy.refused)
        }
    }
}

/// An example of the loaded chapter that a reflection can be written for: one
/// that carries an `exampleId` (invariant 5).
public struct ReflectableExample: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String?
    public let scenario: String
}

/// The part's fixed copy, in one place so tests read what the screen says.
enum ReflectionsCopy {
    static let historyFailed = String(localized: "Couldn't load your reflections")
    static let tooShort = String(localized: "Write at least 20 characters so your reflection can be saved.")
    static let notLinked = String(
        localized: "This reflection isn't linked to an example, so it can't be sent. Your text is kept here."
    )
    static let refused = String(localized: "The server didn't accept this reflection.")

    static func award(_ amount: Int) -> String {
        String(localized: "+\(amount) Insight Points")
    }
}

// MARK: - ReflectionsModel

/// The chapter reflections part's model, for one `(bookId, chapterN)` and the
/// examples it was given (CL-114).
///
/// - A reflection is written for one example that carries an `exampleId`, and
///   every save names it. Text shorter than ``minimumLength`` (trimmed, counted
///   as the server counts it) is refused here, with the reason, and never sent.
/// - A save reads saved only when the server confirmed the text; a 2xx without
///   the stored item reads "sent, not yet confirmed" until a history read
///   returns it; a final refusal shows its reason and keeps the draft; anything
///   else reads "not saved yet".
/// - A history read that fails is a failure with a retry, never an empty list.
/// - Drafts live in this model only, so they end with it, and with the session
///   scope whose repository it was built from.
@Observable
@MainActor
public final class ReflectionsModel {

    public enum HistoryPhase: Equatable, Sendable {
        case idle
        case loading
        case loaded
        /// The history could not be read: unknown, never empty.
        case failed
    }

    /// The route's minimum (`REFLECTION_MIN_LENGTH`, `reflectionText.trim().length`,
    /// UTF-16 units).
    public static let minimumLength = 20

    // MARK: - Config

    public let bookId: String
    public let chapterN: Int
    /// The loaded chapter's examples, as given.
    public let examples: [ResolvedExample]
    /// The account's repository, the session scope's.
    let repository: any SocialRepository

    // MARK: - State

    public private(set) var historyPhase: HistoryPhase = .idle
    /// What the server confirmed holding: the last history read, plus any save
    /// answer that carried the stored item.
    public private(set) var serverReflections: [ChapterReflection] = []
    /// What only this device holds: pending, sent-unconfirmed and refused items.
    public private(set) var localItems: [PendingReflectionItem] = []

    /// The example the composer is open for, always one of ``composableExamples``.
    public private(set) var composingExampleId: String?
    /// Unsent drafts, per example.
    private var drafts: [String: String] = [:]
    public private(set) var isSubmitting = false
    /// Why the form refused the draft before sending.
    public private(set) var formIssue: String?
    /// Why the server refused the last save, or why it could not be attempted.
    public private(set) var submitError: String?
    /// The Insight Points the last save reported (`awarded`, `amount`), as sent.
    public private(set) var lastAward: ReflectionAward?

    // MARK: - Init

    public init(
        repository: any SocialRepository,
        bookId: String,
        chapterN: Int,
        examples: [ResolvedExample] = []
    ) {
        self.repository = repository
        self.bookId = bookId
        self.chapterN = chapterN
        self.examples = examples
    }

    // MARK: - Examples

    /// The given examples a reflection can be written for: those with a
    /// non-empty `exampleId`, each id once.
    public var composableExamples: [ReflectableExample] {
        var seen: Set<String> = []
        return examples.compactMap { example in
            guard let id = example.exampleId,
                  !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(id).inserted else { return nil }
            return ReflectableExample(id: id, title: example.title, scenario: example.scenario)
        }
    }

    // MARK: - Rows

    /// The rows for one example: what the server holds, then anything newer
    /// only this device holds.
    public func rows(for exampleId: String) -> [ReflectionRow] {
        allRows.filter { $0.exampleId == exampleId }
    }

    /// Rows for no example of this chapter (an item queued before reflections
    /// named their example, or one for an example the chapter no longer lists),
    /// so nothing the reader wrote is dropped from view.
    public var otherRows: [ReflectionRow] {
        let listed = Set(composableExamples.map(\.id))
        return allRows.filter { row in row.exampleId.map { !listed.contains($0) } ?? true }
    }

    private var allRows: [ReflectionRow] {
        serverReflections.map(ReflectionRow.init(server:))
            + localItems.sorted { $0.createdAt > $1.createdAt }.map(ReflectionRow.init(local:))
    }

    /// The Insight Points line, only from what the last save answer said.
    public var awardNote: String? {
        guard let lastAward, lastAward.awarded, lastAward.amount > 0 else { return nil }
        return ReflectionsCopy.award(lastAward.amount)
    }

    // MARK: - Load

    /// Retries this chapter's queued items once, then reads the history.
    public func load() async {
        guard historyPhase != .loading else { return }
        historyPhase = .loading
        do {
            _ = try await repository.syncPendingReflections(bookId: bookId, chapterN: chapterN)
        } catch where error.isCancellation {
            historyPhase = .idle
            return
        } catch {
            // A retry that could not run leaves the items queued; the history
            // read below says what is known.
        }
        await readHistory()
    }

    /// Reads the history and this device's items. A failed read keeps what
    /// was confirmed before and says the history could not be loaded.
    private func readHistory() async {
        do {
            serverReflections = try await repository.getReflections(bookId: bookId, chapterN: chapterN)
            historyPhase = .loaded
        } catch where error.isCancellation {
            if historyPhase == .loading { historyPhase = .idle }
            return
        } catch {
            historyPhase = .failed
        }
        localItems = await repository.getPendingReflections(bookId: bookId, chapterN: chapterN)
    }

    // MARK: - Compose

    /// The draft for the open composer.
    public var draftText: String {
        get { composingExampleId.flatMap { drafts[$0] } ?? "" }
        set {
            guard let composingExampleId else { return }
            drafts[composingExampleId] = newValue
        }
    }

    /// Opens the composer for `exampleId`, only if it is one of
    /// ``composableExamples``. Returns whether it opened.
    @discardableResult
    public func startComposing(exampleId: String) -> Bool {
        guard composableExamples.contains(where: { $0.id == exampleId }) else { return false }
        if composingExampleId != exampleId {
            formIssue = nil
            submitError = nil
        }
        composingExampleId = exampleId
        return true
    }

    /// Closes the composer. Its draft is kept for this model's lifetime.
    public func stopComposing() {
        composingExampleId = nil
        formIssue = nil
        submitError = nil
    }

    /// Saves the open draft for its example, and shows what the server
    /// established.
    public func submitReflection() async {
        guard !isSubmitting,
              let exampleId = composingExampleId,
              composableExamples.contains(where: { $0.id == exampleId }) else { return }
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        submitError = nil
        guard text.utf16.count >= Self.minimumLength else {
            formIssue = ReflectionsCopy.tooShort
            return
        }
        formIssue = nil
        isSubmitting = true
        defer { isSubmitting = false }

        let outcome: ReflectionSaveOutcome
        do {
            outcome = try await repository.postReflection(
                bookId: bookId,
                chapterN: chapterN,
                exampleId: exampleId,
                text: text
            )
        } catch where error.isCancellation {
            return
        } catch {
            // Not attempted (the account scope closed): the draft stays.
            submitError = (error as? AppError)?.errorDescription ?? error.localizedDescription
            return
        }

        switch outcome {
        case .rejected(let rejection):
            // Final: the reason is shown, the draft stays, nothing is queued.
            submitError = rejection.message
        case .saved(let stored, let award):
            finishDraft(for: exampleId, award: award)
            serverReflections.removeAll { $0.exampleId == stored.exampleId }
            serverReflections.append(stored)
            localItems = await repository.getPendingReflections(bookId: bookId, chapterN: chapterN)
        case .sentUnconfirmed(_, let award):
            finishDraft(for: exampleId, award: award)
            // Saved only once a history read returns the text.
            await readHistory()
        case .pending:
            finishDraft(for: exampleId, award: nil)
            localItems = await repository.getPendingReflections(bookId: bookId, chapterN: chapterN)
        }
    }

    private func finishDraft(for exampleId: String, award: ReflectionAward?) {
        drafts[exampleId] = nil
        composingExampleId = nil
        lastAward = award
    }
}
