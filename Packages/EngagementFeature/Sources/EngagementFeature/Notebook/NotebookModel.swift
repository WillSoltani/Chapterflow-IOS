import Foundation
import Observation
import CoreKit
import Models

// MARK: - LoadState

/// Async load state for a view model that fetches a list.
public enum NotebookLoadState {
    case loading
    case loaded
    case error(AppError)

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }
}

// MARK: - NotebookMutationNotice

/// What the app is allowed to say after a notebook write.
///
/// Each case maps to one designed treatment (DESIGN_LANGUAGE_SPEC §State
/// treatments). None of them is "saved" — a success banner is only ever shown by
/// clearing this value after the server confirms the write.
public enum NotebookMutationNotice: String, Equatable, Sendable, Identifiable, CaseIterable {
    /// The deployed API has no route that can apply this write. The text is kept
    /// on the device; retrying cannot help, so no retry is offered.
    case writeNotSupported
    /// Queued while offline; it will be sent when the connection returns.
    case queuedOffline
    /// The write was refused for a transient reason. It is retained and retryable.
    case writeFailed

    public var id: String { rawValue }

    /// `true` when a retry is a real affordance rather than a button that cannot work.
    public var isRetryable: Bool { self == .writeFailed }
}

// MARK: - NotebookModel

/// View model for the Notebook tab — aggregates all entries, drives search/filter,
/// and coordinates edit/delete with the repository.
@MainActor
@Observable
public final class NotebookModel {

    // MARK: Published state

    public private(set) var loadState: NotebookLoadState = .loading
    public private(set) var allEntries: [NotebookEntry] = [] {
        didSet { entriesRevision &+= 1 }
    }
    public private(set) var isBusy = false

    // MARK: Honest-write state
    //
    // These three are the whole truth about what the server has and has not
    // accepted, and every one of them is rendered. An entry in `unsyncedEntryIds`
    // is drawn with an explicit "Not saved" marker; `blockedMutationCount` raises
    // the stuck-writes banner; `mutationNotice` is the designed treatment for the
    // write that just failed.

    /// Entries whose latest edit or delete the server has not confirmed.
    public private(set) var unsyncedEntryIds: Set<String> = []
    /// This account's notebook writes the server has not taken: SyncEngine's
    /// notebook-family count (quarantined + failed rows — highlight creates,
    /// notes, Ask notes, captures, edits, deletes). `nil` is UNKNOWN (the
    /// journal or a legacy queue could not be read), never zero.
    public private(set) var blockedMutationCount: Int? = 0
    /// Failed or retry-ceilinged writes Try Again could still land. Try Again is
    /// offered only when this is > 0.
    public private(set) var retryableBlockedCount = 0
    /// The treatment to render for the most recent failed write, if any.
    public var mutationNotice: NotebookMutationNotice?

    /// `true` when the entry is showing text the server has never accepted.
    public func isUnsynced(_ entryId: String) -> Bool {
        unsyncedEntryIds.contains(entryId)
    }

    public var searchText: String = ""
    public var selectedTags: Set<String> = []
    public var selectedTypeFilter: NotebookEntryType? = nil

    // MARK: Filter memo (CR2-…-08)

    /// Bumped on every assignment to ``allEntries``: the memo's entries input.
    @ObservationIgnored private var entriesRevision = 0
    @ObservationIgnored private var filterMemo: (key: FilterKey, value: [NotebookEntry])?
    /// How many times the filter actually ran. Test seam for the memo.
    @ObservationIgnored private(set) var filterComputationCount = 0

    private struct FilterKey: Equatable {
        let revision: Int
        let search: String
        let tags: Set<String>
        let type: NotebookEntryType?
    }

    // MARK: What the screen is allowed to replace
    //
    // Notes already on screen are valid cached content, and a transient failure
    // does not erase valid cached content (AGENTS §15; the LIB-DETAIL honest-state
    // doctrine — unknown is not empty). So a populated notebook is never replaced
    // by skeletons while a refresh is in flight, and never replaced by a
    // full-screen failure when that refresh comes back 500: the failure is told
    // inline, above the notes it could not update. The three accessors below are
    // the whole rule, and `NotebookView` renders exactly them.

    /// `true` only for a first load with nothing cached behind it. This is the
    /// one state that may render skeletons.
    public var isInitialLoading: Bool {
        loadState.isLoading && allEntries.isEmpty
    }

    /// A load failure with nothing to fall back on, so the failure *is* the
    /// screen.
    public var blockingLoadError: AppError? {
        guard case .error(let error) = loadState, allEntries.isEmpty else { return nil }
        return error
    }

    /// A refresh that failed over entries that are still on screen. Rendered as
    /// an inline banner above the retained list; the list stays.
    public var refreshFailure: AppError? {
        guard case .error(let error) = loadState, !allEntries.isEmpty else { return nil }
        return error
    }

    // MARK: Derived

    /// Unique tags gathered from the current entry list, sorted alphabetically.
    public var availableTags: [String] {
        let tags = allEntries.flatMap { $0.effectiveTags }
        return Array(Set(tags)).sorted()
    }

    /// Entries filtered by search text, type, and selected tags, most recent
    /// first.
    ///
    /// Computed once per change of (`allEntries`, `searchText`, `selectedTags`,
    /// `selectedTypeFilter`), however many times a body pass reads it. Reading
    /// the four inputs here keeps the observation dependency on a memo hit.
    public var filteredEntries: [NotebookEntry] {
        let key = FilterKey(
            revision: entriesRevision, search: searchText, tags: selectedTags, type: selectedTypeFilter
        )
        _ = allEntries.count
        if let memo = filterMemo, memo.key == key { return memo.value }
        let value = Self.filter(allEntries, search: searchText, tags: selectedTags, type: selectedTypeFilter)
        filterComputationCount += 1
        filterMemo = (key, value)
        return value
    }

    private static func filter(
        _ entries: [NotebookEntry],
        search: String,
        tags: Set<String>,
        type: NotebookEntryType?
    ) -> [NotebookEntry] {
        var result = entries
        if let type {
            result = result.filter { $0.type == type }
        }
        if !tags.isEmpty {
            result = result.filter { !tags.isDisjoint(with: Set($0.effectiveTags)) }
        }
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        if !query.isEmpty {
            result = result.filter { entry in
                let inContent = entry.content?.lowercased().contains(query) ?? false
                let inQuote = entry.quote?.lowercased().contains(query) ?? false
                let inBook = entry.bookTitle?.lowercased().contains(query) ?? false
                let inChapter = entry.chapterTitle?.lowercased().contains(query) ?? false
                let inTags = entry.effectiveTags.contains { $0.lowercased().contains(query) }
                return inContent || inQuote || inBook || inChapter || inTags
            }
        }
        // Most recent first, on parsed dates ("09:00:00.500Z" is after
        // "09:00:00Z", which a string compare gets wrong); ties broken by id.
        return result
            .map { (entry: $0, date: Self.parsedDate($0.updatedAt)) }
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return (lhs.date ?? .distantPast) > (rhs.date ?? .distantPast) }
                return lhs.entry.entryId < rhs.entry.entryId
            }
            .map(\.entry)
    }

    static func parsedDate(_ iso: String) -> Date? {
        (try? Date(iso, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(iso, strategy: Date.ISO8601FormatStyle()))
    }

    // MARK: Dependencies

    private let repository: NotebookRepository
    private var loadTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    // MARK: Init

    public init(repository: NotebookRepository) {
        self.repository = repository
    }

    // MARK: - Load

    @discardableResult
    public func load() -> Task<Void, Never> {
        if let existing = loadTask { return existing }
        let task = Task { await _load() }
        loadTask = task
        return task
    }

    /// Re-fetch from the server. Single-flight: a second tap on the inline retry,
    /// or a pull while one is already running, joins the request in flight rather
    /// than starting a duplicate (AGENTS §14).
    public func refresh() async {
        if let existing = refreshTask {
            await existing.value
            return
        }
        let task = Task { await _load(forceRefresh: true) }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func _load(forceRefresh: Bool = false) async {
        // Skeletons replace whatever is on screen, so they are only shown when
        // there is nothing on screen to replace. A refresh over a populated
        // notebook leaves the notes exactly where they are (AGENTS §15).
        if allEntries.isEmpty, loadState.isLoading || forceRefresh {
            loadState = .loading
        }
        do {
            let entries = try await repository.fetchEntries(forceRefresh: forceRefresh)
            // The server's copy is authoritative for everything EXCEPT text the
            // reader has typed and the server has not accepted. Overlaying the
            // queued edit is what stops a refresh from silently replacing the
            // reader's words with the older server copy — paired with the
            // "Not saved" marker, so the overlay is never mistaken for a save.
            allEntries = await overlayQueuedEdits(onto: entries)
            loadState = .loaded
        } catch let err as AppError {
            loadState = .error(err)
            await restoreCachedEntriesIfBlank()
        } catch {
            loadState = .error(.server(code: "unknown", message: error.localizedDescription, requestId: nil))
            await restoreCachedEntriesIfBlank()
        }
        await refreshPendingState()
        loadTask = nil
    }

    // MARK: - Edit

    /// Save an edit, and say exactly what happened to it.
    ///
    /// On success the confirmed entry replaces the local one. On any failure the
    /// reader's own text stays on screen and the entry is marked unsaved — the
    /// text is already durable in the repository's outbox — and a designed notice
    /// is raised. The one thing never done here is nothing.
    public func saveEdit(entryId: String, content: String, tags: [String]) async {
        isBusy = true
        defer { isBusy = false }
        do {
            switch try await repository.editEntry(entryId: entryId, content: content, tags: tags) {
            case .confirmed(let updated):
                replaceEntry(entryId: entryId, with: updated)
                mutationNotice = nil
            case .queued:
                // Durable in the journal and owed; sent when there is a path.
                showUnsavedText(entryId: entryId, content: content, tags: tags)
                mutationNotice = .queuedOffline
            }
        } catch is NotebookMutationError {
            showUnsavedText(entryId: entryId, content: content, tags: tags)
            mutationNotice = .writeNotSupported
        } catch AppError.offline {
            showUnsavedText(entryId: entryId, content: content, tags: tags)
            mutationNotice = .queuedOffline
        } catch {
            showUnsavedText(entryId: entryId, content: content, tags: tags)
            mutationNotice = .writeFailed
        }
        await refreshPendingState()
    }

    // MARK: - Delete

    /// Delete an entry, and say exactly what happened to it.
    ///
    /// A confirmed or queued delete takes the row off screen; a queued one stays
    /// off it (the repository hides an entry while its delete is open, even when
    /// a refresh still lists it). A refused delete leaves the row exactly where
    /// it is with the failure shown; a transient failure keeps it hidden, because
    /// the delete is still owed and will be retried.
    public func deleteEntry(entryId: String) async {
        isBusy = true
        defer { isBusy = false }
        do {
            let outcome = try await repository.deleteEntry(entryId: entryId)
            allEntries.removeAll { $0.entryId == entryId }
            mutationNotice = outcome == .confirmed ? nil : .queuedOffline
        } catch is NotebookMutationError {
            mutationNotice = .writeNotSupported
        } catch {
            if await repository.hiddenEntryIds.contains(entryId) {
                allEntries.removeAll { $0.entryId == entryId }
            }
            if case AppError.offline = error {
                mutationNotice = .queuedOffline
            } else {
                mutationNotice = .writeFailed
            }
        }
        await refreshPendingState()
    }

    // MARK: - Drain

    /// Hands every journaled write to SyncEngine and reloads. The engine also
    /// drains on its own (reconnect, foreground, session start); this is only the
    /// screen asking for a pass now.
    public func drainPendingMutations() async {
        await repository.drainPendingMutations()
        await reloadAfterDrain()
    }

    /// Try Again: re-sends every failed or retry-ceilinged write a retry could
    /// land, through SyncEngine.
    public func retryBlockedMutations() async {
        isBusy = true
        defer { isBusy = false }
        await repository.retryBlockedMutations()
        await reloadAfterDrain()
    }

    public func dismissMutationNotice() {
        mutationNotice = nil
    }

    private func reloadAfterDrain() async {
        // Refresh the list whenever there is one to refresh. Entries retained
        // through a failed refresh are still on screen, so they are still worth
        // updating; a failed fetch here changes nothing, which is the point.
        if isShowingEntries, let entries = try? await repository.fetchEntries(forceRefresh: true) {
            allEntries = await overlayQueuedEdits(onto: entries)
        }
        await refreshPendingState()
    }

    /// The other half of "a transient failure does not erase the notebook": the
    /// first load after a relaunch has nothing in memory to retain, so a 500 would
    /// hand the reader a blank failure screen while the account's notes sit in the
    /// durable cache. Bring them back — with `loadState` left on `.error`, so they
    /// are drawn under the "couldn't refresh" banner and never presented as a
    /// fresh read (AGENTS §13, §15).
    private func restoreCachedEntriesIfBlank() async {
        guard allEntries.isEmpty else { return }
        guard let cached = await repository.cachedEntries(), !cached.isEmpty else { return }
        allEntries = await overlayQueuedEdits(onto: cached)
    }

    /// `true` when the list is the current screen — loaded, or retained through
    /// a failed refresh.
    private var isShowingEntries: Bool {
        if case .loaded = loadState { return true }
        return !allEntries.isEmpty
    }

    // MARK: - Honest-state plumbing

    /// Publishes the journal's state. The count is published only when the
    /// session it was measured against is still the live one; a measurement of
    /// a session that is over is published nowhere.
    private func refreshPendingState() async {
        unsyncedEntryIds = await repository.unsyncedEntryIds
        guard let measured = await repository.unsavedWrites() else { return }
        blockedMutationCount = measured.unsaved
        retryableBlockedCount = measured.retryable
    }

    /// Replace each entry's content with the text still queued for it, so what the
    /// reader sees is what the reader wrote — including after a relaunch.
    private func overlayQueuedEdits(onto entries: [NotebookEntry]) async -> [NotebookEntry] {
        let queued = await repository.queuedEditContents
        guard !queued.isEmpty else { return entries }
        return entries.map { entry in
            guard let text = queued[entry.entryId] else { return entry }
            return entry.replacingContent(text)
        }
    }

    private func replaceEntry(entryId: String, with entry: NotebookEntry) {
        guard let idx = allEntries.firstIndex(where: { $0.entryId == entryId }) else { return }
        allEntries[idx] = entry
    }

    private func showUnsavedText(entryId: String, content: String, tags: [String]) {
        guard let idx = allEntries.firstIndex(where: { $0.entryId == entryId }) else { return }
        allEntries[idx] = allEntries[idx].replacingContent(content, tags: tags)
    }

    // MARK: - Filter helpers

    public func toggleTag(_ tag: String) {
        if selectedTags.contains(tag) {
            selectedTags.remove(tag)
        } else {
            selectedTags.insert(tag)
        }
    }

    public func clearFilters() {
        searchText = ""
        selectedTags = []
        selectedTypeFilter = nil
    }

    public var hasActiveFilters: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
        || !selectedTags.isEmpty
        || selectedTypeFilter != nil
    }

    // MARK: - Preview seeding (internal — same module only)

    func seedForPreview(
        entries: [NotebookEntry],
        state: NotebookLoadState,
        unsyncedEntryIds: Set<String> = [],
        blockedMutationCount: Int = 0,
        retryableBlockedCount: Int = 0,
        notice: NotebookMutationNotice? = nil
    ) {
        allEntries = entries
        loadState = state
        self.unsyncedEntryIds = unsyncedEntryIds
        self.blockedMutationCount = blockedMutationCount
        self.retryableBlockedCount = retryableBlockedCount
        mutationNotice = notice
    }
}
