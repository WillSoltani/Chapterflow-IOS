import SwiftUI
import DesignSystem

// MARK: - Guest Settings (CL-171, OD-18)

/// The Settings tab for a guest: one way to create an account, the app's
/// appearance, the legal pages and About.
///
/// It holds no account-scoped object. There is no `SettingsModel`, no account
/// `AppPreferences` and no account context here, so it shows nothing an account
/// owns (subscription, reading sync, downloads, captures, sync, analytics
/// consent, data, danger zone, sign out). The appearance it shows is the
/// device-level value the root hands down (`EnvironmentValues.appAppearanceMode`).
public struct GuestSettingsView: View {
    private let onCreateAccount: () -> Void

    /// - Parameter onCreateAccount: routes to sign-up / sign-in.
    public init(onCreateAccount: @escaping () -> Void) {
        self.onCreateAccount = onCreateAccount
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button(action: onCreateAccount) {
                        Label("Create a Free Account", systemImage: "person.crop.circle.badge.plus")
                    }
                    .accessibilityIdentifier("guest-settings-create-account")
                    .accessibilityHint("Sign up or sign in to start reading")
                } footer: {
                    Text("An account lets you read chapters, take quizzes and keep your progress.")
                        .foregroundStyle(.secondary)
                }

                SettingsAppearanceSection()

                Section("Privacy & Legal") {
                    LegalLinkRows()
                }

                SettingsAboutSection()
            }
            .navigationTitle("Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
        }
    }
}

// MARK: - About (shared with signed-in Settings)

/// The app's version and build, read from the bundle.
struct AppVersionInfo: Equatable {
    let version: String
    let build: String

    static var current: AppVersionInfo {
        AppVersionInfo(
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—",
            build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        )
    }

    var display: String { "\(version) (\(build))" }
}

/// Version, What's New and the open-source licence acknowledgements, for
/// signed-in and guest Settings alike.
struct SettingsAboutSection: View {
    /// Drives the always-available "What's New" entry (P10.9).
    @State private var whatsNewModel = WhatsNewModel()
    @State private var showWhatsNew = false
    /// Presents the licences of every linked package (CR1-release-binary-hygiene-07).
    @State private var showAcknowledgements = false

    var body: some View {
        let appVersion = AppVersionInfo.current.display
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
                            .font(.cf(.caption))
                            .foregroundStyle(Color.cfTertiaryLabel)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("What's New")
                .accessibilityHint("Shows the latest features in this release")
            }

            Button {
                showAcknowledgements = true
            } label: {
                HStack {
                    Label("Acknowledgements", systemImage: "doc.text")
                        .foregroundStyle(Color.cfLabel)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfTertiaryLabel)
                }
                .frame(minHeight: .cfIconLarge)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Acknowledgements")
            .accessibilityHint("Shows the open-source licences of the packages ChapterFlow uses")
        }
        .sheet(isPresented: $showWhatsNew) {
            if let release = whatsNewModel.displayRelease {
                WhatsNewView(release: release)
            }
        }
        .sheet(isPresented: $showAcknowledgements) {
            AcknowledgementsView()
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Guest Settings") {
    GuestSettingsView(onCreateAccount: {})
        .environment(\.appAppearanceMode, .constant(.system))
}

#Preview("Guest Settings — dark, AX3") {
    GuestSettingsView(onCreateAccount: {})
        .environment(\.appAppearanceMode, .constant(.dark))
        .environment(\.colorScheme, .dark)
        .dynamicTypeSize(.accessibility3)
}
#endif
