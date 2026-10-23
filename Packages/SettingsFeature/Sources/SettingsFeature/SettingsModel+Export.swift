import Foundation
import os
import UniformTypeIdentifiers
import CoreKit

// MARK: - Data export (CR2-…-12)
//
// `GET /book/me/export` returns the account's data as pretty JSON with
// `Content-Disposition: attachment; filename="chapterflow-export-YYYY-MM-DD.json"`
// (backend `me/export/route.ts:278-287`). The bytes are written to a file exactly
// as received — never decoded or re-encoded — and the file, not the bytes, is
// shared, so the receiving app gets a named `.json` document.
//
// The export is the account's personal data. It is written with complete file
// protection under this account's own directory, never to a shared temporary
// path, and removed when the share sheet closes. If that never happens, it goes
// when this account's session scope ends (the model that wrote it is released,
// `SettingsModel.deinit`), and a file the process did not live to remove goes
// at the next launch, whichever account (or none) is signed in then
// (`SettingsExportLaunchSweep`, started once from the ready root). Neither its
// bytes nor its path is logged.

/// An export written to disk and ready to share.
public struct SettingsExportFile: Identifiable, Equatable, Sendable {
    /// The file's location inside this account's export directory.
    public let url: URL

    public var id: URL { url }

    /// `chapterflow-export-<YYYY-MM-DD>.json`.
    public var filename: String { url.lastPathComponent }

    /// What the file is shared as.
    public var contentType: UTType { .json }
}

/// Why an export could not be shared. Each case says what actually happened.
public enum SettingsExportFailure: Equatable, Sendable {
    /// 401: the export needs a recent sign-in (`reauth_required`) or a session.
    case signInAgain
    /// 429 `rate_limited`: the route's daily export allowance is used up.
    case dailyLimitReached
    /// The device has no connection.
    case offline
    /// Anything else, `AppError` or not. Never labelled offline.
    case couldNotPrepare

    /// Maps a failure honestly. Every unlisted error — including any `AppError`
    /// case added later — falls to ``couldNotPrepare``.
    public init(_ error: any Error) {
        if let urlError = error as? URLError {
            // `sendData` keeps the transport's own error (`preserveURLError`),
            // so a device with no connection arrives here, not as `.offline`.
            self = Self.connectivityCodes.contains(urlError.code) ? .offline : .couldNotPrepare
            return
        }
        guard let appError = error as? AppError else {
            self = .couldNotPrepare
            return
        }
        switch appError {
        case .reauthRequired, .unauthenticated:
            self = .signInAgain
        case let .rateLimited(_, envelope, scope):
            // The export route's only 429 is its daily allowance
            // (`me/export/route.ts:110-117`, code `rate_limited`).
            self = (envelope?.code == "rate_limited" || scope == .daily) ? .dailyLimitReached : .couldNotPrepare
        case .offline:
            self = .offline
        default:
            self = .couldNotPrepare
        }
    }

    /// What the Data section says.
    public var message: String {
        switch self {
        case .signInAgain:
            return String(localized: "For your security, sign in again to export your data.")
        case .dailyLimitReached:
            return String(localized: "You've reached the daily limit for data exports. Try again tomorrow.")
        case .offline:
            return String(localized: "You're offline. Connect to the internet to export your data.")
        case .couldNotPrepare:
            return String(localized: "Your data export couldn't be prepared. Try again later.")
        }
    }

    private static let connectivityCodes: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff
    ]
}

// MARK: - Export files

/// Where an export file lives, what it is called, and how it is written.
enum SettingsExportStore {

    /// Complete protection: the file is unreadable while the device is locked.
    static let protectedWritingOptions: Data.WritingOptions = [.atomic, .completeFileProtection]

    /// What an export is written with. Data protection exists on iOS; a macOS
    /// host (the package test lane) refuses the option, so it writes atomically.
    static var writingOptions: Data.WritingOptions {
        #if os(iOS)
        return protectedWritingOptions
        #else
        return [.atomic]
        #endif
    }

    static let directoryName = "Export"
    static let filenamePrefix = "chapterflow-export-"

    /// `Application Support/com.chapterflow/accounts`, the root every
    /// account-owned store lives under (`DefaultAccountPersistenceLoader`).
    static func productionAccountsRoot() -> URL? {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) else { return nil }
        return support
            .appending(path: "com.chapterflow", directoryHint: .isDirectory)
            .appending(path: "accounts", directoryHint: .isDirectory)
    }

    /// The route's own name for the day: `chapterflow-export-<UTC YYYY-MM-DD>.json`
    /// (`new Date().toISOString().slice(0, 10)`, `me/export/route.ts:278-279`).
    static func filename(on date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? calendar.timeZone
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        let stamp = String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
        return "\(filenamePrefix)\(stamp).json"
    }

    /// This account's export directory, or `nil` when the namespace is not a
    /// plain path component.
    static func directory(accountsRoot: URL, namespace: String) -> URL? {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard !namespace.isEmpty, namespace.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return accountsRoot
            .appending(path: namespace, directoryHint: .isDirectory)
            .appending(path: directoryName, directoryHint: .isDirectory)
    }

    /// Writes `data` unchanged to this account's export file and returns its URL.
    static func write(_ data: Data, accountsRoot: URL?, namespace: String, now: Date) throws -> URL {
        guard let root = accountsRoot ?? productionAccountsRoot(),
              var directory = directory(accountsRoot: root, namespace: namespace) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        let url = directory.appending(path: filename(on: now), directoryHint: .notDirectory)
        try data.write(to: url, options: writingOptions)
        return url
    }

    /// Removes one export file. A failure leaves it for the next launch's sweep.
    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes the export files any account left behind: every
    /// `<root>/<namespace>/Export/chapterflow-export-*.json` last written before
    /// `cutoff`. A file this launch wrote (on or after `cutoff`) is kept, so the
    /// sweep never pulls a file out from under an open share sheet. A file whose
    /// date cannot be read is of unknown age and is removed: it is personal data
    /// nobody is known to be sharing. Touches nothing else, and does file I/O
    /// across every account directory, so it never runs on the main actor
    /// (`SettingsExportLaunchSweep`). Returns how many files it removed.
    /// `lastWritten` reads a file's age (tests stand in an unreadable one).
    @discardableResult
    static func removeLeftovers(
        accountsRoot: URL?,
        writtenBefore cutoff: Date,
        lastWritten: (URL) -> Date? = SettingsExportStore.lastWritten
    ) -> Int {
        guard let root = accountsRoot ?? productionAccountsRoot() else { return 0 }
        let manager = FileManager.default
        guard let accounts = try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else { return 0 }
        var removed = 0
        for account in accounts {
            guard let directory = directory(accountsRoot: root, namespace: account.lastPathComponent),
                  let files = try? manager.contentsOfDirectory(
                      at: directory,
                      includingPropertiesForKeys: [.contentModificationDateKey],
                      options: .skipsHiddenFiles
                  ) else { continue }
            for file in files where file.lastPathComponent.hasPrefix(filenamePrefix) && file.pathExtension == "json" {
                if let written = lastWritten(file), written >= cutoff { continue }
                if (try? manager.removeItem(at: file)) != nil { removed += 1 }
            }
        }
        return removed
    }

    /// When `file` was last written, or `nil` when that cannot be read.
    static func lastWritten(_ file: URL) -> Date? {
        (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}

// MARK: - Export custody

/// The export file a `SettingsModel` wrote and has not removed yet. Held outside
/// the main actor so the model's `deinit` (its session scope ending) can remove
/// it.
final class SettingsExportCustody: Sendable {
    private let held = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// Takes custody of `url`. A different file still held (an earlier day's
    /// export nobody closed) is removed: it is no longer offered.
    func hold(_ url: URL) {
        let previous = held.withLock { held -> URL? in
            defer { held = url }
            return held == url ? nil : held
        }
        if let previous { SettingsExportStore.remove(previous) }
    }

    /// Gives `url` up: its share sheet closed and the caller removes it.
    func release(_ url: URL) {
        held.withLock { held in
            if held == url { held = nil }
        }
    }

    /// Removes the held file, if any. Called when the owning model goes away.
    func removeHeld() {
        if let url = held.withLock({ held -> URL? in defer { held = nil }; return held }) {
            SettingsExportStore.remove(url)
        }
    }

    var heldURL: URL? { held.withLock { $0 } }
}

// MARK: - Next-launch sweep

/// Removes, once per launch and off the main actor, the export files any
/// account left behind when the process ended before a share sheet closed.
///
/// The ready root starts ``shared`` (`exportLeftoverSweep()` in AppFeature), so
/// it runs at every launch that reaches the app, whichever account (or none) is
/// signed in: ordinary sign-out keeps account namespaces on disk, so a sweep
/// tied to one account's next session could leave a file indefinitely.
public final class SettingsExportLaunchSweep: Sendable {

    /// The process's sweep, over the production accounts root.
    public static let shared = SettingsExportLaunchSweep()

    private let accountsRoot: URL?
    private let started = OSAllocatedUnfairLock(initialState: false)

    init(accountsRoot: URL? = nil) {
        self.accountsRoot = accountsRoot
    }

    /// Starts the sweep the first time it is called and returns its task; every
    /// later call in this process returns `nil` and sweeps nothing. Files
    /// written from now on are this launch's and are kept.
    @discardableResult
    public func startOnce() -> Task<Int, Never>? {
        start(cutoff: Date(), onMainThread: nil)
    }

    /// `onMainThread` reports, from inside the sweep, whether it ran on the main
    /// thread (tests pin that it never does).
    func start(cutoff: Date, onMainThread: (@Sendable (Bool) -> Void)?) -> Task<Int, Never>? {
        let first = started.withLock { started -> Bool in
            defer { started = true }
            return !started
        }
        guard first else { return nil }
        let root = accountsRoot
        return Task.detached(priority: .utility) {
            Self.sweep(accountsRoot: root, cutoff: cutoff, onMainThread: onMainThread)
        }
    }

    /// The sweep's synchronous body, run inside the detached task.
    private static func sweep(
        accountsRoot: URL?,
        cutoff: Date,
        onMainThread: (@Sendable (Bool) -> Void)?
    ) -> Int {
        onMainThread?(Thread.isMainThread)
        return SettingsExportStore.removeLeftovers(accountsRoot: accountsRoot, writtenBefore: cutoff)
    }
}

// MARK: - SettingsModel export

extension SettingsModel {

    /// Fetches the export, writes it to this account's export file and offers
    /// it to share. A failure is mapped honestly and rendered in Settings.
    public func requestExport() async {
        guard !isDangerousOperationInProgress else { return }
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket) {
            isDangerousOperationInProgress = true
            exportFailure = nil
        }
        defer {
            try? workPermit.commit(ticket) {
                isDangerousOperationInProgress = false
            }
        }
        do {
            let data = try await repository.exportData()
            let root = exportAccountsRoot
            let namespace = accountContext.storageNamespace
            let now = Date()
            // Off the main actor: an export can be large.
            let url = try await Task.detached(priority: .userInitiated) {
                try SettingsExportStore.write(data, accountsRoot: root, namespace: namespace, now: now)
            }.value
            do {
                try workPermit.commit(ticket) {
                    exportCustody.hold(url)
                    exportFile = SettingsExportFile(url: url)
                }
            } catch {
                // The session ended while the file was written: nobody will share it.
                SettingsExportStore.remove(url)
            }
        } catch is CancellationError {
            return
        } catch {
            try? workPermit.commit(ticket) {
                exportFailure = SettingsExportFailure(error)
            }
        }
    }

    /// The share sheet closed: the file has served its purpose and is removed.
    public func exportShareDidClose() {
        guard let file = exportFile else { return }
        exportFile = nil
        exportCustody.release(file.url)
        SettingsExportStore.remove(file.url)
    }
}

// MARK: - Share item

#if os(iOS)
import UIKit

/// Hands the share sheet the export FILE, typed `UTType.json`, so a receiving
/// app gets a named `.json` document rather than untyped bytes.
final class ExportShareItem: NSObject, UIActivityItemSource {
    let file: SettingsExportFile

    init(file: SettingsExportFile) {
        self.file = file
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        file.url
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
        file.url
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?
    ) -> String {
        file.contentType.identifier
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        subjectForActivityType activityType: UIActivity.ActivityType?
    ) -> String {
        file.filename
    }
}
#endif
