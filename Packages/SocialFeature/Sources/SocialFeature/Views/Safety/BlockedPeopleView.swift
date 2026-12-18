import SwiftUI
import DesignSystem

/// The blocked-people list — where a block can be seen, understood, and undone.
///
/// Reachable from Settings › Privacy & Legal and from the Reading Partners
/// empty state, both of which are reachable with every blocked person filtered
/// out of every other surface. That is the whole point of it: blocking is
/// offered by a swipe, a context menu, an accessibility action and a toolbar
/// menu, and until this screen existed the only Unblock in the app lived on a
/// partner's detail screen — behind the very list the block removes them from.
///
/// Every state is defined (G-3): reading, a list, an empty list that says the
/// user has blocked nobody rather than that something went wrong, an offline
/// note that does not pretend the list was just checked, per-person delivery
/// state including work the server refused, a retry that re-arms held work, and
/// a confirmation before somebody is let back in.
public struct BlockedPeopleView: View {

    @State private var model: BlockedPeopleModel
    @Environment(\.scenePhase) private var scenePhase

    public init(repository: any SocialRepository) {
        _model = State(initialValue: BlockedPeopleModel(repository: repository))
    }

    public var body: some View {
        content
            .navigationTitle("Blocked People")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task { await model.load() }
            .refreshable { await model.load() }
            // The drain that settles a block or an unblock runs elsewhere and
            // finishes without telling this screen.
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await model.refresh() }
            }
            .alert(
                "Unblock \(model.unblockTarget?.title ?? "this person")?",
                isPresented: unblockConfirmation,
                presenting: model.unblockTarget
            ) { person in
                Button("Unblock", role: .destructive) {
                    Task { await model.unblock(person) }
                }
                Button("Cancel", role: .cancel) { model.unblockTarget = nil }
            } message: { _ in
                Text(
                    "They'll be able to pair with you, nudge you, and see your progress again. "
                        + "You can block them again at any time."
                )
            }
            .alert("Couldn't unblock", isPresented: errorAlert) {
                Button("OK", role: .cancel) { model.dismissError() }
            } message: {
                Text(model.errorMessage ?? "")
            }
    }

    // MARK: - Bindings

    private var unblockConfirmation: Binding<Bool> {
        Binding(
            get: { model.unblockTarget != nil },
            set: { if !$0 { model.unblockTarget = nil } }
        )
    }

    private var errorAlert: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.dismissError() } }
        )
    }

    // MARK: - States

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle, .loading:
            loadingState
        case .loaded:
            list
        }
    }

    private var loadingState: some View {
        CFInlineStateView(
            state: CFInlineState(
                kind: .loading,
                title: "Checking your blocked list",
                message: "Reading what's saved on this device."
            )
        )
        .padding(.cfSpacing16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var list: some View {
        List {
            if model.isServerUnreachable {
                Section {
                    CFInlineStateView(
                        state: CFInlineState(
                            kind: .offline,
                            title: "Showing what's saved here",
                            message: """
                            We couldn't reach the server, so this list may not \
                            include blocks you made on another device.
                            """
                        ),
                        retryAction: CFInlineRetryAction("Try Again") {
                            Task { await model.load() }
                        }
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }

            if model.showsEmptyState {
                emptySection
            } else {
                Section {
                    ForEach(model.people) { person in
                        row(person)
                    }
                } header: {
                    Text("Blocked")
                } footer: {
                    Text(
                        "Blocked people can't pair with you, nudge you, or see your progress, "
                            + "and they're hidden from your Reading Partners."
                    )
                }
            }
        }
#if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
    }

    /// Empty because nobody is blocked — said plainly, and never while the list
    /// is still being read.
    private var emptySection: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "hand.raised.slash")
                .font(.cf(.display))
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            VStack(spacing: .cfSpacing8) {
                Text("You haven't blocked anyone")
                    .font(.cf(.headline))
                    .foregroundStyle(Color.cfLabel)
                Text(
                    "If someone bothers you, block them from their partner card or profile. "
                        + "They'll appear here, and you can unblock them at any time."
                )
                .font(.cf(.body))
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
            }
        }
        .padding(.vertical, .cfSpacing32)
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Row

    private func row(_ person: BlockedPerson) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            HStack(alignment: .top, spacing: .cfSpacing12) {
                Image(systemName: person.isBlocked ? "hand.raised.fill" : "arrow.uturn.backward")
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text(person.title)
                        .font(.cf(.body))
                        .foregroundStyle(Color.cfLabel)
                    // Status is carried by words and a symbol, never by colour.
                    Text(person.statusTitle)
                        .font(.cf(.subhead).weight(.medium))
                        .foregroundStyle(Color.cfLabel)
                    Text(person.statusDetail)
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                    if let blockedAt = person.blockedAt {
                        Text("Blocked \(blockedAt.formatted(date: .abbreviated, time: .omitted))")
                            .font(.cf(.caption))
                            .foregroundStyle(Color.cfTertiaryLabel)
                    }
                }

                Spacer(minLength: 0)

                if model.busyUserId == person.userId {
                    ProgressView()
                        .accessibilityLabel("Working")
                }
            }

            HStack(spacing: .cfSpacing16) {
                if person.offersUnblock {
                    Button("Unblock") { model.unblockTarget = person }
                        .buttonStyle(.plain)
                        .font(.cf(.subhead).weight(.medium))
                        .foregroundStyle(Color.cfAccent)
                        .frame(minHeight: 44, alignment: .leading)
                        .accessibilityLabel("Unblock \(person.title)")
                        .accessibilityHint("Asks you to confirm first.")
                }
                if person.offersRetry {
                    Button("Try Again") { Task { await model.retry(person) } }
                        .buttonStyle(.plain)
                        .font(.cf(.subhead).weight(.medium))
                        .foregroundStyle(Color.cfAccent)
                        .frame(minHeight: 44, alignment: .leading)
                        .accessibilityLabel("Send this again for \(person.title)")
                }
            }
            .disabled(model.busyUserId != nil)
        }
        .padding(.vertical, .cfSpacing4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(person.accessibilityDescription)
    }
}

// MARK: - Previews

#if DEBUG
private func blockedPreviewRepository() -> FakeSocialRepository {
    FakeSocialRepository(
        blockedUserIds: ["partner-1", "partner-2"],
        blockedPersonNames: ["partner-1": "Alex Rivera"]
    )
}

#Preview("Blocked people — with blocks") {
    NavigationStack {
        BlockedPeopleView(repository: blockedPreviewRepository())
    }
}

#Preview("Blocked people — nobody blocked") {
    NavigationStack {
        BlockedPeopleView(repository: FakeSocialRepository())
    }
}

#Preview("Blocked people — dark") {
    NavigationStack {
        BlockedPeopleView(repository: blockedPreviewRepository())
    }
    .preferredColorScheme(.dark)
}

#Preview("Blocked people — XXL text") {
    NavigationStack {
        BlockedPeopleView(repository: blockedPreviewRepository())
    }
    .dynamicTypeSize(.accessibility3)
}
#endif
