import SwiftUI
import DesignSystem
import CoreKit

/// The reading-partners list screen.
///
/// Shows active partners, pending invites, and expired invites in grouped sections.
/// Toolbar button opens ``InvitePairView``. Tapping a row navigates to
/// ``PairDetailView``. An "Enter Code" button opens ``AcceptInviteView``.
public struct PairsView: View {

    @State private var model: PairsModel
    // Stored separately so we can pass it to InvitePairView without extracting from model.
    private let repository: any SocialRepository

    @State private var showInvite = false
    @State private var showEnterCode = false

    /// The drain that settles a report or a block runs outside this screen and
    /// finishes without telling it. Coming back to the foreground is the moment
    /// to ask again — otherwise a report stays `queued` on screen forever, and a
    /// refusal is never seen at all.
    @Environment(\.scenePhase) private var scenePhase

    /// When non-empty, show the AcceptInviteView sheet pre-filled with this code.
    /// Used by the deep-link path from ``ProfileView``.
    @Binding private var pendingAcceptCode: String

    public init(
        repository: any SocialRepository,
        pendingAcceptCode: Binding<String> = .constant("")
    ) {
        self.repository = repository
        _model = State(initialValue: PairsModel(repository: repository))
        _pendingAcceptCode = pendingAcceptCode
    }

    public var body: some View {
        content
            .navigationTitle("Reading Partners")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
            .toolbar { toolbarContent }
            .refreshable { await model.load() }
            .task { await model.load() }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await model.refreshSafetyState() }
            }
            .sheet(isPresented: $showInvite) {
                NavigationStack {
                    InvitePairView(repository: repository)
                }
            }
            // An accept changes who the partner is; the list re-reads when the
            // accept screen closes, so a confirmation that could not name the
            // partner is followed by a list that can (invariant 10).
            .sheet(isPresented: $showEnterCode, onDismiss: { Task { await model.load() } }) {
                NavigationStack {
                    AcceptInviteView(model: model, initialCode: "")
                }
            }
            .sheet(isPresented: showPendingCodeSheet, onDismiss: { Task { await model.load() } }) {
                NavigationStack {
                    AcceptInviteView(model: model, initialCode: pendingAcceptCode)
                        .onDisappear { pendingAcceptCode = "" }
                }
            }
            .sheet(item: $model.reportTarget) { pair in
                ReportView(
                    displayName: pair.partnerDisplayName,
                    errorMessage: model.safetyError,
                    onSubmit: { reason, details in
                        await model.report(
                            partnerId: pair.partnerId, reason: reason, details: details
                        )
                    },
                    onCancel: { model.reportTarget = nil; model.dismissSafetyError() }
                )
            }
            // The block sheet is the surface that must answer for a failed block:
            // it stays open and says so. Nothing else on this screen renders
            // `safetyError`, so handing it to the sheet is what makes the error
            // reachable at all.
            .sheet(item: $model.blockTarget) { pair in
                BlockConfirmationView(
                    displayName: pair.partnerDisplayName,
                    errorMessage: model.safetyError,
                    isLoading: model.isSubmittingBlock,
                    onBlock: {
                        Task {
                            await model.block(
                                partnerId: pair.partnerId,
                                displayName: pair.partnerDisplayName
                            )
                        }
                    },
                    onCancel: { model.blockTarget = nil; model.dismissSafetyError() }
                )
            }
    }

    // MARK: - Pending deep-link sheet binding

    private var showPendingCodeSheet: Binding<Bool> {
        Binding(
            get: { !pendingAcceptCode.isEmpty },
            set: { if !$0 { pendingAcceptCode = "" } }
        )
    }

    // MARK: - Content states

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle where model.pairs.isEmpty,
             .loading where model.pairs.isEmpty:
            loadingSkeleton
        case .error(let message):
            errorView(message)
        default:
            loadedList
        }
    }

    // MARK: - The account-wide report banner

    /// Whether the account-wide banner is on screen for a given delivery state.
    ///
    /// A function of the state rather than a property, so the rule can be
    /// asserted without a rendered view: this banner had no way off the screen
    /// at all, and a test has to be able to prove the answer moves.
    static func showsReportBanner(_ state: SafetyDeliveryState) -> Bool {
        state != .unknown
    }

    /// The banner, with the dismissal it lacked.
    ///
    /// It speaks for the account's most recent report whoever it named — which
    /// is deliberate, so an outcome is reachable after the screen that filed it
    /// is gone, and is exactly why it needs a way out: without one it is pinned
    /// here from the first report a user ever files until the account ends,
    /// possibly about somebody who is not a partner.
    private var reportBanner: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            SafetyDeliveryBanner(
                state: model.lastReportState,
                subject: "Report",
                onRetry: { Task { await model.retryLastReport() } }
            )
            Button("Dismiss") {
                Task { await model.dismissLastReport() }
            }
            .buttonStyle(.plain)
            .font(.cfSubheadline)
            .foregroundStyle(Color.cfAccent)
            .frame(minHeight: 44, alignment: .leading)
            .accessibilityLabel("Dismiss this report update")
            .accessibilityHint("Stops it from showing at the top of Reading Partners.")
        }
    }

    // MARK: - Loaded list

    private var loadedList: some View {
        List {
            if let notice = model.loadNotice {
                Section {
                    loadNoticeBanner(notice)
                }
            }

            if Self.showsReportBanner(model.lastReportState) {
                Section {
                    reportBanner
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }

            if model.activePairs.isEmpty && model.pendingPairs.isEmpty && model.expiredPairs.isEmpty {
                emptySection
            } else {
                if !model.activePairs.isEmpty {
                    Section("Active") {
                        ForEach(model.activePairs) { pair in
                            pairRow(pair)
                        }
                    }
                }
                if !model.pendingPairs.isEmpty {
                    Section("Pending") {
                        ForEach(model.pendingPairs) { pair in
                            pairRow(pair)
                        }
                    }
                }
                if !model.expiredPairs.isEmpty {
                    Section("Expired") {
                        ForEach(model.expiredPairs) { pair in
                            pairRow(pair)
                        }
                    }
                }
            }

            Section {
                Button {
                    showEnterCode = true
                } label: {
                    Label("Enter Invite Code", systemImage: "keyboard")
                        .foregroundStyle(Color.cfAccent)
                }
                .accessibilityLabel("Enter an invite code manually")
            }
        }
#if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
    }

    // MARK: - Load notice

    /// Non-blocking: a refresh failed, and the partners already loaded stay on
    /// screen (CR1-thin-feature-correctness-14).
    private func loadNoticeBanner(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            Text("Your reading partners couldn't be refreshed. Pull down to try again.")
                .font(.cf(.subhead))
                .foregroundStyle(Color.cfLabel)
            Text(reason)
                .font(.cf(.caption))
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Pair row

    /// The streak a row states: the server's `partner.currentStreak`, "Hidden
    /// by your partner" when their `showStreak` toggle is off, or a dash while
    /// it is unknown (``ReadingPair/streakFigure``, V1-05). Internal for tests.
    static func streakText(for pair: ReadingPair) -> String {
        pair.streakFigure.statedText { $0.formatted() } ?? PartnerFigureCopy.unknown
    }

    private func pairRow(_ pair: ReadingPair) -> some View {
        NavigationLink {
            PairDetailView(pair: pair, model: model)
        } label: {
            HStack(spacing: .cfSpacing12) {
                AvatarView(
                    avatarUrl: pair.partnerAvatarUrl,
                    avatarEmoji: pair.partnerAvatarEmoji,
                    initials: pair.initials,
                    equippedFrame: nil,
                    size: 44
                )

                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text(pair.partnerDisplayName ?? "Reading Partner")
                        .font(.cfBody)
                        .foregroundStyle(Color.cfLabel)

                    HStack(spacing: .cfSpacing8) {
                        Label(Self.streakText(for: pair), systemImage: "flame.fill")
                            .font(.cfCaption)
                            .foregroundStyle(Color.cfSecondaryLabel)

                        statusPill(pair.status)
                    }
                }

                Spacer()
            }
            .padding(.vertical, .cfSpacing4)
        }
        .accessibilityLabel(Self.rowAccessibilityLabel(pair))
        // A surface that renders another person's name and activity must offer a
        // remedy for it. Swipe reaches it one-handed; the context menu is the
        // discoverable and VoiceOver-reachable path to the same two actions.
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { model.blockTarget = pair } label: {
                Label("Block", systemImage: "hand.raised")
            }
            Button { model.reportTarget = pair } label: {
                Label("Report", systemImage: "flag")
            }
            .tint(.orange)
        }
        .contextMenu {
            Button(role: .destructive) { model.blockTarget = pair } label: {
                Label("Block \(pair.partnerDisplayName ?? "Partner")", systemImage: "hand.raised")
            }
            Button { model.reportTarget = pair } label: {
                Label("Report \(pair.partnerDisplayName ?? "Partner")", systemImage: "flag")
            }
        }
        .accessibilityActions {
            Button("Block") { model.blockTarget = pair }
            Button("Report") { model.reportTarget = pair }
        }
    }

    /// What VoiceOver reads for a row: the streak as ``streakText(for:)``
    /// states it, never 0 for a hidden or unknown streak. Internal for tests.
    static func rowAccessibilityLabel(_ pair: ReadingPair) -> String {
        let name = pair.partnerDisplayName ?? String(localized: "Partner")
        switch pair.streakFigure {
        case .shown(let streak):
            return String(localized: "\(name), streak \(streak), \(pair.status.displayLabel)")
        case .hiddenByPartner:
            return String(localized: "\(name), streak: \(PartnerFigureCopy.hidden), \(pair.status.displayLabel)")
        case .unknown:
            return String(localized: "\(name), streak not available, \(pair.status.displayLabel)")
        }
    }

    private func statusPill(_ status: PairStatus) -> some View {
        let (label, color): (String, Color) = switch status {
        case .active:       ("Active", .green)
        case .pending:      ("Pending", Color.cfSecondaryLabel)
        case .expired:      ("Expired", .red)
        case .unknown:      ("Unknown", Color.cfSecondaryLabel)
        }
        return Text(label)
            .font(.cfCaption2)
            .padding(.horizontal, .cfSpacing4)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    // MARK: - Empty state

    /// What an empty-because-blocked list says, and where it sends the user.
    ///
    /// A function so the sentence can be asserted without rendering: it named a
    /// screen the user could no longer reach, which is exactly the kind of
    /// mistake that reads as harmless and leaves a safety control one-way.
    static func hiddenByBlockMessage(count: Int) -> String {
        let who = count == 1 ? "One partner is" : "\(count) partners are"
        return "\(who) hidden because you blocked them. "
            + "You can unblock them below, or from Settings › Blocked People."
    }

    /// The two empty states live in ``PairsEmptyStateView`` so they can be
    /// rendered side by side and proved to not look alike (WP-SNAPSHOT-01).
    private var emptySection: some View {
        PairsEmptyStateView(
            hiddenByBlockCount: model.hiddenByBlockCount,
            repository: repository
        ) {
            showInvite = true
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                showInvite = true
            } label: {
                Image(systemName: "person.badge.plus")
            }
            .accessibilityLabel("Invite a reading partner")
        }
    }

    // MARK: - Loading skeleton

    private var loadingSkeleton: some View {
        List {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: .cfSpacing12) {
                    Circle()
                        .fill(Color.cfFill)
                        .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: .cfSpacing4) {
                        RoundedRectangle(cornerRadius: .cfRadius4)
                            .fill(Color.cfFill)
                            .frame(width: 120, height: 16)
                        RoundedRectangle(cornerRadius: .cfRadius4)
                            .fill(Color.cfFill)
                            .frame(width: 70, height: 12)
                    }
                    Spacer()
                }
                .padding(.vertical, .cfSpacing4)
                .listRowBackground(Color.cfGroupedBackground)
            }
        }
#if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
    }

    // MARK: - Error state

    private func errorView(_ message: String) -> some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "person.2.slash")
                .font(.cfLargeTitle)
                .foregroundStyle(Color.cfSecondaryLabel)
            Text(message)
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
            Button("Try Again") {
                Task { await model.load() }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Previews

#if DEBUG
#Preview("PairsView — with partners") {
    NavigationStack {
        PairsView(repository: FakeSocialRepository.withPairs)
    }
}

#Preview("PairsView — empty") {
    NavigationStack {
        PairsView(repository: FakeSocialRepository.loaded)
    }
}

#Preview("PairsView — dark") {
    NavigationStack {
        PairsView(repository: FakeSocialRepository.withPairs)
    }
    .preferredColorScheme(.dark)
}

#Preview("PairsView — XXL text") {
    NavigationStack {
        PairsView(repository: FakeSocialRepository.withPairs)
    }
    .dynamicTypeSize(.accessibility3)
}
#endif
