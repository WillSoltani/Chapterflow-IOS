import SwiftUI

/// A full-region error treatment (DESIGN_LANGUAGE_SPEC §State treatments).
///
/// Shows a human sentence and a single retry action; any technical detail lives
/// behind a disclosure so raw error codes/domains never reach the primary UI
/// (aligns WP-NET-02's `UserFacingError`). The caller supplies already-humanized
/// copy — this view stores no raw `Error`.
public struct CFErrorState: View {
    private let title: String
    private let message: String
    private let systemImage: String
    private let retryLabel: String?
    private let retry: (() -> Void)?
    private let detail: String?

    @State private var detailExpanded = false

    public init(
        title: String = "Something went wrong",
        message: String,
        systemImage: String = "exclamationmark.triangle",
        retryLabel: String? = "Try Again",
        detail: String? = nil,
        retry: (() -> Void)? = nil
    ) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.retryLabel = retryLabel
        self.detail = detail
        self.retry = retry
    }

    public var body: some View {
        VStack(spacing: Space.md) {
            Image(systemName: systemImage)
                .font(.cf(.title))
                .foregroundStyle(Color.cfStateDanger)
                .accessibilityHidden(true)

            VStack(spacing: Space.xs) {
                Text(title)
                    .cfTextStyle(.titleS)
                    .foregroundStyle(Color.cfContentPrimary)
                    .multilineTextAlignment(.center)

                Text(message)
                    .cfTextStyle(.callout)
                    .foregroundStyle(Color.cfContentSecondary)
                    .multilineTextAlignment(.center)
            }

            if let retryLabel, let retry {
                Button(retryLabel, action: retry)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.cfAccent)
            }

            if let detail, !detail.isEmpty {
                DisclosureGroup(isExpanded: $detailExpanded) {
                    Text(detail)
                        .cfTextStyle(.footnote)
                        .foregroundStyle(Color.cfContentTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                } label: {
                    Text("Details")
                        .cfTextStyle(.footnote)
                        .foregroundStyle(Color.cfContentSecondary)
                }
                .tint(Color.cfContentSecondary)
                .padding(.top, Space.xs)
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Preview

#Preview("CFErrorState — with detail") {
    CFErrorState(
        message: "We couldn't load your library. Check your connection and try again.",
        detail: "requestId: 8f21c… · status 503",
        retry: {}
    )
}

#Preview("CFErrorState — no retry") {
    CFErrorState(
        title: "Reader unavailable",
        message: "This chapter couldn't open just now.",
        retryLabel: nil
    )
}
