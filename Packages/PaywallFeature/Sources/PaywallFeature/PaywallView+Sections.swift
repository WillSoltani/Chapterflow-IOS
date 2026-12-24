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

// MARK: - BenefitRow

/// One line of the benefits list, from the server or built in. The symbol sits
/// beside the words, and above them at accessibility sizes, where the words
/// need the whole width. The words arrive finished: written by the server, or
/// already localized.
struct BenefitRow: View {
    let iconName: String
    let title: String
    var subtitle: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Grows with the symbol, so the symbol never runs into the words.
    @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = .cfIconSmall

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                symbol
                words
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, .cfSpacing4)
        } else {
            HStack(spacing: .cfSpacing12) {
                symbol.frame(width: symbolWidth)
                words
            }
        }
    }

    private var symbol: some View {
        Image(systemName: iconName)
            .foregroundStyle(Color.cfAccent)
            .accessibilityHidden(true)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: .cfSpacing2) {
            Text(verbatim: title)
                .font(.cfHeadline)
                .foregroundStyle(Color.cfLabel)
            if let subtitle {
                Text(verbatim: subtitle)
                    .font(.cfFootnote)
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
        }
    }
}

// MARK: - ProductOptionRow

/// One plan to choose. The price stands at the trailing edge; at accessibility
/// sizes every part takes its own line, so no word is broken.
struct ProductOptionRow: View {
    let info: StoreProductInfo
    let isSelected: Bool
    let savingsPercent: Int?
    let onTap: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var hasBadges: Bool { info.isPopular || (savingsPercent ?? 0) > 0 }

    var body: some View {
        Button(action: onTap) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    stackedContent
                } else {
                    inlineContent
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

    /// The marks stand beside the name, or under it when they do not fit. The
    /// price stays on the name's line, so the parts read in order either way.
    private var inlineContent: some View {
        HStack(spacing: .cfSpacing12) {
            selectionSymbol
            VStack(alignment: .leading, spacing: .cfSpacing2) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: .cfSpacing8) {
                        name
                        badges
                        Spacer(minLength: .cfSpacing4)
                        VStack(alignment: .trailing, spacing: .cfSpacing2) {
                            price
                            period
                        }
                    }
                    VStack(alignment: .leading, spacing: .cfSpacing4) {
                        HStack(alignment: .firstTextBaseline, spacing: .cfSpacing12) {
                            name.frame(maxWidth: .infinity, alignment: .leading)
                            price.fixedSize()
                        }
                        HStack(spacing: .cfSpacing12) {
                            badges
                            Spacer(minLength: 0)
                            period.fixedSize()
                        }
                    }
                }
                introductoryOffer
            }
        }
    }

    private var stackedContent: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            selectionSymbol
            name
            badges
            introductoryOffer
            VStack(alignment: .leading, spacing: .cfSpacing2) {
                price
                period
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var selectionSymbol: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(isSelected ? Color.cfAccent : Color.cfTertiaryLabel)
            .font(.title3)
            .accessibilityHidden(true)
    }

    private var name: some View {
        Text(info.displayName)
            .font(.cfHeadline)
            .foregroundStyle(Color.cfLabel)
    }

    @ViewBuilder private var badges: some View {
        if hasBadges {
            PlanBadges(isPopular: info.isPopular, savingsPercent: savingsPercent)
        }
    }

    @ViewBuilder private var introductoryOffer: some View {
        if let intro = info.introductoryOfferText {
            Text(intro)
                .font(.cfCaption)
                .foregroundStyle(Color.cfAccent)
        }
    }

    private var price: some View {
        Text(info.displayPrice)
            .font(.cfHeadline)
            .foregroundStyle(Color.cfLabel)
    }

    private var period: some View {
        Text("/ \(info.periodLabel)")
            .font(.cfCaption)
            .foregroundStyle(Color.cfSecondaryLabel)
    }
}

// MARK: - PlanBadges

/// The marks beside or under a plan's name, on one line when they fit.
struct PlanBadges: View {
    let isPopular: Bool
    let savingsPercent: Int?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: .cfSpacing8) { marks }
            VStack(alignment: .leading, spacing: .cfSpacing4) { marks }
        }
        .font(.cfCaption2)
    }

    @ViewBuilder private var marks: some View {
        if isPopular {
            Text("Popular")
                .foregroundStyle(.white)
                .padding(.horizontal, .cfSpacing8)
                .padding(.vertical, .cfSpacing2)
                .background(Color.cfAccent, in: Capsule())
        }
        if let savingsPercent, savingsPercent > 0 {
            Text("Save \(savingsPercent)%")
                .foregroundStyle(Color.cfAccent)
                .padding(.horizontal, .cfSpacing8)
                .padding(.vertical, .cfSpacing2)
                .background(Color.cfAccent.opacity(0.12), in: Capsule())
        }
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

/// The text of the overlay shown when a purchase is confirmed.
enum PaywallPurchasedCopy {
    static let message = String(localized: "Your subscription is active. Start any book you like.")
}

/// Copy of the already-Pro section for a non-Apple source. It names the source and
/// never sends the user to the web to manage, cancel, renew or pay (OD-11).
enum PaywallAlreadyProCopy {
    static func nonAppleSource(_ sourceDisplayName: String) -> String {
        String(localized: "Your Pro access comes from your \(sourceDisplayName).")
    }
}
