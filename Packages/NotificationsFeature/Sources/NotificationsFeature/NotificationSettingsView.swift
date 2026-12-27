import SwiftUI
import DesignSystem
import Persistence

/// Full-screen notification preferences editor.
///
/// Shows only what the server confirmed (plus this device's retained, not yet
/// synced changes, which it labels as such). Until the server's values load it
/// renders no editable control; a failed load offers Retry. Each row's copy says
/// what the server, or this device, does with that key.
public struct NotificationSettingsView: View {

    @State private var model: NotificationSettingsModel

    public init(model: NotificationSettingsModel) {
        _model = State(initialValue: model)
    }

    public var body: some View {
        Form {
            permissionSection
            if case .failed(let failure) = model.loadState {
                loadFailedSection(failure)
            }
            if let prefs = model.preferences {
                syncStatusSection
                channelSection(prefs)
                remindersSection(prefs)
                quietHoursSection(prefs)
                alertsSection(prefs)
                digestSection(prefs)
                announcementsSection(prefs)
            }
        }
        .navigationTitle("Notification Settings")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .overlay {
            if model.isLoading && model.preferences == nil {
                ProgressView()
                    .accessibilityLabel("Loading notification settings")
            }
        }
        .task { await model.onAppear() }
        #if canImport(UIKit)
        .onReceive(
            NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
        ) { _ in
            Task { await model.onForeground() }
        }
        #endif
    }

    // MARK: - Permission section

    private var permissionSection: some View {
        Section {
            HStack {
                Label(permissionLabel, systemImage: permissionIcon)
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Text(permissionLabel)
                    .font(.cf(.subhead))
                    .foregroundStyle(permissionColor)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Push permission status: \(permissionLabel)")

            if model.offersPermissionRequest {
                Button {
                    Task { await model.requestPermission() }
                } label: {
                    Label("Turn On Notifications", systemImage: "bell.badge")
                        .foregroundStyle(Color.cfAccent)
                        .cfTapTarget()
                }
                .accessibilityLabel("Turn On Notifications")
            }

            if model.permissionStatus == .denied {
                Button {
                    model.openSystemNotificationSettings()
                } label: {
                    Label("Enable in iOS Settings", systemImage: "arrow.up.right")
                        .foregroundStyle(Color.cfAccent)
                }
                .accessibilityLabel("Open iOS Settings to enable push notifications")
                .accessibilityHint("Opens the Settings app")
            }
        } header: {
            Text("iOS Permission")
        } footer: {
            if model.permissionStatus == .denied {
                Text("ChapterFlow can't send notifications until you enable permission in iOS Settings.")
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
            } else if model.permissionStatus == .provisional {
                Text("Notifications are delivered quietly until you allow them from a banner.")
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
        }
    }

    // MARK: - Load failure (preferences unknown: no editable control)

    private func loadFailedSection(_ failure: NotificationSettingsModel.Failure) -> some View {
        Section {
            VStack(alignment: .leading, spacing: .cfSpacing8) {
                Label("Couldn't load your notification settings", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color.cfLabel)
                Text(failure.message)
                    .font(.cf(.footnote))
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
            .accessibilityElement(children: .combine)

            retryButton("Retry loading notification settings")
        }
    }

    // MARK: - Sync status

    @ViewBuilder
    private var syncStatusSection: some View {
        switch model.syncState {
        case .synced:
            EmptyView()
        case .sending:
            Section {
                HStack(spacing: .cfSpacing8) {
                    ProgressView()
                        .accessibilityHidden(true)
                    Text("Saved on this device, not yet synced.")
                        .font(.cf(.footnote))
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
                .accessibilityElement(children: .combine)
            }
        case .pendingRetry(let failure):
            Section {
                statusLine(
                    systemImage: "icloud.slash",
                    text: "Saved on this device, not yet synced.",
                    detail: failure?.message
                )
                retryButton("Retry syncing notification settings")
            }
        case .rejected(let failure):
            Section {
                statusLine(
                    systemImage: "exclamationmark.triangle",
                    text: "ChapterFlow's server rejected this change.",
                    detail: failure.message
                )
                retryButton("Send the rejected notification change again")
                Button(role: .destructive) {
                    Task { await model.discardPendingChanges() }
                } label: {
                    Label("Discard Change", systemImage: "arrow.uturn.backward")
                }
                .accessibilityLabel("Discard the rejected change and reload your saved settings")
            }
        case .notStored(let failure):
            Section {
                statusLine(
                    systemImage: "exclamationmark.triangle",
                    text: "This change wasn't saved.",
                    detail: failure.message
                )
            }
        }
    }

    /// Every Retry on this screen: the model's one retry (reload after a failed
    /// load, otherwise re-send the retained change).
    private func retryButton(_ accessibilityLabel: LocalizedStringKey) -> some View {
        Button {
            Task { await model.retry() }
        } label: {
            Label("Retry", systemImage: "arrow.clockwise")
                .foregroundStyle(Color.cfAccent)
        }
        .accessibilityLabel(Text(accessibilityLabel))
    }

    private func statusLine(systemImage: String, text: LocalizedStringKey, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: .cfSpacing8) {
            Image(systemName: systemImage)
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text(text)
                    .font(.cf(.footnote))
                    .foregroundStyle(Color.cfLabel)
                if let detail {
                    Text(detail)
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Channel section

    private func channelSection(_ prefs: NotificationPreferences) -> some View {
        Section {
            Toggle(isOn: Binding(
                get: { prefs.channels.push },
                set: { val in model.update { $0.channels.push = val } }
            )) {
                Label("Push Notifications", systemImage: "bell.fill")
            }
            .toggleStyle(NotificationSwitchRowStyle())
            .accessibilityLabel("Push notifications \(prefs.channels.push ? "on" : "off")")

            Toggle(isOn: Binding(
                get: { prefs.channels.email },
                set: { val in model.update { $0.channels.email = val } }
            )) {
                Label("Email Notifications", systemImage: "envelope.fill")
            }
            .toggleStyle(NotificationSwitchRowStyle())
            .accessibilityLabel("Email notifications \(prefs.channels.email ? "on" : "off")")
        } header: {
            Text("Delivery Channels")
        } footer: {
            Text("Push covers every push ChapterFlow's server sends to your devices. Email covers every reminder, streak, digest and celebration email.")
                .font(.cf(.caption))
                .foregroundStyle(Color.cfSecondaryLabel)
        }
    }

    // MARK: - Reminders section

    private func remindersSection(_ prefs: NotificationPreferences) -> some View {
        Section {
            Toggle(isOn: Binding(
                get: { prefs.readingReminderEnabled },
                set: { val in model.update { $0.readingReminderEnabled = val } }
            )) {
                Label("Daily Reading Reminder", systemImage: "book.fill")
            }
            .toggleStyle(NotificationSwitchRowStyle())
            .accessibilityLabel("Daily reading reminder \(prefs.readingReminderEnabled ? "on" : "off")")

            if prefs.readingReminderEnabled {
                reminderTimePicker(timeString: prefs.reminderTimeLocal)
            }

            Toggle(isOn: Binding(
                get: { prefs.streakReminderEnabled },
                set: { val in model.update { $0.streakReminderEnabled = val } }
            )) {
                Label("Streak At-Risk Reminder", systemImage: "flame.fill")
            }
            .toggleStyle(NotificationSwitchRowStyle())
            .accessibilityLabel("Streak reminder \(prefs.streakReminderEnabled ? "on" : "off")")

            Toggle(isOn: Binding(
                get: { prefs.reviewReminderEnabled },
                set: { val in model.update { $0.reviewReminderEnabled = val } }
            )) {
                VStack(alignment: .leading, spacing: .cfSpacing2) {
                    Label("Review Reminders", systemImage: "rectangle.stack.fill")
                    Text("On this device only")
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
            }
            .toggleStyle(NotificationSwitchRowStyle())
            .accessibilityLabel("Review reminders on this device \(prefs.reviewReminderEnabled ? "on" : "off")")
        } header: {
            Text("Reminders")
        } footer: {
            // The local scheduler adds a request only with authorized or
            // provisional permission (`SystemNotificationSchedulingCenter.isAuthorized`).
            if model.permissionStatus != .authorized, model.permissionStatus != .provisional {
                Text("Reminders need notification permission. None are scheduled on this device until you allow notifications.")
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
        }
    }

    private func reminderTimePicker(timeString currentTime: String) -> some View {
        let binding = Binding<Date>(
            get: { date(from: currentTime) },
            set: { newDate in
                let str = formatTime(from: newDate)
                model.update { $0.reminderTimeLocal = str }
            }
        )
        return DatePicker(
            "Reminder Time",
            selection: binding,
            displayedComponents: .hourAndMinute
        )
        .accessibilityLabel("Daily reminder time")
    }

    // MARK: - Quiet hours section

    private func quietHoursSection(_ prefs: NotificationPreferences) -> some View {
        Section {
            Toggle(isOn: Binding(
                get: { prefs.quietHoursEnabled },
                set: { val in model.update { $0.quietHoursEnabled = val } }
            )) {
                Label("Quiet Hours", systemImage: "moon.fill")
            }
            .accessibilityLabel("Quiet hours \(prefs.quietHoursEnabled ? "on" : "off")")

            if prefs.quietHoursEnabled {
                DatePicker(
                    "Start",
                    selection: Binding(
                        get: { date(from: prefs.quietHoursStart ?? "") },
                        set: { newDate in model.update { prefs in prefs.quietHoursStart = formatTime(from: newDate) } }
                    ),
                    displayedComponents: .hourAndMinute
                )
                .accessibilityLabel("Quiet hours start time")

                DatePicker(
                    "End",
                    selection: Binding(
                        get: { date(from: prefs.quietHoursEnd ?? "") },
                        set: { newDate in model.update { prefs in prefs.quietHoursEnd = formatTime(from: newDate) } }
                    ),
                    displayedComponents: .hourAndMinute
                )
                .accessibilityLabel("Quiet hours end time")
            }
        } header: {
            Text("Quiet Hours")
        } footer: {
            if let notice = model.quietHoursNotice {
                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    ForEach(notice.footer, id: \.self) { Text($0) }
                }
                .font(.cf(.caption))
                .foregroundStyle(Color.cfSecondaryLabel)
            }
        }
    }

    // MARK: - Celebration emails (badgeCelebrationEnabled + achievementAlertsEnabled)

    private func alertsSection(_ prefs: NotificationPreferences) -> some View {
        Section {
            Toggle(isOn: Binding(
                get: { prefs.celebrationEmailsEnabled },
                set: { val in model.update { $0.celebrationEmailsEnabled = val } }
            )) {
                Label("Celebration Emails", systemImage: "star.fill")
            }
            .toggleStyle(NotificationSwitchRowStyle())
            .accessibilityLabel("Celebration emails \(prefs.celebrationEmailsEnabled ? "on" : "off")")
        } header: {
            Text("Achievements")
        } footer: {
            Text("Covers badge and commitment check-in emails. It doesn't change push notifications.")
                .font(.cf(.caption))
                .foregroundStyle(Color.cfSecondaryLabel)
        }
    }

    // MARK: - Digest section

    private func digestSection(_ prefs: NotificationPreferences) -> some View {
        Section("Weekly Summary") {
            Toggle(isOn: Binding(
                get: { prefs.weeklyDigestEnabled },
                set: { val in model.update { $0.weeklyDigestEnabled = val } }
            )) {
                Label("Weekly Reading Digest", systemImage: "chart.bar.fill")
            }
            .toggleStyle(NotificationSwitchRowStyle())
            .accessibilityLabel("Weekly digest \(prefs.weeklyDigestEnabled ? "on" : "off")")
        }
    }

    // MARK: - Announcements (marketingPush, OD-14)

    private func announcementsSection(_ prefs: NotificationPreferences) -> some View {
        Section {
            Toggle(isOn: Binding(
                get: { prefs.marketingPush },
                set: { val in model.update { $0.marketingPush = val } }
            )) {
                Label("Announcement Pushes", systemImage: "megaphone.fill")
            }
            .accessibilityLabel("Announcement pushes \(prefs.marketingPush ? "on" : "off")")
        } header: {
            Text("Announcements")
        } footer: {
            Text("Covers announcement pushes only, such as news about ChapterFlow. Off unless you turn it on.")
                .font(.cf(.caption))
                .foregroundStyle(Color.cfSecondaryLabel)
        }
    }

    // MARK: - Permission helpers

    private var permissionLabel: String {
        switch model.permissionStatus {
        case .authorized:       return "Allowed"
        case .provisional:      return "Provisional"
        case .denied:           return "Denied"
        case .notDetermined:    return "Not Set"
        case .ephemeral:        return "Ephemeral"
        }
    }

    private var permissionIcon: String {
        switch model.permissionStatus {
        case .authorized, .provisional, .ephemeral: return "bell.badge.fill"
        case .denied:                                return "bell.slash.fill"
        case .notDetermined:                         return "bell"
        }
    }

    private var permissionColor: Color {
        switch model.permissionStatus {
        case .authorized, .provisional, .ephemeral: return Color.cfAccent
        case .denied:                                return Color.orange
        case .notDetermined:                         return Color.cfSecondaryLabel
        }
    }

    // MARK: - Time conversion helpers

    private func date(from timeString: String) -> Date {
        let parts = timeString.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 else { return Date() }
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = parts[0]
        comps.minute = parts[1]
        return Calendar.current.date(from: comps) ?? Date()
    }

    private func formatTime(from date: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        let h = comps.hour ?? 20
        let m = comps.minute ?? 0
        return String(format: "%02d:%02d", h, m)
    }
}

/// Keeps the native switch layout and gives the preference a single, full-row
/// control. The inner switch supplies the appearance; the row owns activation.
private struct NotificationSwitchRowStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            Toggle(isOn: .constant(configuration.isOn)) { configuration.label }
                .toggleStyle(.switch)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .cfTapTarget()
        }
        .buttonStyle(.plain)
        // The label already lays out the full tap target. Keep the Form's
        // extra padding compact so the row does not grow twice.
        .listRowInsets(EdgeInsets(
            top: .cfSpacing8,
            leading: .cfSpacing16,
            bottom: .cfSpacing8,
            trailing: .cfSpacing16
        ))
        .accessibilityRepresentation {
            Button {
                configuration.isOn.toggle()
            } label: {
                configuration.label
                    .accessibilityElement(children: .combine)
                    .cfTapTarget()
            }
            .accessibilityRemoveTraits(.isButton)
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(configuration.isOn ? Text("On") : Text("Off"))
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Notification Settings — light") {
    NavigationStack {
        NotificationSettingsView(
            model: NotificationSettingsModel(
                repository: FakeNotificationPreferencesRepository(),
                authorizer: PreviewNotificationAuthorizer(),
                pendingStore: KeyValueStore()
            )
        )
    }
}

#Preview("Notification Settings — dark, permission denied") {
    let repo = FakeNotificationPreferencesRepository(
        preferences: NotificationPreferences(
            channels: .init(push: true, email: true),
            readingReminderEnabled: true,
            reminderTimeLocal: "20:00",
            streakReminderEnabled: false,
            badgeCelebrationEnabled: true,
            weeklyDigestEnabled: false
        )
    )
    let auth = PreviewNotificationAuthorizer(status: .denied)
    NavigationStack {
        NotificationSettingsView(
            model: NotificationSettingsModel(
                repository: repo,
                authorizer: auth,
                pendingStore: KeyValueStore()
            )
        )
    }
    .preferredColorScheme(.dark)
}

#Preview("Notification Settings — permission not set") {
    let model = NotificationSettingsModel(
        repository: FakeNotificationPreferencesRepository(),
        authorizer: PreviewNotificationAuthorizer(status: .notDetermined),
        pendingStore: KeyValueStore()
    )
    model.systemPermissionRequest = {}
    return NavigationStack { NotificationSettingsView(model: model) }
}

#Preview("Notification Settings — load failed") {
    let repo = FakeNotificationPreferencesRepository()
    repo.fetchError = .offline
    return NavigationStack {
        NotificationSettingsView(
            model: NotificationSettingsModel(
                repository: repo,
                authorizer: PreviewNotificationAuthorizer(),
                pendingStore: KeyValueStore()
            )
        )
    }
}

#Preview("Notification Settings — XXL text") {
    NavigationStack {
        NotificationSettingsView(
            model: NotificationSettingsModel(
                repository: FakeNotificationPreferencesRepository(),
                authorizer: PreviewNotificationAuthorizer(),
                pendingStore: KeyValueStore()
            )
        )
    }
    .dynamicTypeSize(.accessibility3)
}
#endif
