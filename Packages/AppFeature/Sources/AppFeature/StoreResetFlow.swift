import DesignSystem
import Foundation
import Observation
import Persistence
import SwiftUI

// MARK: - The consented store reset (CL-063, D2-CORRUPTION-POLICY)
//
// Both failure screens (the bootstrap's app-level store, and an account's
// store) offer the same flow: measure what a reset keeps, say it, wait for an
// explicit confirmation, then reset and reopen. Nothing is deleted before the
// confirmation, and a retry never deletes anything. Locked is not corrupt: no
// flow exists while protected data is unavailable, or for any failure that is
// not a store open or migration failure.

/// What the confirmation says, from the measurement taken before anything is
/// deleted.
struct StoreResetContent: Equatable {
    static let entryAction = String(localized: "Reset Library…")
    static let title = String(localized: "Reset Library on This Device?")
    static let confirmAction = String(localized: "Reset")
    static let cancelAction = String(localized: "Cancel")
    static let failure = String(localized: "The library couldn't be reset. Nothing more was deleted. Try again.")

    /// What the reset keeps: a count, "none", or that it cannot tell.
    let keeps: String
    /// What it discards. Always shown.
    let discards: String
    /// Older queued work it cannot keep, when there is any or it cannot be counted.
    let legacyLoss: String?

    var message: String {
        [keeps, legacyLoss, discards].compactMap { $0 }.joined(separator: "\n\n")
    }

    init(salvage: StoreSalvage) {
        switch salvage.recoverableCount {
        case .some(0):
            keeps = String(localized: "There are no unsent changes to keep.")
        case .some(let count):
            keeps = Self.inflected(AttributedString(
                localized: "^[\(count) unsent change](inflect: true) will be kept and sent when the library reopens."
            ))
        case .none:
            keeps = String(localized: "ChapterFlow can't read every unsent change in the damaged library. It keeps the ones it can read; any others will be lost.")
        }
        switch salvage.unrecoverableLegacyCount {
        case .some(0):
            legacyLoss = nil
        case .some(let count):
            legacyLoss = Self.inflected(AttributedString(
                localized: "^[\(count) older queued change](inflect: true) can't be kept."
            ))
        case .none:
            legacyLoss = salvage.recoverableCount == nil ? nil : String(localized: "Some older queued changes may be lost.")
        }
        discards = String(localized: "Everything else this library stores on this device is deleted and fetched again when it reopens. Downloaded books need to be downloaded again.")
    }

    private static func inflected(_ text: AttributedString) -> String {
        String(text.characters)
    }
}

/// One reset offer: measure, confirm, reset, reopen.
@Observable
@MainActor
final class StoreResetFlow {
    enum Step: Equatable {
        case idle
        case measuring
        case confirming(StoreResetContent)
        case resetting
        case failed
    }

    private(set) var step: Step = .idle
    /// Units of unsent work the last reset wrote back.
    private(set) var restoredCount: Int?

    @ObservationIgnored private var salvage: StoreSalvage?
    @ObservationIgnored private let measure: @MainActor () async throws -> StoreSalvage
    @ObservationIgnored private let reset: @MainActor (StoreSalvage) async throws -> StoreResetOutcome
    @ObservationIgnored private let onReset: () -> Void

    init(
        measure: @escaping @MainActor () async throws -> StoreSalvage,
        reset: @escaping @MainActor (StoreSalvage) async throws -> StoreResetOutcome,
        onReset: @escaping () -> Void
    ) {
        self.measure = measure
        self.reset = reset
        self.onReset = onReset
    }

    /// The app-level store's offer, or `nil` without a resetter or while
    /// protected data is unavailable (locked is not corrupt). Measuring reads a
    /// copy; only the confirmation deletes, and `onReset` starts one fresh
    /// bootstrap attempt.
    static func appStore(
        _ resetter: (any AppStoreResetting)?,
        protectedDataAvailable: Bool,
        onReset: @escaping () -> Void
    ) -> StoreResetFlow? {
        guard let resetter, protectedDataAvailable else { return nil }
        return StoreResetFlow(
            measure: { try await resetter.measureStoreSalvage() },
            reset: { try await resetter.resetStore(keeping: $0) },
            onReset: onReset
        )
    }

    var isBusy: Bool { step == .measuring || step == .resetting }

    /// Measures before anything is deleted, then asks.
    func begin() async {
        guard step == .idle || step == .failed else { return }
        step = .measuring
        do {
            let measured = try await measure()
            salvage = measured
            step = .confirming(StoreResetContent(salvage: measured))
        } catch {
            step = .failed
        }
    }

    func cancel() {
        guard case .confirming = step else { return }
        step = .idle
    }

    /// The person confirmed. Resets with exactly what the confirmation showed.
    func confirm() async {
        guard case .confirming = step, let salvage else { return }
        step = .resetting
        do {
            restoredCount = try await reset(salvage).restoredCount
            step = .idle
            onReset()
        } catch {
            // The salvage is still held: confirming again resets with it.
            step = .failed
        }
    }
}

// MARK: - The account seam

/// What the account failure screen needs to offer a reset: the namespace whose
/// store failed to open, and the loader that owns its root. Set as an
/// environment value where `ConfiguredAppRootView` mounts `AppRootView`, so
/// `SessionScopeRecoveryView` reaches it without a new initialiser.
@MainActor
final class AccountStoreRecovery {
    let recorder: AccountStoreOpenRecorder
    let loader: DefaultAccountPersistenceLoader
    private let protectedData: any ProtectedDataAvailabilityProviding

    init(
        recorder: AccountStoreOpenRecorder,
        loader: DefaultAccountPersistenceLoader,
        protectedData: any ProtectedDataAvailabilityProviding
    ) {
        self.recorder = recorder
        self.loader = loader
        self.protectedData = protectedData
    }

    /// The production seam: one recorder shared by the loader the session uses.
    static func live() -> AccountStoreRecovery {
        let recorder = AccountStoreOpenRecorder()
        return AccountStoreRecovery(
            recorder: recorder,
            loader: DefaultAccountPersistenceLoader(recorder: recorder),
            protectedData: SystemProtectedDataAvailabilityProvider()
        )
    }

    /// The namespace a reset may be offered for now: its latest open failed on
    /// the store itself, and the device's protected data is available. `nil`
    /// for a locked device, a directory or file-store failure, or no failure.
    var resettableNamespace: String? {
        guard protectedData.isAvailable,
              let latest = recorder.latest,
              latest.outcome == .storeOpenOrMigrationFailed else { return nil }
        return latest.storageNamespace
    }

    /// A reset flow for the failed namespace, or `nil` when none may be offered.
    func makeFlow(onReset: @escaping () -> Void) -> StoreResetFlow? {
        guard let namespace = resettableNamespace else { return nil }
        let loader = loader
        return StoreResetFlow(
            measure: { try await loader.measureStoreSalvage(storageNamespace: namespace) },
            reset: { try await loader.resetStore(storageNamespace: namespace, keeping: $0) },
            onReset: onReset
        )
    }
}

private struct AccountStoreRecoveryKey: EnvironmentKey {
    static let defaultValue: AccountStoreRecovery? = nil
}

extension EnvironmentValues {
    var accountStoreRecovery: AccountStoreRecovery? {
        get { self[AccountStoreRecoveryKey.self] }
        set { self[AccountStoreRecoveryKey.self] = newValue }
    }
}

// MARK: - Controls

/// The reset entry button and its confirmation, shared by both failure screens.
struct StoreResetControls: View {
    let flow: StoreResetFlow

    var body: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Button(StoreResetContent.entryAction) {
                Task { await flow.begin() }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(flow.isBusy)
            .accessibilityHint("Shows what a reset keeps and deletes before anything is deleted")
            .accessibilityIdentifier("store-reset")

            if flow.isBusy {
                ProgressView()
                    .accessibilityLabel(flow.step == .resetting ? "Resetting the library" : "Checking the library")
            }
            if flow.step == .failed {
                Text(StoreResetContent.failure)
                    .font(.cf(.footnote))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .accessibilityIdentifier("store-reset-failed")
            }
        }
        .alert(StoreResetContent.title, isPresented: isConfirming, presenting: confirmation) { _ in
            Button(StoreResetContent.confirmAction, role: .destructive) {
                Task { await flow.confirm() }
            }
            .accessibilityIdentifier("store-reset-confirm")
            Button(StoreResetContent.cancelAction, role: .cancel) { flow.cancel() }
        } message: { content in
            Text(content.message)
        }
    }

    private var confirmation: StoreResetContent? {
        if case .confirming(let content) = flow.step { return content }
        return nil
    }

    /// Presented while the flow is confirming. Dismissal is not a decision: the
    /// alert sets this to `false` when either button is tapped, before the
    /// button's action runs, so cancelling here would cancel a confirmed reset.
    /// Only the two buttons move the flow on.
    private var isConfirming: Binding<Bool> {
        Binding(get: { confirmation != nil }, set: { _ in })
    }
}

#if DEBUG
#Preview("Store reset — confirming") {
    let flow = StoreResetFlow(
        measure: { throw CancellationError() },
        reset: { _ in StoreResetOutcome(restoredCount: 0) },
        onReset: {}
    )
    return StoreResetControls(flow: flow)
        .padding(.cfSpacing20)
}
#endif
