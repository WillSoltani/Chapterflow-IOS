import SwiftUI
import DesignSystem
import CoreKit

/// What a reading partner can see: the reader's streak and books-finished
/// count, the two partner-visibility settings the server stores
/// (`settings.privacy.publicProfile`).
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
                subtitle: "Partners can see your current streak",
                systemImage: "flame",
                isOn: Binding(
                    get: { model.visibility?.showStreak ?? false },
                    set: { isOn in Task { await model.setShowStreak(isOn) } }
                )
            )
            privacyToggle(
                title: "Show Books Finished",
                subtitle: "Partners can see how many books you've completed",
                systemImage: "books.vertical",
                isOn: Binding(
                    get: { model.visibility?.showBooksFinished ?? false },
                    set: { isOn in Task { await model.setShowBooksFinished(isOn) } }
                )
            )
        } header: {
            Text("What Partners Can See")
        } footer: {
            Text("These settings control what a reading partner sees on your public profile. All fields are hidden by default.")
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

    // MARK: - Components

    private func privacyToggle(
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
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
