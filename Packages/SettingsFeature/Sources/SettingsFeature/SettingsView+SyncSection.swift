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
                    syncPhaseIcon(status.phase)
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
                    if status.pendingCount > 0 {
                        Text("\(status.pendingCount)")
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
    func syncPhaseLabel(_ status: SyncStatus) -> Text {
        switch status.phase {
        case .idle:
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
            guard let relative else { return Text("Sync is up to date") }
            return Text("Sync is up to date. Last synced \(relative).")
        case .syncing:
            let pending = status.pendingCount
            guard let relative else { return Text("Syncing ^[\(pending) item](inflect: true)") }
            return Text("Syncing ^[\(pending) item](inflect: true). Last synced \(relative).")
        case .error:
            return Text(Self.syncFailureAccessibilityText(status, relative: relative))
        }
    }
}

// MARK: - Sync section preview

#if DEBUG
#Preview("Sync — idle (last synced)") {
    let status = SyncStatus()
    status.phase = .idle
    status.pendingCount = 0
    status.lastSyncedDate = Date(timeIntervalSinceNow: -120)
    return NavigationStack {
        Form { SettingsView(syncStatus: status).syncSection }
    }
}

#Preview("Sync — syncing") {
    let status = SyncStatus()
    status.phase = .syncing
    status.pendingCount = 4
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

#Preview("Sync — dark") {
    let status = SyncStatus()
    status.phase = .syncing
    status.pendingCount = 1
    return NavigationStack {
        Form { SettingsView(syncStatus: status).syncSection }
    }
    .preferredColorScheme(.dark)
}

#Preview("Sync — XXL") {
    let status = SyncStatus()
    status.phase = .idle
    status.pendingCount = 0
    status.lastSyncedDate = Date(timeIntervalSinceNow: -60)
    return NavigationStack {
        Form { SettingsView(syncStatus: status).syncSection }
    }
    .dynamicTypeSize(.accessibility3)
}
#endif
