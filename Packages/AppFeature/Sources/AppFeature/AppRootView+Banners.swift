import AuthKit
import CoreKit
import DesignSystem
import SwiftUI

// MARK: - Session status indicator

/// The one non-blocking shell indicator for the signed-in session's health
/// (W4-SESSION-NETWORK Invariants 4 and 18). At most one shows at a time.
///
/// A session restored from local evidence says only what the app measured
/// (V4-06): "offline" when the device's network path was measured unavailable,
/// otherwise that the sign-in is not confirmed yet. A restore deadline on a
/// live network, or a local-degrade failure, is not "offline".
enum SessionStatusIndicator: Equatable {
    /// Restored from local evidence, and the device measured no network path.
    case offline
    /// Restored from local evidence while a network path exists or has not
    /// been measured: all that is known is that nothing verified the session.
    case unverified
    /// The server's sign-in verifier was unavailable (503
    /// `verifier_unavailable`); clears on the next authenticated success.
    case reconnecting

    /// A local-evidence session never reads "Reconnecting…", even while a
    /// verifier outage is also recorded; a verified session shows nothing.
    /// `hasNetworkPath` is `false` only when reachability measured no path;
    /// `nil` is unmeasured.
    static func resolve(
        authState: AuthState,
        isRestoredFromLocalEvidence: Bool,
        hasNetworkPath: Bool?
    ) -> SessionStatusIndicator? {
        switch authState {
        case .signedIn, .reauthRequired, .reconnecting:
            if isRestoredFromLocalEvidence { return hasNetworkPath == false ? .offline : .unverified }
            return authState == .reconnecting ? .reconnecting : nil
        case .unknown, .signedOut:
            return nil
        }
    }

    @MainActor
    init?(session: SessionManager, hasNetworkPath: Bool?) {
        guard let indicator = Self.resolve(
            authState: session.authState,
            isRestoredFromLocalEvidence: session.isRestoredFromLocalEvidence,
            hasNetworkPath: hasNetworkPath
        ) else { return nil }
        self = indicator
    }
}

/// Mounts whichever ``SessionStatusIndicator`` applies over the tab shell.
struct SessionStatusOverlay: View {
    let session: SessionManager
    /// The measured network path; `nil` reads the shell's reachability.
    var hasNetworkPath: Bool?
    @Environment(ReachabilityService.self) private var reachability: ReachabilityService?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let indicator = SessionStatusIndicator(
            session: session,
            hasNetworkPath: hasNetworkPath ?? reachability?.isConnected
        )
        Group {
            switch indicator {
            case .offline?:
                OfflineSessionBanner()
            case .unverified?:
                UnverifiedSessionBanner()
            case .reconnecting?:
                ReconnectingBanner()
            case nil:
                EmptyView()
            }
        }
        .animation(reduceMotion ? nil : .spring, value: indicator)
    }
}

// MARK: - Offline banner

/// The copy of the local-evidence indicator on a device with no network path.
/// It claims only what is true offline: the books shown are the ones saved on
/// this device.
enum OfflineSessionContent {
    static let message: LocalizedStringResource = "You're offline. Showing saved books."
}

/// A floating pill shown while the session rests on local evidence and the
/// device has no network path.
struct OfflineSessionBanner: View {
    var body: some View {
        SessionStatusPill(systemImage: "wifi.slash", message: OfflineSessionContent.message)
    }
}

#Preview("Offline banner") {
    OfflineSessionBanner()
}

// MARK: - Unverified banner

/// The copy of the local-evidence indicator when the device has a network
/// path, or none was measured: the only known fact is that nothing has
/// confirmed the sign-in yet.
enum UnverifiedSessionContent {
    static let message: LocalizedStringResource = "Your sign-in isn't confirmed yet."
}

/// A floating pill shown while the session rests on local evidence and the
/// app cannot say the device is offline.
struct UnverifiedSessionBanner: View {
    var body: some View {
        SessionStatusPill(systemImage: "person.badge.clock", message: UnverifiedSessionContent.message)
    }
}

#Preview("Unverified banner") {
    UnverifiedSessionBanner()
}

/// The pill both local-evidence indicators draw.
private struct SessionStatusPill: View {
    let systemImage: String
    let message: LocalizedStringResource
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: systemImage)
                .font(.cf(.caption))
                .accessibilityHidden(true)
            Text(message).font(.cf(.footnote))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, .cfSpacing16)
        .padding(.vertical, .cfSpacing8)
        .background(bannerBackground, in: Capsule())
        .padding(.top, .cfSpacing8)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(message))
    }

    private var bannerBackground: some ShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(Color.cfSecondaryBackground)
            : AnyShapeStyle(.regularMaterial)
    }
}

// MARK: - Reconnecting banner

/// A floating glass pill shown when the app is attempting to reconnect.
struct ReconnectingBanner: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: .cfSpacing8) {
            ProgressView().scaleEffect(0.8)
            Text("Reconnecting…").font(.cfFootnote)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, .cfSpacing16)
        .padding(.vertical, .cfSpacing8)
        .background(bannerBackground, in: Capsule())
        .padding(.top, .cfSpacing8)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityLabel("Reconnecting to the server")
    }

    private var bannerBackground: some ShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(Color.cfSecondaryBackground)
            : AnyShapeStyle(.regularMaterial)
    }
}

// MARK: - Reading Focus overlay

/// Full-screen overlay shown over the Profile/social tab when Reading Focus is
/// active. Communicates the suppression clearly and lets the user navigate to
/// reading content without disabling Focus.
struct ReadingFocusOverlayView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let onGoToLibrary: () -> Void

    var body: some View {
        VStack(spacing: .cfSpacing24) {
            Image(systemName: "book.pages")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(Color.cfAccent)
            VStack(spacing: .cfSpacing8) {
                Text("Reading Focus Active")
                    .font(.cfTitle3)
                    .foregroundStyle(Color.cfLabel)
                Text("Social features are hidden while your Focus is on.")
                    .font(.cfBody)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }
            Button(action: onGoToLibrary) {
                Label("Go to Library", systemImage: "books.vertical")
                    .font(.cfHeadline)
                    .padding(.horizontal, .cfSpacing24)
                    .padding(.vertical, .cfSpacing12)
                    .background(Color.cfAccent, in: RoundedRectangle(cornerRadius: .cfRadius12))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if reduceTransparency {
                Color.cfBackground.ignoresSafeArea()
            } else {
                Rectangle().fill(.ultraThickMaterial).ignoresSafeArea()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Reading Focus is active. Social features are hidden.")
    }
}

// MARK: - Extension inbox banner

/// A floating pill stating what the last extension-outbox drain did.
///
/// It used to say "N items saved to Notebook" — for a build that placed nothing
/// in a Notebook and never showed the banner at all, since the drain set its
/// count to zero on every pass. It now reports the counts the drain measured,
/// distinguishes captures that were filed from captures that are waiting, and
/// opens the screen where each one's standing is stated.
struct ExtensionInboxBanner: View {
    let summary: CaptureImportSummary
    let onOpen: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: .cfSpacing8) {
                Image(systemName: symbol)
                    .font(.cfCaption.weight(.semibold))
                    .foregroundStyle(Color.cfAccent)
                Text(message)
                    .font(.cfFootnote)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, .cfSpacing16)
            .padding(.vertical, .cfSpacing8)
            .frame(minHeight: 44)
            .background(bannerBackground, in: Capsule())
            .padding(.top, .cfSpacing8)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(message)
        .accessibilityHint("Opens your captures.")
    }

    private var symbol: String {
        if summary.sharedStorageIsUnavailable { return "questionmark.folder" }
        return summary.needsAttention ? "tray.full" : "square.and.arrow.down"
    }

    /// Says only what the drain measured. A capture that is held is never
    /// reported as saved, and a drain that saved nothing does not imply it did.
    private var message: LocalizedStringKey {
        let waiting = summary.held.count + summary.quarantinedRowCount
        // Nothing was read, so no count exists to state. "0 captures waiting"
        // would be a number this drain never measured — and, on the one path
        // where the App Group could not be opened at all, the exact false
        // reassurance the import seam is built to refuse.
        if summary.sharedStorageIsUnavailable, waiting == 0, summary.importedCount == 0 {
            return "Couldn't check your saved items"
        }
        if summary.importedCount > 0 && waiting > 0 {
            return "^[\(summary.importedCount) capture](inflect: true) saved · ^[\(waiting) waiting](inflect: true)"
        }
        if summary.importedCount > 0 {
            return "^[\(summary.importedCount) capture](inflect: true) saved to ChapterFlow"
        }
        return "^[\(waiting) capture](inflect: true) waiting"
    }

    private var bannerBackground: some ShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(Color.cfSecondaryBackground)
            : AnyShapeStyle(.regularMaterial)
    }
}
