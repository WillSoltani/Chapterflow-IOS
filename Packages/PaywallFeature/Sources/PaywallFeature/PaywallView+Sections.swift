import SwiftUI
import CoreKit
import DesignSystem

// Sections of `PaywallView`, extracted so the view file stays under the
// 600-line `file_length` limit.

extension PaywallView {

    // MARK: - Notices (purchase state, restore outcome, needs help)

    /// The purchase-state, restore and needs-help banners (`PaywallModel.notices`).
    /// Each action is a visible button or link, never an accessibility custom action.
    @ViewBuilder
    var noticesSection: some View {
        let notices = model.notices
        if !notices.isEmpty {
            VStack(spacing: .cfSpacing12) {
                ForEach(notices) { notice in
                    noticeBanner(notice)
                }
            }
        }
    }

    private func noticeBanner(_ notice: PaywallNotice) -> some View {
        let tint = notice.tone == .danger ? Color.cfStateDanger : Color.cfStateWarning
        return VStack(alignment: .leading, spacing: .cfSpacing8) {
            HStack(alignment: .firstTextBaseline, spacing: .cfSpacing8) {
                Image(systemName: notice.tone == .danger ? "exclamationmark.octagon.fill" : "clock.fill")
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(notice.title)
                        .font(Font.cf(.headline))
                        .foregroundStyle(Color.cfLabel)
                    Text(notice.message)
                        .font(Font.cf(.caption))
                        .foregroundStyle(Color.cfLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            if let action = notice.action {
                noticeActionButton(action)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.cfSpacing12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: CFCornerRadius.control))
    }

    @ViewBuilder
    private func noticeActionButton(_ action: PaywallNotice.Action) -> some View {
        switch action {
        case .checkAgain:
            Button(action.title) {
                Task { await model.checkPurchaseConfirmation() }
            }
            .font(Font.cf(.footnote))
            .disabled(model.purchaseState.isInProgress)
        case .retryRestore:
            Button(action.title) {
                Task { await model.restorePurchases() }
            }
            .font(Font.cf(.footnote))
            .disabled(model.purchaseState.isInProgress)
        case .contactSupport(let url):
            Link(action.title, destination: url)
                .font(Font.cf(.footnote))
        }
    }

    // MARK: - Billing status banner

    @ViewBuilder
    var billingStatusBanner: some View {
        switch model.subscriptionStatus {
        case .inGracePeriod:
            statusBanner(
                icon: "exclamationmark.triangle.fill",
                text: "Payment failed — update your payment method to keep Pro.",
                tint: .orange
            )
        case .inBillingRetry:
            statusBanner(
                icon: "creditcard.trianglebadge.exclamationmark",
                text: "We're having trouble billing you. Update your payment method.",
                tint: .red
            )
        case .pending:
            statusBanner(
                icon: "clock.fill",
                text: "Your purchase is awaiting approval.",
                tint: .yellow
            )
        default:
            EmptyView()
        }
    }

    func statusBanner(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.cfCaption)
                .foregroundStyle(Color.cfLabel)
        }
        .padding(.cfSpacing12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: .cfRadius12))
    }

    // MARK: - Win-back section

    func winBackSection(_ winBack: WinBackDisplayInfo) -> some View {
        VStack(spacing: .cfSpacing16) {
            VStack(spacing: .cfSpacing8) {
                Text("Welcome back, \(winBack.productDisplayName)")
                    .font(.cfTitle3)
                    .foregroundStyle(Color.cfLabel)
                    .multilineTextAlignment(.center)

                Text("We'd love to have you back. Here's a special offer:")
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)

                Text(winBack.fullDescription)
                    .font(.cfHeadline)
                    .foregroundStyle(Color.cfAccent)
                    .multilineTextAlignment(.center)
            }
            .padding(.cfSpacing16)
            .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius16))

            Button {
                Task { await model.purchaseWinBack() }
            } label: {
                Group {
                    if model.purchaseState == .purchasing {
                        ProgressView().tint(.white)
                    } else {
                        Text(winBackCTATitle(winBack))
                            .font(.cfHeadline)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 52)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.cfAccent)
            .disabled(model.purchaseState.disablesPurchaseCTAs)
            .accessibilityLabel(winBackCTATitle(winBack))

            Text("Renews at \(winBack.regularDisplayPrice)/\(winBack.regularPeriodLabel) after offer ends. Cancel any time.")
                .font(.cfCaption)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
        }
    }

    func winBackCTATitle(_ info: WinBackDisplayInfo) -> String {
        switch model.purchaseState {
        case .purchasing: return "Processing…"
        case .pendingApproval: return "Awaiting Approval"
        case .awaitingConfirmation: return "Confirming…"
        case .success: return "Welcome back!"
        default:
            switch info.paymentMode {
            case .freeTrial: return "Claim Free Trial"
            case .payUpFront, .payAsYouGo: return "Claim Offer – \(info.offerDisplayPrice)"
            }
        }
    }
}

// MARK: - ProductOptionRow

struct ProductOptionRow: View {
    let info: StoreProductInfo
    let isSelected: Bool
    let savingsPercent: Int?
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: .cfSpacing12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.cfAccent : Color.cfTertiaryLabel)
                    .font(.title3)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: .cfSpacing8) {
                        Text(info.displayName)
                            .font(.cfHeadline)
                            .foregroundStyle(Color.cfLabel)
                        if info.isPopular {
                            Text("Popular")
                                .font(.cfCaption2)
                                .foregroundStyle(.white)
                                .padding(.horizontal, .cfSpacing8)
                                .padding(.vertical, 2)
                                .background(Color.cfAccent, in: Capsule())
                        }
                        if let pct = savingsPercent, pct > 0 {
                            Text("Save \(pct)%")
                                .font(.cfCaption2)
                                .foregroundStyle(Color.cfAccent)
                                .padding(.horizontal, .cfSpacing8)
                                .padding(.vertical, 2)
                                .background(Color.cfAccent.opacity(0.12), in: Capsule())
                        }
                    }
                    if let intro = info.introductoryOfferText {
                        Text(intro)
                            .font(.cfCaption)
                            .foregroundStyle(Color.cfAccent)
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text(info.displayPrice)
                        .font(.cfHeadline)
                        .foregroundStyle(Color.cfLabel)
                    Text("/ \(info.periodLabel)")
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
            }
            .padding(.cfSpacing16)
            .background(
                RoundedRectangle(cornerRadius: .cfRadius16)
                    .fill(Color.cfSecondaryBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: .cfRadius16)
                            .strokeBorder(
                                isSelected ? Color.cfAccent : Color.clear,
                                lineWidth: 2
                            )
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            "\(info.displayName), \(info.displayPrice) per \(info.periodLabel)" +
            (info.isPopular ? ", popular" : "") +
            (savingsPercent.map { ", save \($0) percent" } ?? "")
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - ProBenefit

/// The benefits shown when the server's own list is missing. Each is something
/// the server really keeps for Pro; highlights, notes, export, quizzes and
/// offline reading are free. The daily question limit is the server's to change,
/// so no number is stated.
enum ProBenefit: CaseIterable {
    case unlimitedBooks, narration, moreQuestions

    var iconName: String {
        switch self {
        case .unlimitedBooks:  return "books.vertical.fill"
        case .narration:       return "headphones"
        case .moreQuestions:   return "sparkles"
        }
    }

    var title: String {
        switch self {
        case .unlimitedBooks:  return String(localized: "Unlimited Books")
        case .narration:       return String(localized: "Narrated Chapters")
        case .moreQuestions:   return String(localized: "More Questions")
        }
    }

    var subtitle: String {
        switch self {
        case .unlimitedBooks:  return String(localized: "Start as many books as you like")
        case .narration:       return String(localized: "Listen to chapters that have narration")
        case .moreQuestions:   return String(localized: "A higher daily limit in Ask the Book")
        }
    }
}

// MARK: - Copy and links resolved through shared constants

/// The paywall footer's legal links (OD-21).
enum PaywallFooterLinks {
    static let terms = ChapterFlowWebLinks.terms
    static let privacy = ChapterFlowWebLinks.privacy
    static let appleStandardEULA = URL(
        string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/"
    )!
}

/// Copy of the already-Pro section for a non-Apple source. It names the source and
/// never sends the user to the web to manage, cancel, renew or pay (OD-11).
enum PaywallAlreadyProCopy {
    static func nonAppleSource(_ sourceDisplayName: String) -> String {
        String(localized: "Your Pro access comes from your \(sourceDisplayName).")
    }
}
