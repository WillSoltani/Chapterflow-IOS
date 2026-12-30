import SwiftUI
import DesignSystem
import CoreKit

/// What a reading partner can see: the reader's streak and books, the two
/// partner-visibility settings the server stores
/// (`settings.privacy.publicProfile`). Under OD-33 they control the Reading
/// Partners screens (`GET /book/me/pairs`, V1-02) and the public profile
/// (`GET /book/users/{id}/profile`), and the copy says exactly that (V1-05).
///
/// Both start off. The screen shows what the server stored, reads it before
/// offering a toggle, and says so when it cannot (no defaulted switches). A
/// change is marked saved only once the server confirmed it
/// (``PrivacySettingsModel``).
public struct PrivacySettingsView: View {

    @State private var model: PrivacySettingsModel

    public init(repository: any SocialRepository) {
        _model = State(initialValue: PrivacySettingsModel(repository: repository))
    }

    public var body: some View {
        Form {
            switch model.loadState {
            case .loading:
                Section {
                    HStack(spacing: .cfSpacing12) {
                        ProgressView()
                        Text("Loading your privacy settings…")
                            .font(.cf(.body))
                            .foregroundStyle(Color.cfSecondaryLabel)
                    }
                }
            case .unavailable(let reason):
                unavailableSection(reason)
            case .loaded:
                profileVisibilitySection
            }
            if case .error(let msg) = model.saveState {
                Section {
                    Label(msg, systemImage: "exclamationmark.triangle")
                        .font(.cf(.footnote))
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Privacy")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .status) {
                saveIndicator
            }
        }
        .task { await model.load() }
    }

    // MARK: - Sections

    private var profileVisibilitySection: some View {
        Section {
            privacyToggle(
                title: "Show Reading Streak",
                subtitle: Copy.streakSubtitle,
                systemImage: "flame",
                isOn: Binding(
                    get: { model.visibility?.showStreak ?? false },
                    set: { isOn in Task { await model.setShowStreak(isOn) } }
                )
            )
            privacyToggle(
                title: "Show Books Finished",
                subtitle: Copy.booksSubtitle,
                systemImage: "books.vertical",
                isOn: Binding(
                    get: { model.visibility?.showBooksFinished ?? false },
                    set: { isOn in Task { await model.setShowBooksFinished(isOn) } }
                )
            )
        } header: {
            Text("What Partners Can See")
        } footer: {
            Text(Copy.footer)
                .font(.cf(.caption))
        }
    }

    /// The stored settings could not be read: no switch is drawn, because any
    /// position it showed would be a guess.
    private func unavailableSection(_ reason: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: .cfSpacing8) {
                Label("Your privacy settings couldn't be loaded.", systemImage: "exclamationmark.triangle")
                    .font(.cf(.body))
                    .foregroundStyle(Color.cfLabel)
                Text(reason)
                    .font(.cf(.footnote))
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
            Button("Try Again") {
                Task { await model.load() }
            }
        }
    }

    // MARK: - Copy

    /// What each toggle controls, word for word (V1-05, OD-33). A partner sees
    /// a figure whose toggle is off as "Not shared", never as 0.
    enum Copy {
        static let streakSubtitle = String(
            localized: "Your reading partner sees your streak and last active day on the Reading Partners screens, and your streak on your public profile."
        )
        static let booksSubtitle = String(
            localized: "Your reading partner sees how many books you're reading on the Reading Partners screens, and how many you've finished on your public profile."
        )
        static let footer = String(
            localized: "These settings control what your reading partner sees on the Reading Partners screens and on your public profile. When a setting is off, your partner doesn't see that information. Both settings are off by default."
        )
    }

    // MARK: - Components

    private func privacyToggle(
        title: LocalizedStringKey,
        subtitle: String,
        systemImage: String,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(isOn: isOn) {
            Label {
                VStack(alignment: .leading, spacing: .cfSpacing2) {
                    Text(title)
                        .font(.cf(.body))
                        .foregroundStyle(Color.cfLabel)
                    Text(subtitle)
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
            } icon: {
                Image(systemName: systemImage)
                    .foregroundStyle(Color.cfAccent)
            }
        }
        .accessibilityLabel(Text(title))
        .accessibilityHint(Text(subtitle))
    }

    @ViewBuilder
    private var saveIndicator: some View {
        switch model.saveState {
        case .saving:
            ProgressView()
                .scaleEffect(0.8)
        case .saved:
            Image(systemName: "checkmark")
                .font(.cf(.caption))
                .foregroundStyle(Color.cfAccent)
                .accessibilityLabel("Saved")
        case .idle, .error:
            EmptyView()
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("PrivacySettings — stored off") {
    NavigationStack {
        PrivacySettingsView(repository: FakeSocialRepository.loaded)
    }
}

#Preview("PrivacySettings — streak shared") {
    NavigationStack {
        PrivacySettingsView(
            repository: FakeSocialRepository(
                partnerVisibility: PartnerVisibility(showStreak: true, showBooksFinished: false)
            )
        )
    }
}

#Preview("PrivacySettings — unavailable") {
    NavigationStack {
        PrivacySettingsView(repository: FakeSocialRepository.errored)
    }
}

#Preview("PrivacySettings — dark mode") {
    NavigationStack {
        PrivacySettingsView(repository: FakeSocialRepository.loaded)
    }
    .preferredColorScheme(.dark)
}

#Preview("PrivacySettings — XXL text") {
    NavigationStack {
        PrivacySettingsView(repository: FakeSocialRepository.loaded)
    }
    .dynamicTypeSize(.accessibility3)
}
#endif
