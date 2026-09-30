import SwiftUI
import Models
import DesignSystem
import CoreKit

/// The authenticated user's own profile tab.
///
/// Shows display name, avatar, tier, engagement stats, equipped cosmetics,
/// a badge preview, an "Edit Profile" entry point, a navigation link to
/// the Reading Partners (pairs) screen, and an "Invite Friends" referral link.
///
/// - Parameter pendingPairAcceptCode: A binding set by ``AppModel`` when the app
///   opens via a `chapterflow://pair/accept/{code}` Universal Link. Non-empty
///   triggers the ``AcceptInviteView`` sheet immediately.
/// - Parameter pendingReferralCode: A binding set by ``AppModel`` when the app
///   opens via a `chapterflow://ref/{code}` Universal Link. Non-empty causes
///   ``ReferralView`` to open the enter-code sheet pre-filled.
public struct ProfileView: View {

    @State private var model: ProfileModel
    @State private var editProfilePresented = false
    @State private var giftSendPresented = false
    @State private var giftClaimPresented = false

    private let repository: any SocialRepository

    /// Non-empty when a pair deep link was received; drives the accept sheet.
    @Binding private var pendingPairAcceptCode: String

    /// Non-empty when a referral deep link was received; drives the referral enter-code sheet.
    @Binding private var pendingReferralCode: String

    /// Lightweight model for the deep-link accept flow (separate from PairsView's model).
    @State private var deepLinkPairsModel: PairsModel

    /// The engagement screens this shell can push, or `nil` when it composed
    /// none — in which case no affordance for them is drawn.
    private let engagement: ProfileEngagementDestinations?

    public init(
        repository: any SocialRepository,
        pendingPairAcceptCode: Binding<String> = .constant(""),
        pendingReferralCode: Binding<String> = .constant(""),
        engagement: ProfileEngagementDestinations? = nil
    ) {
        self.init(
            model: ProfileModel(repository: repository),
            repository: repository,
            pendingPairAcceptCode: pendingPairAcceptCode,
            pendingReferralCode: pendingReferralCode,
            engagement: engagement
        )
    }

    /// The screen over a model the caller already put in a phase, so a test can
    /// render the loading and error phases the reader actually sees.
    init(
        model: ProfileModel,
        repository: any SocialRepository,
        pendingPairAcceptCode: Binding<String> = .constant(""),
        pendingReferralCode: Binding<String> = .constant(""),
        engagement: ProfileEngagementDestinations? = nil
    ) {
        self.repository = repository
        _model = State(initialValue: model)
        _deepLinkPairsModel = State(initialValue: PairsModel(repository: repository))
        _pendingPairAcceptCode = pendingPairAcceptCode
        _pendingReferralCode = pendingReferralCode
        self.engagement = engagement
    }

    public var body: some View {
        NavigationStack {
            content
                .navigationDestination(for: ProfileRoute.self) { route in
                    if let destination = engagement?.destination(for: route) {
                        destination
                    }
                }
                .navigationTitle("Profile")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
                #endif
                .refreshable { await model.load() }
                .sheet(isPresented: $editProfilePresented) {
                    EditProfileView(model: model)
                }
                .sheet(isPresented: showDeepLinkAcceptSheet) {
                    NavigationStack {
                        AcceptInviteView(model: deepLinkPairsModel, initialCode: pendingPairAcceptCode)
                            .onDisappear { pendingPairAcceptCode = "" }
                    }
                }
                .sheet(isPresented: $giftSendPresented) {
                    GiftSendView(repository: repository)
                }
                .sheet(isPresented: $giftClaimPresented) {
                    GiftClaimView(repository: repository)
                }
        }
        .task { await model.load() }
    }

    // MARK: - Deep-link sheet binding

    private var showDeepLinkAcceptSheet: Binding<Bool> {
        Binding(
            get: { !pendingPairAcceptCode.isEmpty },
            set: { if !$0 { pendingPairAcceptCode = "" } }
        )
    }

    // MARK: - Content states

    /// What the current phase draws. Internal so a test can render it: the
    /// whole screen, with its sheets and refresh, draws nothing off-screen.
    @ViewBuilder
    var content: some View {
        switch model.phase {
        case .idle where model.profile == nil,
             .loading where model.profile == nil:
            loadingSkeleton
        case .error(let message):
            errorView(message)
        default:
            if let profile = model.profile {
                loadedScrollView(profile: profile)
            }
        }
    }

    // MARK: - Loaded state

    private func loadedScrollView(profile: OwnProfile) -> some View {
        ScrollView {
            VStack(spacing: .cfSpacing24) {
                if let notice = model.loadNotice {
                    loadNoticeBanner(notice)
                }

                profileHeader(profile: profile)
                statsGrid

                if profile.equippedFrame != nil || profile.equippedTheme != nil {
                    cosmeticsSection(profile: profile)
                }

                if let badgeCount = model.stats.badgeCount, !model.badges.isEmpty || badgeCount > 0 {
                    badgesSection(badgeCount: badgeCount)
                }

                Divider()
                    .padding(.horizontal, .cfSpacing16)

                ProfileEngagementEntries(engagement: engagement)

                readingPartnersRow

                giftsSection

                inviteFriendsRow

                Divider()
                    .padding(.horizontal, .cfSpacing16)

                privacyRow

                editRow
            }
            .padding(.horizontal, .cfSpacing16)
            .padding(.vertical, .cfSpacing24)
        }
        .background(Color.cfGroupedBackground)
    }

    // MARK: - Header

    private func profileHeader(profile: OwnProfile) -> some View {
        VStack(spacing: .cfSpacing12) {
            AvatarView(
                avatarUrl: profile.avatarUrl,
                avatarEmoji: profile.avatarEmoji,
                initials: profile.initials,
                equippedFrame: profile.equippedFrame,
                size: 84
            )

            VStack(spacing: .cfSpacing4) {
                Text(profile.displayName ?? "Reader")
                    .font(.cfTitle2)
                    .foregroundStyle(Color.cfLabel)

                if let tier = Self.badgeTier(model.stats.tier) {
                    tierBadge(tier)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, .cfSpacing8)
    }

    /// The tier the header draws a badge for, or `nil` for no badge
    /// (invariant 4): only a tier the server sent AND this app recognises. An
    /// absent or unrecognised tier is never drawn, and never drawn as "Reader".
    static func badgeTier(_ tier: ProfileTier?) -> ProfileTier? {
        guard let tier, tier.isRecognised else { return nil }
        return tier
    }

    private func tierBadge(_ tier: ProfileTier) -> some View {
        HStack(spacing: .cfSpacing4) {
            Image(systemName: tier.systemImageName)
                .font(.cfCaption)
            Text(tier.displayLabel)
                .font(.cfCaption)
        }
        .foregroundStyle(Color.cfAccent)
        .padding(.horizontal, .cfSpacing12)
        .padding(.vertical, .cfSpacing4)
        .background(Color.cfAccent.opacity(0.12), in: Capsule())
    }

    // MARK: - Stats grid

    private var statsGrid: some View {
        let tiles = Self.statTiles(for: model.stats)
        return HStack(spacing: .cfSpacing8) {
            // Read-only figures, each from its own route; unknown until that
            // route answers with an integer. The route to the streak screen is
            // the Streak entry (``ProfileEngagementEntries``), which never
            // shows this number, so this card is not a button or a link.
            ForEach(tiles.indices, id: \.self) { index in
                tiles[index]
            }
        }
    }

    /// The three figure cards for `stats`, in order: streak, books, points.
    /// Internal so a test can read what each card states.
    static func statTiles(for stats: ProfileStats) -> [ProfileStatItemView] {
        [
            ProfileStatItemView(icon: "🔥", count: stats.currentStreak, label: "Streak"),
            ProfileStatItemView(icon: "📚", count: stats.booksFinished, label: "Books"),
            ProfileStatItemView(icon: "⚡", count: stats.flowPoints, label: "Points", format: formatPoints),
        ]
    }

    // MARK: - Load notice

    /// Non-blocking: part of a profile that is on screen could not be loaded
    /// or refreshed. Everything already loaded stays where it is.
    private func loadNoticeBanner(_ reason: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: .cfSpacing8) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text("Some of your profile couldn't be loaded. Pull down to try again.")
                    .font(.cf(.subhead))
                    .foregroundStyle(Color.cfLabel)
                Text(reason)
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
            Spacer(minLength: 0)
        }
        .padding(.cfSpacing12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: CFCornerRadius.control))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Cosmetics section

    private func cosmeticsSection(profile: OwnProfile) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            Text("Equipped")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
                .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: .cfSpacing8) {
                if let frame = profile.equippedFrame {
                    cosmeticRow(
                        label: "Frame",
                        name: frame.name,
                        systemImage: "circle.dashed"
                    )
                }
                if let theme = profile.equippedTheme {
                    cosmeticRow(
                        label: "Theme",
                        name: theme.name,
                        systemImage: "paintpalette"
                    )
                }
            }
            .padding(.cfSpacing16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius16))
        }
    }

    private func cosmeticRow(label: String, name: String, systemImage: String) -> some View {
        HStack {
            Image(systemName: systemImage)
                .foregroundStyle(Color.cfAccent)
                .frame(width: .cfIconSmall)
            Text(label)
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
            Spacer()
            Text(name)
                .font(.cfBody)
                .foregroundStyle(Color.cfLabel)
        }
    }

    // MARK: - Badges section

    /// Drawn only once the badges route answered with its `awards` count.
    private func badgesSection(badgeCount: Int) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            HStack {
                Text("Badges")
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
                Spacer()
                Text("\(badgeCount)")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }

            BadgePreviewView(
                badges: model.badges,
                badgeCount: badgeCount
            )
        }
    }

    // MARK: - Reading partners row

    private var readingPartnersRow: some View {
        NavigationLink {
            PairsView(repository: repository)
        } label: {
            HStack {
                Image(systemName: "person.2")
                    .foregroundStyle(Color.cfAccent)
                    .frame(width: .cfIconSmall)
                Text("Reading Partners")
                    .font(.cfBody)
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
            .padding(.cfSpacing16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reading Partners")
    }

    // MARK: - Gifts section

    private var giftsSection: some View {
        VStack(spacing: .cfSpacing8) {
            actionRow(
                icon: "gift",
                label: "Gift Pro to a Friend",
                action: { giftSendPresented = true }
            )
            actionRow(
                icon: "ticket",
                label: "Redeem Gift Code",
                action: { giftClaimPresented = true }
            )
        }
    }

    private func actionRow(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(Color.cfAccent)
                    .frame(width: .cfIconSmall)
                Text(label)
                    .font(.cfBody)
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
            .padding(.cfSpacing16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Invite friends row

    private var inviteFriendsRow: some View {
        NavigationLink {
            ReferralView(repository: repository, pendingReferralCode: pendingReferralCode)
                .onAppear { pendingReferralCode = "" }
        } label: {
            HStack {
                Image(systemName: "person.badge.plus")
                    .foregroundStyle(Color.cfAccent)
                    .frame(width: .cfIconSmall)
                Text("Invite Friends")
                    .font(.cfBody)
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
            .padding(.cfSpacing16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Invite Friends")
    }

    // MARK: - Privacy row

    private var privacyRow: some View {
        NavigationLink {
            PrivacySettingsView(
                settings: model.currentPrivacySettings,
                repository: repository
            )
        } label: {
            HStack {
                Image(systemName: "lock.shield")
                    .foregroundStyle(Color.cfAccent)
                    .frame(width: .cfIconSmall)
                Text("Privacy Settings")
                    .font(.cfBody)
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
            .padding(.cfSpacing16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Privacy Settings")
        .accessibilityHint("Control what partners can see on your profile")
    }

    // MARK: - Edit profile row

    private var editRow: some View {
        Button {
            editProfilePresented = true
        } label: {
            HStack {
                Image(systemName: "pencil")
                    .foregroundStyle(Color.cfAccent)
                    .frame(width: .cfIconSmall)
                Text("Edit Profile")
                    .font(.cfBody)
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
            .padding(.cfSpacing16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Edit Profile")
    }

    // MARK: - Loading skeleton

    private var loadingSkeleton: some View {
        ScrollView {
            loadingSkeletonContent
        }
        .background(Color.cfGroupedBackground)
    }

    /// What the skeleton scrolls. Internal so a test can render it: a scroll
    /// view draws nothing off-screen.
    var loadingSkeletonContent: some View {
        VStack(spacing: .cfSpacing24) {
            VStack(spacing: .cfSpacing12) {
                Circle()
                    .fill(Color.cfFill)
                    .frame(width: 84, height: 84)
                RoundedRectangle(cornerRadius: CFCornerRadius.cover)
                    .fill(Color.cfFill)
                    .frame(width: 140, height: 22)
                RoundedRectangle(cornerRadius: CFCornerRadius.cover)
                    .fill(Color.cfFill)
                    .frame(width: 80, height: 16)
            }
            .frame(maxWidth: .infinity)

            HStack(spacing: .cfSpacing8) {
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: CFCornerRadius.control)
                        .fill(Color.cfFill)
                        .frame(height: 72)
                        .frame(maxWidth: .infinity)
                }
            }

            ProfileEngagementEntries(engagement: engagement)
        }
        .padding(.horizontal, .cfSpacing16)
        .padding(.vertical, .cfSpacing24)
    }

    // MARK: - Error state

    private func errorView(_ message: String) -> some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "exclamationmark.triangle")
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

            // The reader's own screens stay reachable when the social profile
            // could not load (invariant 15).
            ProfileEngagementEntries(engagement: engagement)
                .padding(.top, .cfSpacing16)
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    /// `String(format: "%.1fk")` hardcoded both the "k" suffix — which no
    /// translator could reach — and a "." decimal separator, so a locale that
    /// writes 1,5 saw 1.5k. `.compactName` derives the abbreviation and the
    /// separator from the locale instead.
    private static func formatPoints(_ points: Int) -> String {
        points.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
    }
}

// MARK: - Previews

#if DEBUG
#Preview("ProfileView — loaded", traits: .sizeThatFitsLayout) {
    ProfileView(repository: FakeSocialRepository.loaded)
}

#Preview("ProfileView — loaded dark", traits: .sizeThatFitsLayout) {
    ProfileView(repository: FakeSocialRepository.loaded)
        .preferredColorScheme(.dark)
}

#Preview("ProfileView — error") {
    ProfileView(repository: FakeSocialRepository.errored)
}

#Preview("ProfileView — XXL text") {
    ProfileView(repository: FakeSocialRepository.loaded)
        .dynamicTypeSize(.accessibility3)
}
#endif
