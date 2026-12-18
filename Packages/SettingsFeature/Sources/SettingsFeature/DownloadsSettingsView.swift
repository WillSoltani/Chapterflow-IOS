import SwiftUI
import AuthKit
import DesignSystem
import CoreKit
import Persistence

/// The full "Downloads" settings screen.
///
/// Shows downloaded books with per-book sizes, allows deletion, displays total
/// usage vs. the configured cap, and provides the Wi-Fi-only toggle.
///
/// Every figure on it is a measurement (CL-024, CL-089): the list and the total
/// come from one inventory read, a delete is followed by a fresh read rather
/// than by editing the list, and an inventory that could not be read is said
/// to be unreadable instead of being drawn as "no downloads, 0 bytes".
public struct DownloadsSettingsView: View {

    @State private var model: DownloadsSettingsModel
    /// Where VoiceOver goes once a delete-all or a limit change has an outcome.
    @AccessibilityFocusState private var outcomeFocused: Bool

    public init(
        downloadInfo: (any DownloadInfoProviding)?,
        preferences: AppPreferences,
        accountContext: AccountContext
    ) {
        _model = State(initialValue: DownloadsSettingsModel(
            downloadInfo: downloadInfo,
            preferences: preferences,
            accountContext: accountContext
        ))
    }

    public var body: some View {
        Form {
            preferencesSection
            if let outcome = model.outcome {
                outcomeSection(outcome)
            }
            storageSection
            if model.inventory.isMeasured {
                booksSection
            }
        }
        .navigationTitle("Downloads")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .task { await model.load() }
        .onChange(of: model.outcome) { _, outcome in
            if outcome != nil { outcomeFocused = true }
        }
        .confirmationDialog(
            "Delete all downloads?",
            isPresented: $model.isConfirmingDeleteAll,
            titleVisibility: .visible,
            presenting: model.pendingDeleteAll
        ) { request in
            Button("Delete ^[\(request.bookCount) Book](inflect: true)", role: .destructive) {
                Task { await model.confirmDeleteAll(request) }
            }
            Button("Cancel", role: .cancel) {
                model.cancelDeleteAll()
            }
        } message: { request in
            Text("This removes ^[\(request.bookCount) downloaded book](inflect: true), \(request.formattedSize), from this device. You can download them again later.")
        }
    }

    // MARK: - Preferences

    private var preferencesSection: some View {
        Section {
            Toggle(isOn: $model.downloadOverWifiOnly) {
                Label("Download over Wi-Fi only", systemImage: "wifi")
                    .foregroundStyle(Color.cfLabel)
            }
            .tint(Color.cfAccent)
            .accessibilityLabel("Download over Wi-Fi only")

            Picker("Storage limit", selection: $model.storageLimitGB) {
                Text("1 GB").tag(1.0)
                Text("3 GB").tag(3.0)
                Text("5 GB").tag(5.0)
                Text("10 GB").tag(10.0)
                Text("Unlimited").tag(0.0)
            }
        } header: {
            Text("Preferences")
        }
    }

    // MARK: - Outcome of the last delete-all or limit change

    private func outcomeSection(_ outcome: DownloadsSettingsOutcome) -> some View {
        Section {
            outcomeText(outcome)
                .font(.cf(.subhead))
                .foregroundStyle(outcome.isProblem ? Color.red : Color.cfLabel)
                .accessibilityFocused($outcomeFocused)
        }
    }

    private func outcomeText(_ outcome: DownloadsSettingsOutcome) -> Text {
        switch outcome {
        case .deletedAll(let bookCount, let freedBytes):
            let freed = ByteCountFormatter.string(fromByteCount: freedBytes, countStyle: .file)
            return Text("Deleted ^[\(bookCount) book](inflect: true) and freed \(freed).")
        case .deleteAllIncomplete(let remaining):
            return Text("^[\(remaining) book](inflect: true) couldn't be deleted. Try again.")
        case .deleteUnconfirmed:
            return Text("Couldn't confirm what was deleted, because your downloads couldn't be read. Try again.")
        case .limitEvicted(let titles):
            return Text("To fit the new limit, this removed \(titles.formatted(.list(type: .and))).")
        case .limitUnmeasured:
            return Text("Couldn't check your downloads against the new limit yet. It's checked again the next time you open ChapterFlow.")
        }
    }

    // MARK: - Storage usage

    private var storageSection: some View {
        Section {
            switch model.inventory {
            case .unread:
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            case .unavailable:
                DownloadsUnreadableRow(isRetrying: model.isLoading) {
                    Task { await model.load() }
                }
            case .measured(let rows):
                usageRow(totalBytes: DownloadsInventory.totalBytes(of: rows))
            }
        } header: {
            Text("Storage")
        }
    }

    private func usageRow(totalBytes: Int64) -> some View {
        let used = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        let fraction = model.usageFraction(of: totalBytes)
        return VStack(alignment: .leading, spacing: .cfSpacing8) {
            HStack {
                Text("Used")
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Text(used)
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
                if model.storageLimitGB > 0 {
                    Text("/ \(model.formattedLimitBytes)")
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfTertiaryLabel)
                }
            }
            if let fraction, fraction > 0 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: .cfRadius4)
                            .fill(Color.cfSecondaryFill)
                            .frame(height: 6)
                        RoundedRectangle(cornerRadius: .cfRadius4)
                            .fill(fraction > 0.9 ? Color.orange : Color.cfAccent)
                            .frame(width: geo.size.width * CGFloat(min(fraction, 1)), height: 6)
                    }
                }
                .frame(height: 6)
                .accessibilityHidden(true)
            }
        }
        .padding(.vertical, .cfSpacing4)
    }

    // MARK: - Downloaded books

    @ViewBuilder
    private var booksSection: some View {
        Section {
            if model.books.isEmpty {
                Text("No downloaded books")
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .font(.cfSubheadline)
                    .accessibilityLabel("No downloaded books stored on device")
            } else {
                ForEach(model.books) { book in
                    bookRow(book)
                }

                if model.books.count > 1 {
                    Button(role: .destructive) {
                        model.requestDeleteAll()
                    } label: {
                        Label("Delete All Downloads", systemImage: "trash")
                    }
                    .accessibilityLabel("Delete all downloaded books")
                }
            }
        } header: {
            Text("Books on Device")
        } footer: {
            if let total = model.totalBytes, !model.books.isEmpty {
                Text("Total: \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
            }
        }
    }

    /// One row of storage the user can act on.
    ///
    /// A partial download is listed alongside finished ones: its bytes are
    /// counted in the total above, so it needs a control that reclaims them —
    /// and a plain statement that it cannot be read offline yet. A delete that
    /// threw keeps the row, and says so under it.
    private func bookRow(_ book: DownloadedBookInfo) -> some View {
        let deleteFailed = model.failedDeletes.contains(book.bookId)
        return HStack {
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text(book.title)
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfLabel)
                Text(book.isComplete
                     ? book.formattedSize
                     : "\(book.formattedSize) — partial, not available offline")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfSecondaryLabel)
                if let covered = book.coveredChapterCount {
                    Text("First ^[\(covered) chapter](inflect: true) on this device")
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
                if book.includesNarration == false {
                    Text("Text only, no narration")
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
                if deleteFailed {
                    Text("Couldn't delete this book. Try again.")
                        .font(.cf(.caption))
                        .foregroundStyle(Color.red)
                }
            }
            Spacer()
            Button {
                Task { await model.deleteBook(book) }
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(Color.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete \(book.title)")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            book.isComplete
                ? "\(book.title), \(book.formattedSize)"
                : "\(book.title), \(book.formattedSize), partial download, not available offline"
        )
        .accessibilityValue(deleteFailed ? Text("Couldn't delete this book. Try again.") : Text(verbatim: ""))
    }
}

// MARK: - Unreadable inventory

/// "Couldn't read your downloads", with a retry (CL-089).
///
/// Both storage screens show this in place of a list or a byte figure when the
/// inventory could not be read: unknown is not empty, so neither "No downloaded
/// books" nor "0 bytes" may stand in for it.
struct DownloadsUnreadableRow: View {
    let isRetrying: Bool
    let retry: () -> Void

    var body: some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Color.orange)
                .accessibilityHidden(true)
            Text("Couldn't read your downloads")
                .font(.cf(.subhead))
                .foregroundStyle(Color.cfLabel)
            Spacer()
            if isRetrying {
                ProgressView()
            } else {
                Button("Try Again", action: retry)
                    .font(.cf(.subhead))
            }
        }
    }
}

// MARK: - Inventory

/// One read of the downloads a storage screen shows (CL-089).
public enum DownloadsInventory: Sendable, Equatable {
    /// Not read yet.
    case unread
    /// The read failed, or there is nothing to read from. Never "empty".
    case unavailable
    /// The rows one inventory pass returned; their sum is the total (P-3).
    case measured([DownloadedBookInfo])

    init(_ reading: DownloadInventoryReading) {
        switch reading {
        case .measured(let rows): self = .measured(rows)
        case .unavailable: self = .unavailable
        }
    }

    var isMeasured: Bool { rows != nil }

    /// The measured rows, or `nil` when nothing was measured.
    public var rows: [DownloadedBookInfo]? {
        if case .measured(let rows) = self { return rows }
        return nil
    }

    /// The measured total, or `nil` when nothing was measured.
    public var totalBytes: Int64? {
        rows.map(Self.totalBytes(of:))
    }

    static func totalBytes(of rows: [DownloadedBookInfo]) -> Int64 {
        rows.reduce(Int64(0)) { $0 + $1.totalBytes }
    }
}

/// What the screen says after a delete-all or a limit change. Success is
/// claimed only once a fresh read confirms it.
enum DownloadsSettingsOutcome: Equatable {
    /// A fresh read found nothing left.
    case deletedAll(bookCount: Int, freedBytes: Int64)
    /// A fresh read still lists this many books.
    case deleteAllIncomplete(remaining: Int)
    /// The delete ran, but the fresh read failed, so nothing is confirmed.
    case deleteUnconfirmed
    /// Lowering the limit removed these books, oldest-completed first.
    case limitEvicted([String])
    /// The limit could not be checked against the inventory.
    case limitUnmeasured

    var isProblem: Bool {
        switch self {
        case .deletedAll, .limitEvicted: return false
        case .deleteAllIncomplete, .deleteUnconfirmed, .limitUnmeasured: return true
        }
    }
}

/// What "Delete All" would remove, measured when it was requested.
struct DeleteAllRequest: Equatable {
    let bookCount: Int
    let totalBytes: Int64

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

// MARK: - Model

@Observable
@MainActor
final class DownloadsSettingsModel {

    private let downloadInfo: (any DownloadInfoProviding)?
    private let preferences: AppPreferences
    private let accountContext: AccountContext

    private(set) var inventory: DownloadsInventory = .unread
    private(set) var isLoading = false
    /// Books whose last delete threw. Their rows stay, with an error under them.
    private(set) var failedDeletes: Set<String> = []
    /// "Delete All" awaiting the user's answer. Nothing is deleted before it.
    private(set) var pendingDeleteAll: DeleteAllRequest?
    /// The outcome of the last delete-all or limit change.
    private(set) var outcome: DownloadsSettingsOutcome?
    /// The enforcement the last limit change started, so a caller can await it.
    @ObservationIgnored private(set) var limitChange: Task<Void, Never>?

    /// The measured rows, by title; empty when nothing was measured.
    var books: [DownloadedBookInfo] {
        (inventory.rows ?? []).sorted { $0.title < $1.title }
    }

    /// The measured total, or `nil` when the inventory was not measured.
    var totalBytes: Int64? { inventory.totalBytes }

    var isConfirmingDeleteAll: Bool {
        get { pendingDeleteAll != nil }
        set { if !newValue { pendingDeleteAll = nil } }
    }

    var downloadOverWifiOnly: Bool {
        get { preferences.downloadOverWifiOnly }
        set { preferences.downloadOverWifiOnly = newValue }
    }

    /// Changing the limit enforces it at once and re-reads the inventory
    /// (CL-087); the outcome names what that removed (CL-088).
    var storageLimitGB: Double {
        get { preferences.downloadStorageLimitGB }
        set {
            guard newValue != preferences.downloadStorageLimitGB else { return }
            preferences.downloadStorageLimitGB = newValue
            let previous = limitChange
            limitChange = Task { [weak self] in
                await previous?.value
                await self?.enforceStorageLimit()
            }
        }
    }

    var formattedLimitBytes: String {
        ByteCountFormatter.string(
            fromByteCount: Int64(storageLimitGB * 1_073_741_824),
            countStyle: .file
        )
    }

    /// The share of the limit `totalBytes` uses, or `nil` with no limit set.
    func usageFraction(of totalBytes: Int64) -> Double? {
        guard storageLimitGB > 0 else { return nil }
        return Double(totalBytes) / (storageLimitGB * 1_073_741_824)
    }

    init(
        downloadInfo: (any DownloadInfoProviding)?,
        preferences: AppPreferences,
        accountContext: AccountContext
    ) {
        self.downloadInfo = downloadInfo
        self.preferences = preferences
        self.accountContext = accountContext
    }

    /// Reads the inventory: ONE inventory pass (budget P-3).
    ///
    /// Each pass re-derives every record from disk — measured at ~40 ms for 12
    /// books × 30 segments — and the total is exactly the sum of the rows,
    /// because a record is left out of the list only when it owns no bytes.
    /// Every book holding bytes is listed, not just the finished ones: a byte
    /// with no row is a byte the user is told about but can never reclaim
    /// (WP-PERF-01).
    func load() async {
        isLoading = true
        defer { isLoading = false }
        await reread()
    }

    /// Deletes one book, then re-reads. A delete that throws keeps its row and
    /// marks it failed; nothing leaves the list except by a fresh read.
    func deleteBook(_ book: DownloadedBookInfo) async {
        guard let info = downloadInfo else { return }
        do {
            try await info.deleteBookDownload(bookId: book.bookId, userId: accountContext.accountID)
            failedDeletes.remove(book.bookId)
        } catch {
            failedDeletes.insert(book.bookId)
        }
        await reread()
    }

    /// Asks before deleting everything, naming the measured count and size.
    func requestDeleteAll() {
        guard case .measured(let rows) = inventory, !rows.isEmpty else { return }
        pendingDeleteAll = DeleteAllRequest(
            bookCount: rows.count,
            totalBytes: DownloadsInventory.totalBytes(of: rows)
        )
    }

    func cancelDeleteAll() {
        pendingDeleteAll = nil
    }

    /// Runs the delete the user confirmed, then says what a fresh read shows.
    func confirmDeleteAll(_ request: DeleteAllRequest) async {
        pendingDeleteAll = nil
        outcome = nil
        guard let info = downloadInfo else { return }
        var threw = false
        do {
            try await info.deleteAllBookDownloads(userId: accountContext.accountID)
        } catch {
            threw = true
        }
        await reread()
        switch inventory {
        case .measured(let rows) where rows.isEmpty:
            outcome = .deletedAll(bookCount: request.bookCount, freedBytes: request.totalBytes)
        case .measured(let rows):
            if threw { failedDeletes.formUnion(rows.map(\.bookId)) }
            outcome = .deleteAllIncomplete(remaining: rows.count)
        case .unread, .unavailable:
            outcome = .deleteUnconfirmed
        }
    }

    /// Enforces the limit now and re-reads, naming what was removed.
    func enforceStorageLimit() async {
        guard let info = downloadInfo else { return }
        outcome = nil
        switch await info.storageLimitDidChange(userId: accountContext.accountID) {
        case .evicted(let removed):
            outcome = .limitEvicted(removed.map(\.title))
        case .unmeasured:
            outcome = .limitUnmeasured
        case .withinLimit:
            break
        }
        await reread()
    }

    /// The only place the list and the total are set: from a measurement.
    private func reread() async {
        guard let info = downloadInfo else {
            inventory = .unavailable
            return
        }
        inventory = DownloadsInventory(await info.readStoredDownloads(userId: accountContext.accountID))
        if let rows = inventory.rows {
            failedDeletes.formIntersection(rows.map(\.bookId))
        }
    }
}

// MARK: - Previews

#if DEBUG

#Preview("Downloads Settings") {
    NavigationStack {
        DownloadsSettingsView(
            downloadInfo: nil,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "preview.downloads")!),
            accountContext: makeSettingsPreviewAccountContext()
        )
    }
}

#Preview("Downloads Settings — Dark") {
    NavigationStack {
        DownloadsSettingsView(
            downloadInfo: nil,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "preview.downloads.dark")!),
            accountContext: makeSettingsPreviewAccountContext()
        )
    }
    .preferredColorScheme(.dark)
}

#endif
