import Foundation

/// Reads and writes ``PendingExtensionItem`` values in the App Group `UserDefaults`.
///
/// **Writers** — Share Extension and Action Extension — call ``commit(_:)`` from
/// their extension process to stage a capture. The returned
/// ``ExtensionCaptureCommit`` is the only ground on which an extension may tell
/// the reader the capture was saved: it is `committed` when, and only when, a
/// fresh read of the persisted store found the row.
///
/// **Reader** — the main app — calls ``readAll()`` then ``clear()`` to drain the
/// outbox and place pending items.
///
/// **RF4 compliance**: No SwiftData store is opened.  The entire outbox lives in App
/// Group `UserDefaults`, which is safe for extension processes to access concurrently
/// with the main app.
///
/// **Thread safety**: Individual `UserDefaults` reads and writes are thread-safe.
/// The append-then-read pattern is NOT atomic, but the only writer is the extension
/// process and the only reader is the main app process — concurrent access is therefore
/// extremely rare in practice. `@unchecked Sendable` mirrors the same pattern used
/// by ``SharedStateReader``.
public struct ExtensionOutbox: @unchecked Sendable {

    /// The `UserDefaults` key under which the JSON-encoded item array is stored.
    public static let outboxKey = "extension.outbox"

    private let storage: any ExtensionOutboxStorage

    /// Creates an outbox backed by the given App Group suite name.
    ///
    /// Pass `nil` (or omit the argument) to use ``AppGroup/identifier``.
    /// Pass a custom string in tests to use an isolated `UserDefaults` instance.
    public init(suiteName: String? = nil) {
        self.storage = AppGroupOutboxStorage(suiteName: suiteName ?? AppGroup.identifier)
    }

    /// Creates an outbox over an arbitrary store — the seam a test uses to make
    /// the store drop, truncate, or refuse a write.
    public init(storage: any ExtensionOutboxStorage) {
        self.storage = storage
    }

    // MARK: - Extension-side API

    /// Stages `item` and reports whether it is durably there.
    ///
    /// The steps are in this order on purpose. The row is sized before anything
    /// is written, because an extension's memory allowance is small and a
    /// capture that cannot fit must be refused whole rather than shortened
    /// behind the reader's back. The id is checked against what is already
    /// staged, so a second tap on one capture is recognised as the same unit of
    /// work rather than staged twice. And the write is confirmed by reading the
    /// store again — a `set` that returned is not evidence that anything was
    /// kept, and the extension is about to dismiss.
    public func commit(_ item: PendingExtensionItem) -> ExtensionCaptureCommit {
        guard storage.isAvailable else { return .notCommitted(.sharedStorageUnavailable) }

        let encoder = JSONEncoder()
        guard let rowData = try? encoder.encode(item) else {
            return .notCommitted(.encodingFailed)
        }
        guard rowData.count <= ExtensionCaptureLimits.maxRowBytes else {
            return .notCommitted(.captureTooLarge)
        }

        var items = readAll()
        if items.contains(where: { $0.id == item.id }) { return .alreadyCommitted }
        guard items.count < ExtensionCaptureLimits.maxStagedRows else {
            return .notCommitted(.outboxFull)
        }
        items.append(item)

        guard let payload = try? encoder.encode(items) else {
            return .notCommitted(.encodingFailed)
        }
        guard storage.writeOutboxData(payload) else { return .notCommitted(.notReadableBack) }

        // Confirm from the store, not from the return of the write.
        guard let stored = readAll().first(where: { $0.id == item.id }),
              stored.kind == item.kind,
              stored.text == item.text,
              stored.userNote == item.userNote,
              stored.sourceURL == item.sourceURL,
              stored.attribution == item.attribution
        else {
            return .notCommitted(.notReadableBack)
        }
        return .committed
    }

    /// Stages `item`, discarding the outcome.
    ///
    /// Retained for call sites whose subject is the presence of a row rather
    /// than the truth told about it. A user-facing caller must use
    /// ``commit(_:)`` — this one cannot tell anybody the write failed.
    public func write(_ item: PendingExtensionItem) {
        _ = commit(item)
    }

    // MARK: - Main-app-side API

    /// Returns all pending items in insertion order.
    ///
    /// Returns an empty array if the outbox has never been written or is corrupt.
    public func readAll() -> [PendingExtensionItem] {
        guard let data = storage.readOutboxData() else { return [] }
        return (try? JSONDecoder().decode([PendingExtensionItem].self, from: data)) ?? []
    }

    /// Removes all items from the outbox.
    ///
    /// Call after successfully processing the items returned by ``readAll()``.
    public func clear() {
        storage.removeOutboxData()
    }
}
