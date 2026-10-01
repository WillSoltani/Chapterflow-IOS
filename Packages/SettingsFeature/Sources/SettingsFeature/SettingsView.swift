import SwiftUI
import DesignSystem
import CoreKit
import Persistence
import NotificationsFeature
import SyncEngine

// MARK: - Legal URL constants (company website)

/// Internal rather than private: the Privacy & Safety section lives in
/// `SettingsView+PrivacySafetySection.swift`, extracted to keep this file inside
/// the 600-line budget.
enum LegalURL {
    static let privacy   = URL(string: "https://chapterflow.ca/legal/privacy")!
    static let terms     = URL(string: "https://chapterflow.ca/legal/terms")!
    static let refund    = URL(string: "https://chapterflow.ca/legal/refund")!
    static let dataRights = URL(string: "https://chapterflow.ca/legal/data-rights")!
}

// MARK: - SettingsView

/// The Settings tab.
///
/// Shows the user's current subscription plan, upgrade or manage-subscription
/// options, and general app preferences. Keeps subscription upgrade prompts
/// non-intrusive — they are informational rows, not modal banners.
///
/// All subscription state is injected from `AppFeature` via `EntitlementService`;
/// SettingsFeature itself has no StoreKit dependency.
public struct SettingsView: View {

    // MARK: Subscription / plan (passed from AppModel.entitlementService)

    let isPro: Bool
    let remainingFreeStarts: Int
    let currentPeriodEnd: Date?
    let cancelAtPeriodEnd: Bool?
    let onShowPaywall: (() -> Void)?
    let onManageSubscription: (() -> Void)?

    // MARK: Push / notification state (P9.2)

    let pushStatus: NotificationPermissionStatus?
    /// What the backend has acknowledged for THIS device and account. The push
    /// row combines it with `pushStatus`; a permission grant alone never renders
    /// as "On".
    let pushRegistrationState: DeviceRegistrationState
    let pushRegistrationError: Error?
    let onManagePushSettings: (() -> Void)?
    /// Retries a retained registration claim that the backend has not confirmed.
    let onRetryPushRegistration: (() async -> Void)?

    // MARK: Privacy (P7.8)

    /// Called when the user taps "Privacy Settings" — navigate to
    /// ``PrivacySettingsView`` in your feature's navigation stack.
    let onShowPrivacySettings: (() -> Void)?

    // MARK: Safety

    /// Called when the user taps "Blocked People" — present the blocked list,
    /// where a block can be seen and lifted.
    ///
    /// Optional, and the row is offered ONLY when it is wired: a blocked person
    /// is filtered out of every other surface, so this row is the reachable way
    /// back to them, and a row that did nothing would be worse than no row at
    /// all (AGENTS §14).
    let onShowBlockedPeople: (() -> Void)?

    // MARK: Captures (WP-EXT-02)

    /// How many captures the last import measured as still waiting on the
    /// reader — held, refused, or captured with no account to name. `nil` means
    /// no import has run yet this launch, which is not the same as zero.
    let capturesWaitingCount: Int?

    /// Called when the user taps "Captures" — present the captures surface.
    ///
    /// Optional, and the row is offered ONLY when it is wired, for the reason
    /// the blocked-people row is: this is the only permanent route to that
    /// screen, and an unwired row would be a door onto nothing.
    let onShowCaptures: (() -> Void)?

    // MARK: Notification preferences (P9.2)

    let notificationSettingsModel: NotificationSettingsModel?

    // MARK: Full settings model (P10.1)

    /// Set by `AppRootView` to enable the server-backed sections: reading
    /// preferences, downloads, export, and account lifecycle.
    let settingsModel: SettingsModel?

    // MARK: Sync status (P3.5)

    /// Live sync status from the outbox drain engine. When non-nil, a "Sync" section
    /// appears showing idle/syncing/error phase, pending count, and last-synced time.
    let syncStatus: SyncStatus?

    /// The user's email displayed in the Account section.
    let userEmail: String?

    /// Called to sign the user out (routes through `AppModel.signOut`).
    let onSignOut: (() async -> Void)?

    // MARK: What's New (P10.9)

    /// Drives the always-available "What's New" entry in the About section.
    @State private var whatsNewModel = WhatsNewModel()
    @State private var showWhatsNew = false

    // MARK: App version

    private var appVersion: String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(ver) (\(build))"
    }

    // MARK: - Init

    public init(
        isPro: Bool = false,
        remainingFreeStarts: Int = 0,
        currentPeriodEnd: Date? = nil,
        cancelAtPeriodEnd: Bool? = nil,
        onShowPaywall: (() -> Void)? = nil,
        onManageSubscription: (() -> Void)? = nil,
        pushStatus: NotificationPermissionStatus? = nil,
        pushRegistrationState: DeviceRegistrationState = .unknown,
        pushRegistrationError: Error? = nil,
        onManagePushSettings: (() -> Void)? = nil,
        onRetryPushRegistration: (() async -> Void)? = nil,
        onShowPrivacySettings: (() -> Void)? = nil,
        onShowBlockedPeople: (() -> Void)? = nil,
        capturesWaitingCount: Int? = nil,
        onShowCaptures: (() -> Void)? = nil,
        notificationSettingsModel: NotificationSettingsModel? = nil,
        settingsModel: SettingsModel? = nil,
        syncStatus: SyncStatus? = nil,
        userEmail: String? = nil,
        onSignOut: (() async -> Void)? = nil
    ) {
        self.isPro = isPro
        self.remainingFreeStarts = remainingFreeStarts
        self.currentPeriodEnd = currentPeriodEnd
        self.cancelAtPeriodEnd = cancelAtPeriodEnd
        self.onShowPaywall = onShowPaywall
        self.onManageSubscription = onManageSubscription
        self.pushStatus = pushStatus
        self.pushRegistrationState = pushRegistrationState
        self.pushRegistrationError = pushRegistrationError
        self.onManagePushSettings = onManagePushSettings
        self.onRetryPushRegistration = onRetryPushRegistration
        self.onShowPrivacySettings = onShowPrivacySettings
        self.onShowBlockedPeople = onShowBlockedPeople
        self.capturesWaitingCount = capturesWaitingCount
        self.onShowCaptures = onShowCaptures
        self.notificationSettingsModel = notificationSettingsModel
        self.settingsModel = settingsModel
        self.syncStatus = syncStatus
        self.userEmail = userEmail
        self.onSignOut = onSignOut
    }

    // MARK: - Body

    public var body: some View {
        NavigationStack {
            Form {
                accountSection
                subscriptionSection
                readingSection
                if pushStatus != nil {
                    pushSection
                }
                downloadsSection
                capturesSection
                syncSection
                privacyLegalSection
                dataSection
                aboutSection
                dangerZoneSection
                signOutSection
            }
            .navigationTitle("Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
        }
        .task { await settingsModel?.load() }
        .sheet(isPresented: $showWhatsNew) {
            if let release = whatsNewModel.displayRelease {
                WhatsNewView(release: release)
            }
        }
        #if os(iOS)
        .sheet(isPresented: Binding(
            get: { settingsModel?.showShareSheet ?? false },
            set: { settingsModel?.showShareSheet = $0 }
        )) {
            if let data = settingsModel?.exportData {
                ShareSheet(items: [data])
            }
        }
        #endif
        .sheet(isPresented: Binding(
            get: { settingsModel?.showDeleteConfirm ?? false },
            set: { settingsModel?.showDeleteConfirm = $0 }
        )) {
            DeleteAccountSheet(
                isPresented: Binding(
                    get: { settingsModel?.showDeleteConfirm ?? false },
                    set: { settingsModel?.showDeleteConfirm = $0 }
                ),
                isLoading: settingsModel?.isDangerousOperationInProgress ?? false,
                disclosure: settingsModel?.deletionDisclosure,
                stage: settingsModel?.deletionStage ?? .idle,
                onPrepare: { await settingsModel?.prepareDeletion() },
                onConfirm: { await settingsModel?.confirmDelete() }
            )
        }
        .alert("Deactivate Account?", isPresented: Binding(
            get: { settingsModel?.showDeactivateConfirm ?? false },
            set: { settingsModel?.showDeactivateConfirm = $0 }
        )) {
            Button("Deactivate", role: .destructive) {
                Task { await settingsModel?.confirmDeactivate() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("""
            Your account is paused and you are signed out. Sign in again to \
            reactivate it. Nothing is deleted. A subscription bought on the web \
            stops renewing at the end of the current period; an App Store \
            subscription is managed in the App Store.
            """)
        }
    }

    // MARK: - Account section

    private var accountSection: some View {
        Section("Account") {
            if let email = userEmail, !email.isEmpty {
                LabeledContent("Email", value: email)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Account email: \(email)")
            }
        }
    }

    // MARK: - Subscription section

    private var subscriptionSection: some View {
        Section("Subscription") {
            planRow
            if isPro {
                periodEndRow
                manageSubscriptionRow
            } else {
                if remainingFreeStarts > 0 {
                    freeStartsRow
                }
                upgradeRow
            }
        }
    }

    private var planRow: some View {
        HStack {
            Text("Plan")
                .foregroundStyle(Color.cfLabel)
            Spacer()
            Text(isPro ? "Pro" : "Free")
                .font(.cfSubheadline.weight(isPro ? .semibold : .regular))
                .foregroundStyle(isPro ? Color.cfAccent : Color.cfSecondaryLabel)
                .padding(.horizontal, .cfSpacing8)
                .padding(.vertical, 3)
                .background(Capsule().fill(isPro ? Color.cfAccent.opacity(0.12) : Color.cfSecondaryFill))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Subscription plan: \(isPro ? "Pro" : "Free")")
    }

    @ViewBuilder
    private var periodEndRow: some View {
        if let date = currentPeriodEnd {
            let isCancelling = cancelAtPeriodEnd == true
            HStack {
                Text(isCancelling ? "Cancels" : "Renews")
                    .foregroundStyle(Color.cfSecondaryLabel)
                Spacer()
                Text(date, style: .date)
                    .foregroundStyle(isCancelling ? Color.orange : Color.cfSecondaryLabel)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                isCancelling
                    ? "Subscription cancels on \(date.formatted(date: .long, time: .omitted))"
                    : "Subscription renews on \(date.formatted(date: .long, time: .omitted))"
            )
        }
    }

    private var manageSubscriptionRow: some View {
        Button {
            onManageSubscription?()
        } label: {
            Label("Manage Subscription", systemImage: "creditcard")
                .foregroundStyle(Color.cfAccent)
        }
        .accessibilityLabel("Manage your subscription in the App Store")
    }

    private var freeStartsRow: some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "books.vertical")
                .foregroundStyle(Color.cfSecondaryLabel)
            Text(remainingFreeStarts == 1
                 ? "1 free book start remaining"
                 : "\(remainingFreeStarts) free book starts remaining")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(remainingFreeStarts) free book \(remainingFreeStarts == 1 ? "start" : "starts") remaining"
        )
    }

    private var upgradeRow: some View {
        Button {
            onShowPaywall?()
        } label: {
            HStack {
                Label("Upgrade to ChapterFlow Pro", systemImage: "crown")
                    .foregroundStyle(Color.cfAccent)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings-upgrade-to-pro")
        .accessibilityLabel("Upgrade to ChapterFlow Pro")
        .accessibilityHint("Opens the subscription upgrade screen")
    }

    // MARK: - Reading preferences section

    @ViewBuilder
    private var readingSection: some View {
        if let model = settingsModel {
            Section("Reading") {
                Picker("Depth", selection: Binding(
                    get: { model.preferences.depthVariant },
                    set: { model.preferences.depthVariant = $0; model.readingPreferencesDidChange() }
                )) {
                    ForEach(DepthVariant.allCases, id: \.self) { v in
                        Text(v.rawValue.capitalized).tag(v)
                    }
                }
                .accessibilityLabel("Default reading depth")

                Picker("Tone", selection: Binding(
                    get: { model.preferences.readingTone },
                    set: { model.preferences.readingTone = $0; model.readingPreferencesDidChange() }
                )) {
                    ForEach(ReadingTone.allCases, id: \.self) { t in
                        Text(t.rawValue.capitalized).tag(t)
                    }
                }
                .accessibilityLabel("Teaching tone")

                Picker("Reader Theme", selection: Binding(
                    get: { model.preferences.readerTheme },
                    set: { model.preferences.readerTheme = $0 }
                )) {
                    ForEach(ReadingTheme.allCases, id: \.self) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                .accessibilityLabel("Reader visual theme")

                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    HStack {
                        Text("Font Scale")
                            .foregroundStyle(Color.cfLabel)
                        Spacer()
                        Text(String(format: "%.0f%%", model.preferences.readerFontScale * 100))
                            .font(.cfCaption)
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { model.preferences.readerFontScale },
                            set: { model.preferences.readerFontScale = $0; model.readingPreferencesDidChange() }
                        ),
                        in: 0.8...1.8,
                        step: 0.05
                    )
                    .accessibilityLabel("Font scale: \(Int(model.preferences.readerFontScale * 100)) percent")
                }

                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    HStack {
                        Text("Audio Speed")
                            .foregroundStyle(Color.cfLabel)
                        Spacer()
                        Text(String(format: "%.1f×", model.preferences.audioSpeed))
                            .font(.cfCaption)
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { model.preferences.audioSpeed },
                            set: { model.preferences.audioSpeed = $0; model.readingPreferencesDidChange() }
                        ),
                        in: 0.5...3.0,
                        step: 0.25
                    )
                    .accessibilityLabel("Audio speed: \(String(format: "%.1f", model.preferences.audioSpeed)) times")
                }
            }
        }
    }

    // MARK: - Downloads section

    @ViewBuilder
    private var downloadsSection: some View {
        if let model = settingsModel {
            Section {
                // Navigate to the full DownloadsSettingsView
                NavigationLink {
                    DownloadsSettingsView(
                        downloadInfo: model.downloadInfoProvider,
                        preferences: model.preferences,
                        accountContext: model.accountContext
                    )
                } label: {
                    HStack {
                        Label("Downloads", systemImage: "arrow.down.circle")
                            .foregroundStyle(Color.cfLabel)
                        Spacer()
                        // Only a measured figure is shown (CL-089).
                        if let total = model.downloadsInventory.totalBytes, total > 0 {
                            Text(ByteCountFormatter.string(
                                fromByteCount: total,
                                countStyle: .file
                            ))
                            .font(.cfCaption)
                            .foregroundStyle(Color.cfSecondaryLabel)
                        }
                    }
                }
                .accessibilityLabel("Downloads settings")
                if model.downloadsInventory == .unavailable {
                    DownloadsUnreadableRow(isRetrying: false) {
                        Task { await model.reloadDownloads() }
                    }
                }
            }
        }
    }

    // MARK: - Data section

    @ViewBuilder
    private var dataSection: some View {
        if let model = settingsModel {
            Section("Data") {
                Button {
                    Task { await model.requestExport() }
                } label: {
                    HStack {
                        Label("Export My Data", systemImage: "square.and.arrow.up")
                            .foregroundStyle(Color.cfLabel)
                        Spacer()
                        if model.isDangerousOperationInProgress {
                            ProgressView().scaleEffect(0.8)
                        }
                    }
                }
                .disabled(model.isDangerousOperationInProgress)
                .accessibilityLabel("Export my ChapterFlow data")
                .accessibilityHint("Downloads a JSON file with all your account data")
            }
        }
    }

    // MARK: - About section

    private var aboutSection: some View {
        Section("About") {
            LabeledContent("Version", value: appVersion)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("App version: \(appVersion)")

            if whatsNewModel.displayRelease != nil {
                Button {
                    showWhatsNew = true
                } label: {
                    HStack {
                        Label("What's New", systemImage: "sparkles")
                            .foregroundStyle(Color.cfLabel)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.cfCaption)
                            .foregroundStyle(Color.cfTertiaryLabel)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("What's New")
                .accessibilityHint("Shows the latest features in this release")
            }
        }
    }

    // MARK: - Danger zone section

    @ViewBuilder
    private var dangerZoneSection: some View {
        if let model = settingsModel {
            Section {
                Button(role: .destructive) {
                    model.showDeactivateConfirm = true
                } label: {
                    Label("Deactivate Account", systemImage: "pause.circle")
                }
                .disabled(model.isDangerousOperationInProgress)
                .accessibilityLabel("Deactivate account")
                .accessibilityHint("Pauses your account and signs you out. Sign in again to reactivate it.")

                Button(role: .destructive) {
                    model.showDeleteConfirm = true
                } label: {
                    Label("Delete Account", systemImage: "trash")
                }
                .disabled(model.isDangerousOperationInProgress)
                .accessibilityLabel("Delete account permanently")
                .accessibilityHint("Opens a confirmation screen that shows what you would lose")
            } header: {
                Text("Danger Zone")
            } footer: {
                Text("""
                Deactivating is reversible. Deleting is not: it closes the \
                account for good and clears this device.
                """)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Sign Out section

    @ViewBuilder
    private var signOutSection: some View {
        if onSignOut != nil {
            Section {
                Button(role: .destructive) {
                    Task { await onSignOut?() }
                } label: {
                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .accessibilityLabel("Sign out of ChapterFlow")
            }
        }
    }
}
