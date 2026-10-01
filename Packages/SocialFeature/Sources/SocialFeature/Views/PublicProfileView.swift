import SwiftUI
import Models
import DesignSystem

/// Read-only profile view for a reading partner (another user).
///
/// Receives a `userId` and loads the public profile on appear. Its one entry
/// point is pair detail's "View profile" (``PartnerProfileEntry``, CL-115), so
/// only the viewer's active partner's id ever reaches the route.
///
/// It states only what `GET /book/users/{userId}/profile` sent: a figure the
/// owner hid (`null`) is absent, never 0, and the avatar is initials only:
/// `avatarUrl`, `avatarEmoji`, `equippedFrame` and `equippedTheme` are decoded
/// and never drawn (OD-30; always `null` in v1). A 403 reads "You can't view
/// this profile" and a 404 or 400 "Profile not available", never an empty
/// profile.
///
/// Safety features (P7.7): block/unblock and report are available via the toolbar
/// menu. Blocked users see a blocked-state banner instead of profile content.
///
/// **Privacy enforcement (P7.8):** Pass `privacySettings` to add client-side
/// enforcement on top of what the server already hid. When rendering your own
/// profile in "how others see me" mode, pass your own ``PrivacySettings``.
/// For a genuine partner profile, pass `nil` — rely on the server's nil values.
public struct PublicProfileView: View {

    @State private var model: PublicProfileModel

    /// Optional client-side privacy filter. When non-nil, any field the user has
    /// hidden is suppressed even if the server returned a value.
    private let privacySettings: PrivacySettings?

    /// A report or block filed here is settled by a drain this screen never
    /// observes, so every return to the foreground re-asks what became of it.
    @Environment(\.scenePhase) private var scenePhase

    public init(
        userId: String,
        repository: any SocialRepository,
        privacySettings: PrivacySettings? = nil
    ) {
        self.init(
            model: PublicProfileModel(userId: userId, repository: repository),
            privacySettings: privacySettings
        )
    }

    public init(model: PublicProfileModel, privacySettings: PrivacySettings? = nil) {
        _model = State(initialValue: model)
        self.privacySettings = privacySettings
    }

    public var body: some View {
        content
            .navigationTitle(model.profile?.displayName ?? "Profile")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    SafetyMenuButton(
                        displayName: model.profile?.displayName,
                        isBlocked: model.isBlocked,
                        isLoading: model.isSubmittingBlock,
                        onBlockTapped: { model.showBlockConfirmation = true },
                        onUnblockTapped: { Task { await model.unblockUser() } },
                        onReportTapped: { model.showReportSheet = true }
                    )
                }
            }
            // A failed block leaves this sheet open on purpose, so the sheet is
            // the thing that has to say why. The alert below cannot: it would be
            // asked to present from a view already presenting this sheet.
            .sheet(isPresented: $model.showBlockConfirmation) {
                BlockConfirmationView(
                    displayName: model.profile?.displayName,
                    errorMessage: model.safetyError,
                    isLoading: model.isSubmittingBlock,
                    onBlock: { Task { await model.blockUser() } },
                    onCancel: { model.showBlockConfirmation = false; model.dismissSafetyError() }
                )
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $model.showReportSheet) {
                ReportView(
                    displayName: model.profile?.displayName,
                    errorMessage: model.safetyError,
                    onSubmit: { reason, details in
                        await model.submitReport(reason: reason, details: details)
                    },
                    onCancel: { model.showReportSheet = false; model.dismissSafetyError() }
                )
            }
            .alert("Error", isPresented: Binding(
                get: { model.showsSafetyErrorAlert },
                set: { if !$0 { model.dismissSafetyError() } }
            )) {
                Button("OK") {}
            } message: {
                Text(model.safetyError ?? "")
            }
            .refreshable { await model.load() }
            .task { await model.load() }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await model.refreshSafetyState() }
            }
    }

    // MARK: - Content states

    @ViewBuilder
    private var content: some View {
        if model.isBlocked {
            blockedBanner
        } else {
            VStack(spacing: .cfSpacing8) {
                // Reporting someone does not hide them, so the outcome of the
                // report has to be visible on the profile it was filed from.
                SafetyDeliveryBanner(
                    state: model.reportState,
                    subject: "Report",
                    onRetry: { Task { await model.retryReport() } }
                )
                .padding(.horizontal, .cfSpacing16)

                Group {
                    switch model.phase {
                    case .idle where model.profile == nil,
                         .loading where model.profile == nil:
                        loadingSkeleton
                    case .forbidden, .unavailable:
                        refusalView(model.phase)
                    case .error(let message):
                        errorView(message)
                    default:
                        if let profile = model.profile {
                            loadedScrollView(profile: profile)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Blocked state

    private var blockedBanner: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "hand.raised.fill")
                .font(.cfLargeTitle)
                .foregroundStyle(Color.cfSecondaryLabel)
            Text("You've blocked this user")
                .font(.cfTitle3)
                .foregroundStyle(Color.cfLabel)
            Text("They can't pair with you, send nudges, or view your profile. You can unblock them using the menu above.")
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)

            // The block is already in force here whatever the server says; this
            // says what the SERVER has done with it, so "blocked everywhere" is
            // never implied before it is true. Retrying re-arms the refused row;
            // it never lifts the block, which stays in force either way.
            SafetyDeliveryBanner(
                state: model.blockState,
                subject: "Block",
                onRetry: { Task { await model.retryBlock() } }
            )
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.cfGroupedBackground)
    }

    // MARK: - Loaded state

    private func loadedScrollView(profile: PublicProfile) -> some View {
        ScrollView {
            PublicProfileCard(profile: profile, privacySettings: privacySettings)
                .padding(.horizontal, .cfSpacing16)
                .padding(.vertical, .cfSpacing24)
        }
        .background(Color.cfGroupedBackground)
    }

    /// One figure the profile states: always a value the server sent.
    struct Figure: Equatable {
        let icon: String
        let value: String
        let label: String
    }

    /// The figures the profile states, in order. The streak and books-finished
    /// figures appear only when the server sent them and the privacy settings
    /// (when given) allow them: a hidden figure is absent, never 0. Internal so
    /// a test can read exactly what is stated.
    static func figures(for profile: PublicProfile, honoring settings: PrivacySettings?) -> [Figure] {
        var figures: [Figure] = []
        if let streak = profile.visibleStreak(honoring: settings) {
            figures.append(Figure(icon: "🔥", value: "\(streak)", label: "Streak"))
        }
        if let books = profile.visibleBooksFinished(honoring: settings) {
            figures.append(Figure(icon: "📚", value: "\(books)", label: "Books"))
        }
        figures.append(Figure(icon: "🏅", value: "\(profile.badgeCount)", label: "Badges"))
        return figures
    }

    /// The tier badge's label, or `nil` for a tier the client does not
    /// recognise, which draws no badge rather than reading as "Reader".
    static func tierBadgeLabel(for tier: ProfileTier) -> String? {
        tier.isRecognised ? tier.displayLabel : nil
    }

    // MARK: - Loading skeleton

    private var loadingSkeleton: some View {
        ScrollView {
            VStack(spacing: .cfSpacing24) {
                VStack(spacing: .cfSpacing12) {
                    Circle()
                        .fill(Color.cfFill)
                        .frame(width: 84, height: 84)
                    RoundedRectangle(cornerRadius: .cfRadius8)
                        .fill(Color.cfFill)
                        .frame(width: 140, height: 22)
                }
                .frame(maxWidth: .infinity)

                HStack(spacing: .cfSpacing8) {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: .cfRadius12)
                            .fill(Color.cfFill)
                            .frame(height: 72)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(.horizontal, .cfSpacing16)
            .padding(.vertical, .cfSpacing24)
        }
        .background(Color.cfGroupedBackground)
    }

    // MARK: - Refusal states

    /// The copy for a refused profile, or `nil` for a phase that is not one.
    /// The two refusals never read alike (invariant 12).
    static func refusalTitle(for phase: PublicProfileModel.Phase) -> LocalizedStringKey? {
        switch phase {
        case .forbidden: return "You can't view this profile"
        case .unavailable: return "Profile not available"
        default: return nil
        }
    }

    /// A refused profile: the reason, and nothing about the person. Report and
    /// Block stay in the toolbar. No retry: the server's answer is final here.
    private func refusalView(_ phase: PublicProfileModel.Phase) -> some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: phase == .forbidden ? "hand.raised" : "person.slash")
                .font(.cfLargeTitle)
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            if let title = Self.refusalTitle(for: phase) {
                Text(title)
                    .font(.cfTitle3)
                    .foregroundStyle(Color.cfLabel)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("publicProfile.refusal")
    }

    // MARK: - Error state

    private func errorView(_ message: String) -> some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "person.slash")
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

// MARK: - Profile card

/// The loaded profile: initials, name, recognised tier, the figures the server
/// sent, and the badge count. Draws no cosmetic, emoji or remote avatar
/// (invariant 11, OD-30): the avatar is always the initials circle.
struct PublicProfileCard: View {
    let profile: PublicProfile
    let privacySettings: PrivacySettings?

    var body: some View {
        VStack(spacing: .cfSpacing24) {
            header
            statsGrid
            badgesChip(count: profile.badgeCount)
        }
    }

    private var header: some View {
        VStack(spacing: .cfSpacing12) {
            AvatarView(
                avatarUrl: nil,
                avatarEmoji: nil,
                initials: profile.initials,
                equippedFrame: nil,
                size: 84
            )

            VStack(spacing: .cfSpacing4) {
                Text(profile.displayName ?? "Reader")
                    .font(.cfTitle2)
                    .foregroundStyle(Color.cfLabel)

                if let tierLabel = PublicProfileView.tierBadgeLabel(for: profile.tier) {
                    tierBadge(tierLabel, systemImage: profile.tier.systemImageName)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, .cfSpacing8)
    }

    private func tierBadge(_ label: String, systemImage: String) -> some View {
        HStack(spacing: .cfSpacing4) {
            Image(systemName: systemImage)
                .font(.cfCaption)
            Text(label)
                .font(.cfCaption)
        }
        .foregroundStyle(Color.cfAccent)
        .padding(.horizontal, .cfSpacing12)
        .padding(.vertical, .cfSpacing4)
        .background(Color.cfAccent.opacity(0.12), in: Capsule())
    }

    private var statsGrid: some View {
        let figures = PublicProfileView.figures(for: profile, honoring: privacySettings)
        return HStack(spacing: .cfSpacing8) {
            ForEach(figures, id: \.label) { figure in
                ProfileStatItemView(icon: figure.icon, value: figure.value, label: figure.label)
            }
        }
    }

    private func badgesChip(count: Int) -> some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "medal.fill")
                .foregroundStyle(Color.cfAccent)
            Text("\(count) Badge\(count == 1 ? "" : "s") Earned")
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
            Spacer()
        }
        .padding(.cfSpacing16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius16))
        .accessibilityLabel("\(count) badges earned")
    }
}

// MARK: - Pair-detail entry

/// "View profile" on pair detail: the one way into a public profile (CL-115,
/// invariant 13). It opens the profile of `pair.partnerId` and nobody else,
/// read through the pairs screen's own session repository. Pair detail offers
/// it only with its partner actions (an active pair, a partner not blocked).
struct PartnerProfileEntry: View {
    let partnerId: String
    private let repository: any SocialRepository

    init(pair: ReadingPair, repository: any SocialRepository) {
        partnerId = pair.partnerId
        self.repository = repository
    }

    /// The profile screen's model: this partner, on this session.
    func destinationModel() -> PublicProfileModel {
        PublicProfileModel(userId: partnerId, repository: repository)
    }

    var body: some View {
        NavigationLink {
            PublicProfileView(model: destinationModel())
        } label: {
            HStack {
                Image(systemName: "person.crop.circle")
                Text("View profile")
                    .font(.cfBody)
            }
            .frame(maxWidth: .infinity)
            .padding(.cfSpacing12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius12))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.cfAccent)
        .accessibilityIdentifier("pairDetail.viewProfile")
    }
}

// MARK: - Previews

#if DEBUG
#Preview("PublicProfileView — loaded") {
    NavigationStack {
        PublicProfileView(
            userId: "user-partner",
            repository: FakeSocialRepository.loaded
        )
    }
}

#Preview("PublicProfileView — dark") {
    NavigationStack {
        PublicProfileView(
            userId: "user-partner",
            repository: FakeSocialRepository.loaded
        )
    }
    .preferredColorScheme(.dark)
}

#Preview("PublicProfileView — blocked user") {
    NavigationStack {
        PublicProfileView(
            userId: "user-partner",
            repository: FakeSocialRepository.withBlocked(userId: "user-partner")
        )
    }
}

#Preview("PublicProfileView — error") {
    NavigationStack {
        PublicProfileView(
            userId: "user-partner",
            repository: FakeSocialRepository.errored
        )
    }
}

#Preview("PublicProfileView — XXL text") {
    NavigationStack {
        PublicProfileView(
            userId: "user-partner",
            repository: FakeSocialRepository.loaded
        )
    }
    .dynamicTypeSize(.accessibility3)
}

#Preview("PublicProfileView — privacy enforced (streak + books hidden)") {
    NavigationStack {
        PublicProfileView(
            userId: "user-partner",
            repository: FakeSocialRepository.loaded,
            privacySettings: PrivacySettings(
                showStreak: false,
                showBooksFinished: false,
                showProgress: false,
                useDisplayName: true,
                leaderboardOptIn: false,
                discoverabilityOptIn: false
            )
        )
    }
}
#endif
