import SwiftUI
import DesignSystem
import CoreKit

/// Detail view for a reading partnership.
///
/// Shows the partner's avatar and name and what the server's partner summary
/// knows (`_lib/pair-repo.ts:238-245`): current streak, books in progress and
/// last active day. There is no partner tier and no books-finished figure on
/// any route, so none is drawn (CR1-thin-feature-correctness-10). Lets the
/// user send a nudge or end the partnership. Reuses the ``AvatarView`` component
/// from the existing profile surface.
public struct PairDetailView: View {

    @State private var currentPair: ReadingPair
    private let model: PairsModel

    @State private var showUnpairConfirm = false
    @State private var nudgeSuccessVisible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// What the SERVER has done with the block and the report filed about THIS
    /// partner. Held per screen but read from durable state, so they survive the
    /// screen closing and answer for work settled while it was away.
    @State private var blockDelivery: SafetyDeliveryState = .unknown
    @State private var reportDelivery: SafetyDeliveryState = .unknown

    /// Which safety sheet THIS screen is presenting.
    ///
    /// Deliberately local rather than `model.reportTarget` / `model.blockTarget`:
    /// the pairs list is still in the hierarchy behind this screen with its own
    /// sheets bound to those shared properties, so driving them from here asked
    /// one window to present the same sheet twice. UIKit accepts one and drops
    /// the other, and the loser's completion — the only thing that re-reads what
    /// the server said about the work just filed — never runs. One authoritative
    /// owner per flow (AGENTS §9): the list owns the model's targets, this screen
    /// owns these.
    @State private var reportTarget: ReadingPair?
    @State private var blockTarget: ReadingPair?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    public init(pair: ReadingPair, model: PairsModel) {
        _currentPair = State(initialValue: pair)
        self.model = model
    }

    /// Whether the acting user has blocked this partner.
    ///
    /// Answered by the model, never by the pair passed in — that is a copy taken
    /// when the screen opened and it knows nothing about what has happened since.
    /// Blocking from this screen's own toolbar left the copy still rendering the
    /// blocked person's avatar, name and streak, and still reporting `.active`,
    /// which kept a live "Send a Nudge" button pointed at the person the user had
    /// just blocked.
    ///
    /// Takes the pair as a parameter so the rule can be asserted on its own,
    /// without a rendered view: this is the fix, and a test has to be able to
    /// prove the answer moves.
    func hasBlocked(_ pair: ReadingPair) -> Bool {
        model.blockedUserIds.contains(pair.partnerId)
    }

    /// Whether partner-directed controls — the nudge that reaches them, ending a
    /// partnership that is already over for them — may be offered at all.
    func offersPartnerActions(_ pair: ReadingPair) -> Bool {
        !hasBlocked(pair) && pair.status == .active
    }

    /// Whether "Send a Nudge" is offered: not after the server refused a nudge
    /// to this partner as `blocked` (no retry of a blocked refusal).
    func offersNudge(_ pair: ReadingPair) -> Bool {
        offersPartnerActions(pair) && model.offersNudge(partnerId: pair.partnerId)
    }

    /// "View profile" (CL-115): offered with the partner actions, by `partnerId` only.
    func partnerProfileEntry(_ pair: ReadingPair) -> PartnerProfileEntry? {
        offersPartnerActions(pair) ? PartnerProfileEntry(pair: pair, repository: model.profileRepository) : nil
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: .cfSpacing24) {
                if hasBlocked(currentPair) {
                    blockedState
                } else {
                    partnerHeader
                    statsGrid
                    if let profileEntry = partnerProfileEntry(currentPair) { profileEntry }
                    if offersPartnerActions(currentPair) {
                        actionButtons
                    }
                    if currentPair.status == .expired {
                        expiredBanner
                    }
                }
            }
            .padding(.horizontal, .cfSpacing16)
            .padding(.vertical, .cfSpacing24)
        }
        .background(Color.cfGroupedBackground)
        .navigationTitle(
            hasBlocked(currentPair) ? "Blocked" : (currentPair.partnerDisplayName ?? "Partner")
        )
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        // This screen renders another person's name, avatar and activity, so it
        // owns the remedy for them too. Reaching the pairs list to block someone
        // whose profile you are looking at is not a remedy.
        .toolbar { safetyToolbar }
        .modifier(
            PartnerSafetySheets(
                model: model,
                reportTarget: $reportTarget,
                blockTarget: $blockTarget,
                onSafetyWorkFiled: { await refreshDelivery() }
            )
        )
        .safeAreaInset(edge: .bottom) { deliveryBanners }
        .task { await refreshDelivery() }
        .onChange(of: model.blockedUserIds) { _, _ in
            Task { await refreshDelivery() }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task {
                await model.refreshSafetyState()
                await refreshDelivery()
            }
        }
        .alert(
            "End Partnership?",
            isPresented: $showUnpairConfirm,
            actions: {
                Button("End Partnership", role: .destructive) {
                    Task { await performUnpair() }
                }
                Button("Cancel", role: .cancel) {}
            },
            message: {
                Text("You won't be able to see each other's progress any more. This can't be undone.")
            }
        )
        .overlay(alignment: .top) {
            if nudgeSuccessVisible {
                nudgeToast
                    .cfAnnouncement(Self.nudgeConfirmationLabel)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    .padding(.top, .cfSpacing8)
            }
        }
        .onChange(of: model.lastNudgedPartnerId) { _, newValue in
            guard newValue == currentPair.partnerId else { return }
            withAnimation(Motion.resolved(Motion.standard, reduceMotion: reduceMotion)) { nudgeSuccessVisible = true }
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                withAnimation(Motion.resolved(Motion.standard, reduceMotion: reduceMotion)) { nudgeSuccessVisible = false }
            }
        }
        .alert("Error", isPresented: operationErrorBinding) {
            Button("OK", role: .cancel) { model.operationError = nil }
        } message: {
            Text(model.operationError ?? "")
        }
        // Unblock has no sheet of its own, so without this a refused unblock
        // would leave the person hidden and say nothing at all. Held back while
        // a safety sheet is up (that sheet shows the error itself) and while the
        // operation alert is up, so this never fights another presentation.
        .alert("Couldn't complete that", isPresented: safetyErrorBinding) {
            Button("OK", role: .cancel) { model.dismissSafetyError() }
        } message: {
            Text(model.safetyError ?? "")
        }
    }

    // MARK: - Safety

    @ToolbarContentBuilder
    private var safetyToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            SafetyMenuButton(
                displayName: currentPair.partnerDisplayName,
                isBlocked: model.blockedUserIds.contains(currentPair.partnerId),
                isLoading: model.isSubmittingBlock,
                onBlockTapped: { blockTarget = currentPair },
                onUnblockTapped: { Task { await model.unblock(partnerId: currentPair.partnerId) } },
                onReportTapped: { reportTarget = currentPair }
            )
        }
    }

    /// What this screen becomes once the person on it is blocked.
    ///
    /// Their avatar, name, streak and books go the moment the block is written
    /// down — "blocked content disappears straight away" has to hold on the
    /// surface the block was placed from, not only on the list behind it — and
    /// every partner-directed control goes with them. Unblock stays in the
    /// toolbar, so this is a hidden partner, not a dead end.
    private var blockedState: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "hand.raised.fill")
                .font(.cfLargeTitle)
                .foregroundStyle(Color.cfSecondaryLabel)
            Text("You've blocked this partner")
                .font(.cfTitle3)
                .foregroundStyle(Color.cfLabel)
            Text(
                "Their profile and activity are hidden, and they can't nudge you. "
                    + "You can unblock them from the menu above."
            )
            .font(.cfBody)
            .foregroundStyle(Color.cfSecondaryLabel)
            .multilineTextAlignment(.center)
        }
        .padding(.vertical, .cfSpacing32)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Delivery

    /// The honest state of the safety work filed about this partner. Both read
    /// `.unknown` — and render nothing — until something has actually been filed.
    private var deliveryBanners: some View {
        VStack(spacing: .cfSpacing8) {
            SafetyDeliveryBanner(
                state: blockDelivery,
                subject: "Block",
                onRetry: {
                    Task { blockDelivery = await model.retryBlock(partnerId: currentPair.partnerId) }
                }
            )
            SafetyDeliveryBanner(
                state: reportDelivery,
                subject: "Report",
                onRetry: {
                    Task {
                        reportDelivery = await model.retryReport(partnerId: currentPair.partnerId)
                    }
                }
            )
        }
        .padding(.horizontal, .cfSpacing16)
    }

    private func refreshDelivery() async {
        blockDelivery = await model.blockState(partnerId: currentPair.partnerId)
        reportDelivery = await model.reportState(partnerId: currentPair.partnerId)
    }

    // MARK: - Header

    private var partnerHeader: some View {
        VStack(spacing: .cfSpacing12) {
            AvatarView(
                avatarUrl: currentPair.partnerAvatarUrl,
                initials: currentPair.initials,
                equippedFrame: nil,
                size: 84
            )

            VStack(spacing: .cfSpacing4) {
                Text(currentPair.partnerDisplayName ?? "Reading Partner")
                    .font(.cfTitle2)
                    .foregroundStyle(Color.cfLabel)

                Text(currentPair.status.displayLabel)
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfAccent)
                    .padding(.horizontal, .cfSpacing12)
                    .padding(.vertical, .cfSpacing4)
                    .background(Color.cfAccent.opacity(0.12), in: Capsule())
            }

            if let pairedAt = currentPair.pairedAt {
                Text("Partners since \(formattedDate(pairedAt))")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, .cfSpacing8)
    }

    // MARK: - Stats

    private var statsGrid: some View {
        let tiles = Self.partnerTiles(for: currentPair)
        return HStack(spacing: .cfSpacing8) {
            ForEach(tiles.indices, id: \.self) { index in
                tiles[index]
            }
        }
    }

    /// The partner figures, in order: current streak, books in progress, last
    /// active day. Each is the server's value, "Hidden by your partner" when
    /// the partner's toggle is off, or the unknown placeholder (V1-05).
    /// Internal so a test can read what each card states.
    static func partnerTiles(for pair: ReadingPair) -> [ProfileStatItemView] {
        [
            tile("🔥", pair.streakFigure.statedText { $0.formatted() }, label: "Streak"),
            tile("📖", pair.booksInProgressFigure.statedText { $0.formatted() }, label: "Reading"),
            tile("🗓️", pair.lastActiveFigure.statedText(lastActiveText), label: "Last active"),
        ]
    }

    private static func tile(_ icon: String, _ stated: String?, label: String) -> ProfileStatItemView {
        stated.map { ProfileStatItemView(icon: icon, value: $0, label: label) }
            ?? ProfileStatItemView(icon: icon, count: nil, label: label)
    }

    /// The server's coarse `YYYY-MM-DD` last-active day, shown as that calendar
    /// day. A value that is not a day key is shown as sent.
    static func lastActiveText(_ day: String) -> String {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let date = Calendar.current.date(
                  from: DateComponents(year: parts[0], month: parts[1], day: parts[2])
              )
        else { return day }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    // MARK: - Action buttons

    private var actionButtons: some View {
        VStack(spacing: .cfSpacing12) {
            if offersNudge(currentPair) {
                nudgeButton
            }
            unpairButton
        }
    }

    private var nudgeButton: some View {
        Button {
            Task { await model.nudge(partnerId: currentPair.partnerId) }
        } label: {
            HStack {
                if model.nudgingPartnerId == currentPair.partnerId {
                    ProgressView().scaleEffect(0.8)
                } else {
                    Image(systemName: "bell.fill")
                }
                Text("Send a Nudge")
                    .font(.cfBody)
            }
            .frame(maxWidth: .infinity)
            .padding(.cfSpacing12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius12))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.cfAccent)
        .disabled(model.nudgingPartnerId != nil)
        .accessibilityLabel("Send a nudge notification to \(currentPair.partnerDisplayName ?? "your partner")")
    }

    private var unpairButton: some View {
        Button(role: .destructive) {
            showUnpairConfirm = true
        } label: {
            HStack {
                if model.unpairingPartnerId == currentPair.partnerId {
                    ProgressView().scaleEffect(0.8)
                } else {
                    Image(systemName: "person.2.slash")
                }
                Text("End Partnership")
                    .font(.cfBody)
            }
            .frame(maxWidth: .infinity)
            .padding(.cfSpacing12)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: .cfRadius12))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.red)
        .disabled(model.unpairingPartnerId != nil)
        .accessibilityLabel("End reading partnership")
    }

    // MARK: - Expired banner

    private var expiredBanner: some View {
        HStack(spacing: .cfSpacing12) {
            Image(systemName: "clock.badge.xmark")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: .cfSpacing2) {
                Text("Invite Expired")
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfLabel)
                Text("This invite is no longer valid. Ask your partner to send a new one.")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
        }
        .padding(.cfSpacing16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: .cfRadius12))
    }

    // MARK: - Nudge toast

    private static let nudgeConfirmationLabel = String(localized: "Nudge sent successfully")

    private var nudgeToast: some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "bell.badge.fill")
                .foregroundStyle(Color.cfAccent)
            Text("Nudge sent!")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfLabel)
        }
        .padding(.horizontal, .cfSpacing16)
        .padding(.vertical, .cfSpacing8)
        .background(.regularMaterial, in: Capsule())
        .accessibilityLabel(Self.nudgeConfirmationLabel)
    }

    // MARK: - Helpers

    private func formattedDate(_ iso: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: iso) {
            return date.formatted(date: .abbreviated, time: .omitted)
        }
        // Fallback: trim the timestamp to a readable prefix.
        return String(iso.prefix(10))
    }

    private var operationErrorBinding: Binding<Bool> {
        Binding(
            get: { model.operationError != nil },
            set: { if !$0 { model.operationError = nil } }
        )
    }

    /// Whether the safety alert may present.
    ///
    /// A pure rule so it can be asserted directly: an alert asked to present
    /// from a view that is already presenting a sheet is dropped by UIKit, which
    /// is exactly how a failed block came to show the user nothing.
    static func showsSafetyAlert(
        safetyError: String?,
        operationError: String?,
        safetySheetPresented: Bool
    ) -> Bool {
        safetyError != nil && operationError == nil && !safetySheetPresented
    }

    private var safetyErrorBinding: Binding<Bool> {
        Binding(
            get: {
                Self.showsSafetyAlert(
                    safetyError: model.safetyError,
                    operationError: model.operationError,
                    safetySheetPresented: reportTarget != nil || blockTarget != nil
                )
            },
            set: { if !$0 { model.dismissSafetyError() } }
        )
    }

    private func performUnpair() async {
        await model.unpair(partnerId: currentPair.partnerId)
        if model.operationError == nil {
            dismiss()
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("PairDetailView — active") {
    NavigationStack {
        PairDetailView(
            pair: ReadingPair.previewActive,
            model: PairsModel(repository: FakeSocialRepository.withPairs)
        )
    }
}

#Preview("PairDetailView — expired") {
    NavigationStack {
        PairDetailView(
            pair: ReadingPair.previewExpired,
            model: PairsModel(repository: FakeSocialRepository.withPairs)
        )
    }
}

#Preview("PairDetailView — dark") {
    NavigationStack {
        PairDetailView(
            pair: ReadingPair.previewActive,
            model: PairsModel(repository: FakeSocialRepository.withPairs)
        )
    }
    .preferredColorScheme(.dark)
}

#Preview("PairDetailView — XXL text") {
    NavigationStack {
        PairDetailView(
            pair: ReadingPair.previewActive,
            model: PairsModel(repository: FakeSocialRepository.withPairs)
        )
    }
    .dynamicTypeSize(.accessibility3)
}
#endif

// MARK: - Partner safety sheets

/// The report and block flows for a single partner, plus the honest delivery
/// state of the last report.
///
/// A modifier rather than an inline chain so the detail screen's body stays
/// inside the type checker's budget.
///
/// Presentation is driven by the OWNING SCREEN's own state, passed in as
/// bindings — never by `model.reportTarget` / `model.blockTarget`, which the
/// pairs list behind this screen is already bound to. Two views in one hierarchy
/// presenting the same sheet from the same window is a race UIKit settles by
/// dropping one of them, taking `onSafetyWorkFiled` with it. The work itself
/// still goes through the shared model, so a report filed from either place is
/// one report against one durable outbox.
private struct PartnerSafetySheets: ViewModifier {

    let model: PairsModel
    @Binding var reportTarget: ReadingPair?
    @Binding var blockTarget: ReadingPair?
    /// Called once a report or block has been written down, so the screen can
    /// re-read what the server has said about it rather than assuming.
    let onSafetyWorkFiled: () async -> Void

    func body(content: Content) -> some View {
        content
            .sheet(item: $reportTarget) { target in
                ReportView(
                    displayName: target.partnerDisplayName,
                    errorMessage: model.safetyError,
                    onSubmit: { reason, details in
                        let filed = await model.report(
                            partnerId: target.partnerId, reason: reason, details: details
                        )
                        // Closes on a report that was written down, stays open
                        // with the error on one that was not.
                        if filed { reportTarget = nil }
                        await onSafetyWorkFiled()
                    },
                    onCancel: { reportTarget = nil; model.dismissSafetyError() }
                )
            }
            .sheet(item: $blockTarget) { target in
                BlockConfirmationView(
                    displayName: target.partnerDisplayName,
                    errorMessage: model.safetyError,
                    isLoading: model.isSubmittingBlock,
                    onBlock: {
                        Task {
                            let blocked = await model.block(
                                partnerId: target.partnerId,
                                displayName: target.partnerDisplayName
                            )
                            if blocked { blockTarget = nil }
                            await onSafetyWorkFiled()
                        }
                    },
                    onCancel: { blockTarget = nil; model.dismissSafetyError() }
                )
                .presentationDetents([.medium])
            }
    }
}
