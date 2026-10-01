import SwiftUI
import DesignSystem

/// A sheet for editing the reader's display name.
///
/// Save calls ``ProfileModel/saveDisplayName()``, which sends
/// `PATCH /book/me/profile`. The sheet closes only when the server confirmed
/// the name it stored; any other outcome keeps the editor open with the reason
/// (a 400 shows the server's own message). The field holds at most
/// ``ProfileModel/displayNameLimit`` characters, what the route keeps.
public struct EditProfileView: View {

    @Bindable private var model: ProfileModel
    @Environment(\.dismiss) private var dismiss

    public init(model: ProfileModel) {
        self.model = model
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Display name", text: cappedName)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Display name")
                } header: {
                    Text("Display Name")
                } footer: {
                    VStack(alignment: .leading, spacing: .cfSpacing4) {
                        Text("This is how your name appears to reading partners.")
                        Text("Up to 80 characters.")
                    }
                    .font(.cf(.caption))
                }

                if let error = model.saveError {
                    Section {
                        Text(error)
                            .font(.cf(.footnote))
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Edit Profile")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            if await model.saveDisplayName() {
                                dismiss()
                            }
                        }
                    }
                    .disabled(model.isSaving || model.editDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .overlay {
                        if model.isSaving {
                            ProgressView().scaleEffect(0.8)
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    /// The editor's text, cut to what the route stores as the reader types.
    private var cappedName: Binding<String> {
        Binding(
            get: { model.editDisplayName },
            set: { model.editDisplayName = ProfileModel.cappedDisplayName($0) }
        )
    }
}

// MARK: - Preview

#if DEBUG
#Preview("EditProfileView") {
    let model = ProfileModel(repository: FakeSocialRepository.loaded)
    model.editDisplayName = "Alice Reader"

    return EditProfileView(model: model)
}
#endif
