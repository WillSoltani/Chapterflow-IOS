import SwiftUI
import DesignSystem
import CoreKit
import SyncEngine

// MARK: - Sync section (P3.5)

extension SettingsView {

    @ViewBuilder
    var syncSection: some View {
        if let status = syncStatus {
            Section("Sync") {
                HStack(spacing: .cfSpacing12) {
                    syncStatusIcon(status)
                        .foregroundStyle(syncPhaseColor(status.phase))
                        .frame(width: .cfIconSmall, alignment: .center)
                    VStack(alignment: .leading, spacing: .cfSpacing2) {
                        syncPhaseLabel(status)
                            .font(.cfSubheadline)
                            .foregroundStyle(Color.cfLabel)
                        if let date = status.lastSyncedDate {
                            Text("Last synced \(date, style: .relative) ago")
                                .font(.cfCaption)
                                .foregroundStyle(Color.cfTertiaryLabel)
                        }
                    }
                    Spacer()
                    if let pending = syncBadgeCount(status) {
                        Text("\(pending)")
                            .font(.cfCaption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .padding(.horizontal, .cfSpacing8)
                            .padding(.vertical, .cfSpacing4)
                            .background(Color.cfSecondaryFill, in: Capsule())
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(syncAccessibilityLabel(status))
                if let held = SyncHeldWritesContent(
                    status: status,
                    canRetry: onRetryHeldWrites != nil,
                    isOffline: heldWritesRetryIsOffline
                ) {
                    SyncHeldWritesRow(content: held, onRetry: onRetryHeldWrites)
                }
            }
        }
    }

    func syncPhaseIcon(_ phase: SyncPhase) -> Image {
        switch phase {
        case .idle:
            return Image(systemName: "checkmark.icloud")
        case .syncing:
            return Image(systemName: "arrow.triangle.2.circlepath")
        case .error:
            return Image(systemName: "exclamationmark.icloud")
        }
    }

    /// The trailing badge's number: a non-zero backlog the engine measured, or
    /// `nil` (no badge). A count nobody measured is never drawn (V5-38, V5-39).
    func syncBadgeCount(_ status: SyncStatus) -> Int? {
        guard let pending = measuredPendingCount(status), pending > 0 else { return nil }
        return pending
    }

    /// The backlog the row may show or speak: the engine's measured count, or
    /// `nil` when this status holds no measurement (V5-38, V5-39).
    func measuredPendingCount(_ status: SyncStatus) -> Int? {
        status.isPendingCountMeasured ? status.pendingCount : nil
    }

    /// The row's icon: an outbox nothing has measured yet is not drawn as synced
    /// (V5-39), so it gets the plain cloud, never the checkmark.
    func syncStatusIcon(_ status: SyncStatus) -> Image {
        if status.phase == .idle, !status.isPendingCountMeasured {
            return Image(systemName: "icloud")
        }
        return syncPhaseIcon(status.phase)
    }

    func syncPhaseColor(_ phase: SyncPhase) -> Color {
        switch phase {
        case .idle:
            return Color.cfSecondaryLabel
        case .syncing:
            return Color.cfAccent
        case .error:
            return .red.opacity(0.8)
        }
    }

    /// Returns `Text`, not `String`: `Text(String)` renders verbatim, so the
    /// previous `String` form put this label on screen without ever passing
    /// through a catalog.
    ///
    /// A failure shows its sentence, never the engine's code (CL-079): the code
    /// in `lastError` is an internal `sync.failure.*` / `sync.quarantine.*`
    /// value for logs. The sentence is already localized, so it is drawn as is.
    ///
    /// "All synced" is said only of an outbox the engine measured empty (V5-39):
    /// before the first count, the row says the check has not happened yet.
    func syncPhaseLabel(_ status: SyncStatus) -> Text {
        switch status.phase {
        case .idle:
            guard status.isPendingCountMeasured else { return Text("Not checked yet") }
            return Text("All synced")
        case .syncing:
            return Text("Syncing\u{2026}")
        case .error:
            return Text(Self.syncFailureSentence(status))
        }
    }

    /// What the row says about a failed sync: the sentence for its code.
    static func syncFailureSentence(_ status: SyncStatus) -> String {
        SyncFailureCopy.sentence(for: status.lastError)
    }

    /// What VoiceOver says about a failed sync: the same sentence, never the code.
    static func syncFailureAccessibilityText(_ status: SyncStatus, relative: String?) -> String {
        let reason = syncFailureSentence(status)
        guard let relative else { return String(localized: "Sync failed. \(reason)") }
        return String(localized: "Sync failed. \(reason) Last synced \(relative).")
    }

    /// One complete sentence per state rather than a base clause with a second
    /// clause glued on: a translator can reorder "last synced" relative to the
    /// status, which fragment assembly would have made impossible.
    func syncAccessibilityLabel(_ status: SyncStatus) -> Text {
        let relative = status.lastSyncedDate.map { RelativeDate.string(for: $0) }
        switch status.phase {
        case .idle:
            guard status.isPendingCountMeasured else { return Text("Sync has not been checked yet") }
            guard let relative else { return Text("Sync is up to date") }
            return Text("Sync is up to date. Last synced \(relative).")
        case .syncing:
            // A count this pass could not read is not spoken (V5-38).
            guard let pending = measuredPendingCount(status) else {
                guard let relative else { return Text("Syncing\u{2026}") }
                return Text("Syncing. Last synced \(relative).")
            }
            guard let relative else { return Text("Syncing ^[\(pending) item](inflect: true)") }
            return Text("Syncing ^[\(pending) item](inflect: true). Last synced \(relative).")
        case .error:
            return Text(Self.syncFailureAccessibilityText(status, relative: relative))
        }
    }
}

// MARK: - Held writes (CL-078)

/// What the held-writes row says and offers.
///
/// A held count is its own row, never merged with the pending backlog, and no
/// `sync.quarantine.*` code reaches it. Try Again acts only on rows held at the
/// retry ceiling, so the control appears only when there are some, its label
/// counts only those, and the rows it cannot help are named as such.
struct SyncHeldWritesContent: Equatable {
    /// "2 items could not be sent".
    let title: String
    /// Says what stays held whatever the reader does; `nil` when nothing does.
    let detail: String?
    /// What VoiceOver says for Try Again; `nil` when no retry is on offer.
    let retryAccessibilityLabel: String?
    /// `false` while a drain runs or while offline.
    let isRetryEnabled: Bool

    /// `nil` when nothing is held.
    init?(status: SyncStatus, canRetry: Bool, isOffline: Bool) {
        let held = status.quarantinedCount
        guard held > 0 else { return nil }
        let retryable = min(status.retryableQuarantinedCount, held)
        let structural = held - retryable
        title = Self.inflected(AttributedString(localized: "^[\(held) item](inflect: true) could not be sent"))
        detail = structural == 0 ? nil : Self.inflected(
            AttributedString(localized: "^[\(structural) item](inflect: true) can't be sent and will stay on this device.")
        )
        let offersRetry = canRetry && retryable > 0
        retryAccessibilityLabel = offersRetry
            ? Self.inflected(AttributedString(localized: "Try sending ^[\(retryable) item](inflect: true) again"))
            : nil
        isRetryEnabled = offersRetry && status.phase != .syncing && !isOffline
    }

    private static func inflected(_ text: AttributedString) -> String {
        String(text.characters)
    }
}

/// Holds the row's own "a retry is running" state, which `SettingsView` has no
/// place for.
private struct SyncHeldWritesRow: View {
    let content: SyncHeldWritesContent
    let onRetry: (() async -> Void)?

    @State private var isRetrying = false

    var body: some View {
        HStack(spacing: .cfSpacing12) {
            Image(systemName: "tray.full")
                .foregroundStyle(Color.cfSecondaryLabel)
                .frame(width: .cfIconSmall, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: .cfSpacing2) {
                Text(content.title)
                    .font(.cf(.subhead))
                    .foregroundStyle(Color.cfLabel)
                if let detail = content.detail {
                    Text(detail)
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfTertiaryLabel)
                }
            }
            Spacer()
            if let label = content.retryAccessibilityLabel {
                Button("Try Again") {
                    guard !isRetrying else { return }
                    isRetrying = true
                    Task {
                        await onRetry?()
                        isRetrying = false
                    }
                }
                .font(.cf(.subhead))
                .buttonStyle(.borderless)
                .disabled(!content.isRetryEnabled || isRetrying)
                .accessibilityLabel(label)
                .accessibilityIdentifier("settings-held-writes-retry")
            }
        }
    }
}

// MARK: - Sync section preview

#if DEBUG
#Preview("Sync — idle (last synced)") {
    let status = SyncStatus()
    status.phase = .idle
    status.pendingCount = 0
    status.isPendingCountMeasured = true
    status.lastSyncedDate = Date(timeIntervalSinceNow: -120)
    return NavigationStack {
        Form { SettingsView(syncStatus: status).syncSection }
    }
}

#Preview("Sync — not checked yet") {
    NavigationStack {
        Form { SettingsView(syncStatus: SyncStatus()).syncSection }
    }
}

#Preview("Sync — syncing") {
    let status = SyncStatus()
    status.phase = .syncing
    status.pendingCount = 4
    status.isPendingCountMeasured = true
    return NavigationStack {
        Form { SettingsView(syncStatus: status).syncSection }
    }
}

#Preview("Sync — error") {
    let status = SyncStatus()
    status.phase = .error
    status.pendingCount = 2
    status.lastError = "sync.failure.offline"
    return NavigationStack {
        Form { SettingsView(syncStatus: status).syncSection }
    }
}

#Preview("Sync — held writes") {
    let status = SyncStatus()
    status.phase = .idle
    status.isPendingCountMeasured = true
    status.quarantinedCount = 3
    status.retryableQuarantinedCount = 2
    return NavigationStack {
        Form {
            SettingsView(planState: .unknown, onRetryPlan: nil, syncStatus: status, onRetryHeldWrites: {}).syncSection
        }
    }
}

#Preview("Sync — held writes that cannot be sent") {
    let status = SyncStatus()
    status.phase = .idle
    status.isPendingCountMeasured = true
    status.quarantinedCount = 1
    return NavigationStack {
        Form {
            SettingsView(planState: .unknown, onRetryPlan: nil, syncStatus: status, onRetryHeldWrites: {}).syncSection
        }
    }
}

#Preview("Sync — dark") {
    let status = SyncStatus()
    status.phase = .syncing
    status.pendingCount = 1
    status.isPendingCountMeasured = true
    return NavigationStack {
        Form { SettingsView(syncStatus: status).syncSection }
    }
    .preferredColorScheme(.dark)
}

#Preview("Sync — XXL") {
    let status = SyncStatus()
    status.phase = .idle
    status.pendingCount = 0
    status.isPendingCountMeasured = true
    status.lastSyncedDate = Date(timeIntervalSinceNow: -60)
    return NavigationStack {
        Form { SettingsView(syncStatus: status).syncSection }
    }
    .dynamicTypeSize(.accessibility3)
}
#endif
