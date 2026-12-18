import SwiftUI
import CoreKit
import Networking
import SocialFeature

// MARK: - Remote kill switches (OD-19, CR2-…-10)

/// Reads the served kill switches and decides each surface's entry points.
///
/// - **Source.** The most recent config the app holds, fresh or cached:
///   `AppConfigService.config`, read and never written (that service is not
///   this file's). No config ever held means every surface is on.
/// - **Reach.** Feature views get the value through
///   `EnvironmentValues.featureFlags`, set by ``RemoteKillSwitchesModifier`` on
///   the ready root. The session graph's Listen predicate is built where no
///   view environment reaches, so it reads ``current``, which the same root binds.
/// - **Scope.** A switch hides entry points only. It deletes nothing and leaves
///   every other surface's navigation as it was.
@MainActor
final class RemoteKillSwitches {

    /// The process's one reader, bound to the app's config service at the ready root.
    static let shared = RemoteKillSwitches()

    /// The app environment owns the service; this reader only looks at it.
    private weak var configService: AppConfigService?

    init(configService: AppConfigService? = nil) {
        self.configService = configService
    }

    /// Points this reader at the app's config service. Idempotent.
    func bind(_ service: AppConfigService) {
        if configService !== service { configService = service }
    }

    /// The switches from the config the service holds now. Reading it inside a
    /// view or an observed predicate tracks the service's observable `config`.
    var flags: FeatureFlags { Self.flags(from: configService?.config) }

    /// ``shared``'s switches.
    static var current: FeatureFlags { shared.flags }

    /// The switches a config carries; every surface on for no config.
    nonisolated static func flags(from config: IOSAppConfig?) -> FeatureFlags {
        FeatureFlags(served: config?.featureFlags)
    }

    // MARK: Gate predicates — one per composition seam

    /// Narration: the single "offer Listen" predicate (W1-AUDIO-DOWNLOADS
    /// invariant 12) also needs the switch on. Composed in `SessionScope`.
    nonisolated static func offersListen(isPro: Bool, flags: FeatureFlags) -> Bool {
        isPro && flags.isEnabled(.audioNarration)
    }

    /// The reader's chapter-end Ask and passage "Ask about this":
    /// `ReadingFlowModel.offersAsk`.
    nonisolated static func offersAsk(hasDestination: Bool, flags: FeatureFlags) -> Bool {
        hasDestination && flags.isEnabled(.aiTutor)
    }

    /// The Profile row opens Insight Points when the remote switch permits it.
    /// The destination draws the cosmetics shop only for an explicit `shop: true`.
    nonisolated static func profileRoutes(_ routes: [ProfileRoute], flags: FeatureFlags) -> [ProfileRoute] {
        flags.isEnabled(.shop) ? routes : routes.filter { $0 != .insightPoints }
    }

    /// Whether a `partner` link may open the partners screen. When it may
    /// not, the route still opens, onto ``RemoteSurfaceUnavailableView``.
    nonisolated static func opensPartners(flags: FeatureFlags) -> Bool {
        flags.isEnabled(.social)
    }

    /// The pair-accept code Profile's accept sheet may see: the pending code,
    /// or nothing while partners are off (the sheet then never opens).
    nonisolated static func pairAcceptCode(pending: String, flags: FeatureFlags) -> String {
        opensPartners(flags: flags) ? pending : ""
    }

    /// Whether a pair-accept link is waiting on a surface that is switched off,
    /// so the shell shows "not available right now" instead of the sheet.
    nonisolated static func pairLinkIsUnavailable(pending: String, flags: FeatureFlags) -> Bool {
        !pending.isEmpty && !opensPartners(flags: flags)
    }
}

// MARK: - The ready-root modifier

/// Sets `EnvironmentValues.featureFlags` from the config service for every
/// screen under the ready root, sheets and covers included.
struct RemoteKillSwitchesModifier: ViewModifier {
    let service: AppConfigService

    func body(content: Content) -> some View {
        content.environment(\.featureFlags, RemoteKillSwitches.flags(from: service.config))
    }
}

extension View {
    /// Mounted once, on the ready root in `ConfiguredAppRootView`. Binds the
    /// shared reader as the root is built, before any screen under it asks.
    func remoteKillSwitches(
        _ service: AppConfigService,
        reader: RemoteKillSwitches = .shared
    ) -> some View {
        reader.bind(service)
        return modifier(RemoteKillSwitchesModifier(service: service))
    }
}

// MARK: - Where a link lands on a switched-off surface

/// What a link into a switched-off surface opens: a calm, non-crashing
/// "not available right now". It claims nothing about the reader's data,
/// which the switch leaves untouched.
struct RemoteSurfaceUnavailableView: View {
    var body: some View {
        ContentUnavailableView {
            Label("Not available right now", systemImage: "pause.circle")
        } description: {
            Text("Reading partners are turned off for the moment. Try again later.")
        }
        .accessibilityIdentifier("remote.surfaceUnavailable")
    }
}

#Preview("Partners switched off") {
    NavigationStack {
        RemoteSurfaceUnavailableView()
    }
}
