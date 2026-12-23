import SwiftUI
import StoreKit
import Networking
import CoreKit
import DesignSystem

// MARK: - PaywallView

/// The subscription upgrade sheet.
///
/// Shown whenever the user attempts a gated action or taps "Upgrade."
/// Prices and product names are always sourced from StoreKit (never
/// hardcoded) to comply with App Store guidelines and ensure correct
/// localisation.
public struct PaywallView: View {

    @State var model: PaywallModel
    @Environment(\.dismiss) private var dismiss
    @State private var showSuccessOverlay = false

    public init(model: PaywallModel) {
        self._model = State(initialValue: model)
    }

    public var body: some View {
        ZStack {
            NavigationStack {
                ScrollView {
                    VStack(spacing: .cfSpacing24) {
                        headerSection
                        if model.subscriptionStatus.isPro {
                            alreadyProSection
                        } else {
                            benefitsSection
                            if let winBack = model.winBackDisplay, model.subscriptionStatus.isLapsed {
                                winBackSection(winBack)
                            } else {
                                if model.isLoadingProducts {
                                    productsLoadingSection
                                } else if !model.productInfos.isEmpty {
                                    productsSection
                                }
                                if let error = model.errorMessage, model.restoreOutcome == nil {
                                    Text(error)
                                        .font(.cfCaption)
                                        .foregroundStyle(.red)
                                        .multilineTextAlignment(.center)
                                        .padding(.cfSpacing8)
                                }
                                ctaSection
                            }
                            noticesSection
                        }
                        footerSection
                    }
                    .padding(.horizontal, .cfSpacing20)
                    .padding(.vertical, .cfSpacing32)
                }
                .background(Color.cfGroupedBackground)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Color.cfTertiaryLabel)
                                .font(.title3)
                        }
                        .accessibilityLabel("Dismiss")
                    }
                }
            }

            if showSuccessOverlay {
                successOverlayView
            }
        }
        .task {
            await model.onAppear()
            model.startListening()
        }
        .onChange(of: model.purchaseState) { _, newState in
            if case .success = newState {
                showSuccessOverlay = true
                Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    dismiss()
                }
            }
        }
        .cfAnnouncement(
            showSuccessOverlay ? String(localized: "Purchase successful. You're now a Pro member.") : nil
        )
        #if os(iOS)
        .offerCodeRedemption(isPresented: Bindable(model).showOfferCodeRedemption) { _ in
            // Resulting transaction flows through Transaction.updates in StoreKitService,
            // which posts to the backend and fires entitlementChanges automatically.
        }
        #endif
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(spacing: .cfSpacing12) {
            Image(systemName: "books.vertical.fill")
                .font(.system(size: 52))
                .foregroundStyle(Color.cfAccent)
                .accessibilityHidden(true)

            Text(model.context.headline)
                .font(.cfLargeTitle)
                .foregroundStyle(Color.cfLabel)
                .multilineTextAlignment(.center)

            Text(model.context.subtitle)
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - Already Pro

    private var alreadyProSection: some View {
        let sourceKind = ProSourceKind(rawSource: model.proSource)
        return VStack(spacing: .cfSpacing16) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 44))
                .foregroundStyle(Color.cfAccent)
                .accessibilityHidden(true)

            Text("You're already a Pro member")
                .font(.cfTitle3)
                .foregroundStyle(Color.cfLabel)
                .multilineTextAlignment(.center)

            if sourceKind.isApple {
                // Apple subscription: surface billing lifecycle banners + manage in App Store.
                billingStatusBanner

                Button {
                    model.openManageSubscriptions()
                } label: {
                    Text("Manage Subscription")
                        .font(.cfHeadline)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.cfAccent)
                .accessibilityLabel("Manage Subscription — opens App Store")
            } else {
                // Non-Apple source (Stripe, license, gift, etc.): name the source only.
                // No manage/cancel-on-the-web steering (OD-11).
                Text(PaywallAlreadyProCopy.nonAppleSource(sourceKind.displayName))
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.cfSpacing16)
        .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius16))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("You are a Pro member via \(sourceKind.displayName).")
    }

    // MARK: - Benefits

    @ViewBuilder
    private var benefitsSection: some View {
        if let serverBenefits = model.serverBenefits {
            VStack(alignment: .leading, spacing: .cfSpacing12) {
                ForEach(serverBenefits, id: \.self) { benefit in
                    HStack(spacing: .cfSpacing12) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.cfAccent)
                            .frame(width: .cfIconSmall)
                            .accessibilityHidden(true)
                        Text(benefit)
                            .font(.cfHeadline)
                            .foregroundStyle(Color.cfLabel)
                    }
                }
            }
            .padding(.cfSpacing16)
            .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius16))
        } else {
            VStack(alignment: .leading, spacing: .cfSpacing12) {
                ForEach(ProBenefit.allCases, id: \.self) { benefit in
                    HStack(spacing: .cfSpacing12) {
                        Image(systemName: benefit.iconName)
                            .foregroundStyle(Color.cfAccent)
                            .frame(width: .cfIconSmall)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(benefit.title)
                                .font(.cfHeadline)
                                .foregroundStyle(Color.cfLabel)
                            Text(benefit.subtitle)
                                .font(.cfFootnote)
                                .foregroundStyle(Color.cfSecondaryLabel)
                        }
                    }
                }
            }
            .padding(.cfSpacing16)
            .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius16))
        }
    }

    // MARK: - Products

    private var productsLoadingSection: some View {
        VStack(spacing: .cfSpacing12) {
            ForEach(0..<2, id: \.self) { _ in
                CFSkeleton()
                    .frame(height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: .cfRadius16))
            }
        }
    }

    private var productsSection: some View {
        VStack(spacing: .cfSpacing12) {
            ForEach(model.productInfos) { info in
                ProductOptionRow(
                    info: info,
                    isSelected: model.selectedProductID == info.id,
                    savingsPercent: info.periodLabel == "year" ? model.annualSavingsPercent : nil
                ) {
                    model.selectProduct(info.id)
                }
            }
        }
    }

    // MARK: - CTA

    private var ctaSection: some View {
        VStack(spacing: .cfSpacing12) {
            Button {
                guard let id = model.selectedProductID else { return }
                Task { await model.purchase(productID: id) }
            } label: {
                Group {
                    if model.purchaseState == .purchasing {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Text(ctaTitle)
                            .font(.cfHeadline)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 52)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.cfAccent)
            .disabled(model.purchaseState.disablesPurchaseCTAs || model.selectedProductID == nil)
            .accessibilityLabel(ctaTitle)

            introTrialDisclosure

            billingStatusBanner
        }
    }

    private var ctaTitle: String {
        switch model.purchaseState {
        case .purchasing:       return "Processing…"
        case .restoring:        return "Restoring…"
        case .pendingApproval:  return "Awaiting Approval"
        case .awaitingConfirmation: return "Confirming…"
        case .success:          return "Welcome to Pro!"
        case .idle, .failed:
            if let id = model.selectedProductID,
               let info = model.productInfos.first(where: { $0.id == id }) {
                if info.introductoryOfferText != nil {
                    return "Start Free Trial"
                }
                return "Subscribe – \(info.displayPrice) / \(info.periodLabel)"
            }
            return "Subscribe"
        }
    }

    /// Introductory offer disclosure shown below the CTA when the selected product
    /// has a trial/intro offer the current user is eligible for.
    @ViewBuilder
    private var introTrialDisclosure: some View {
        if let id = model.selectedProductID,
           let info = model.productInfos.first(where: { $0.id == id }),
           let introText = info.introductoryOfferText {
            Text("\(introText), then \(info.displayPrice)/\(info.periodLabel). Cancel any time.")
                .font(.cfCaption)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(spacing: .cfSpacing8) {
            if !model.subscriptionStatus.isPro {
                Button {
                    Task { await model.restorePurchases() }
                } label: {
                    Text(model.purchaseState == .restoring ? "Restoring…" : "Restore Purchases")
                        .font(.cfFootnote)
                        .foregroundStyle(Color.cfAccent)
                        .cfTapTarget()
                }
                .disabled(model.purchaseState.isInProgress)
                .accessibilityLabel("Restore previous purchases")

                Button {
                    model.redeemOfferCode()
                } label: {
                    Text("Redeem Offer Code")
                        .font(.cfFootnote)
                        .foregroundStyle(Color.cfAccent)
                        .cfTapTarget()
                }
                .accessibilityLabel("Redeem a promotional offer code")
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: .cfSpacing16) { footerLinks }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(spacing: .cfSpacing8) { footerLinks }
            }
            .font(.cf(.caption))
            .foregroundStyle(Color.cfTertiaryLabel)
            .multilineTextAlignment(.center)

            Text("Subscriptions renew automatically. Cancel any time in Settings → Apple ID → Subscriptions.")
                .font(.cfCaption2)
                .foregroundStyle(Color.cfTertiaryLabel)
                .multilineTextAlignment(.center)
        }
    }

    @ViewBuilder
    private var footerLinks: some View {
        Link("Terms of Service", destination: PaywallFooterLinks.terms)
            .accessibilityLabel("Terms of Service")
        Link("Privacy Policy", destination: PaywallFooterLinks.privacy)
            .accessibilityLabel("Privacy Policy")
        Link("Terms of Use (EULA)", destination: PaywallFooterLinks.appleStandardEULA)
            .accessibilityLabel("Terms of Use (EULA)")
    }

    // MARK: - Success overlay

    private var successOverlayView: some View {
        ZStack {
            Color.cfGroupedBackground
                .opacity(0.95)
                .ignoresSafeArea()

            VStack(spacing: .cfSpacing24) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 72))
                    .foregroundStyle(Color.cfAccent)
                    .accessibilityHidden(true)

                Text("You're Pro!")
                    .font(.cfLargeTitle)
                    .foregroundStyle(Color.cfLabel)

                Text("Your subscription is active. Start any book you like.")
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, .cfSpacing32)
            }

            CFConfetti(isActive: showSuccessOverlay)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Purchase successful. You're now a Pro member.")
    }
}
