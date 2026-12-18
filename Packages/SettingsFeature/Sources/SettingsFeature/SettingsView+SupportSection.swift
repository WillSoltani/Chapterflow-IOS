import SwiftUI
import DesignSystem
import CoreKit

// MARK: - Support (CL-170, OD-18)

/// The one support address (OD-18). A placeholder until the owner supplies the
/// final address; change it here and nowhere else.
public enum SupportContact {
    public static let address = "support@chapterflow.ca"

    /// A `mailto:` link to ``address`` whose body carries the app version and
    /// build and nothing else: no account identifier, email, token or device
    /// identifier. It takes only those two values, so nothing account-scoped
    /// can reach it.
    static func mailtoURL(version: String, build: String) -> URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = address
        components.queryItems = [
            URLQueryItem(name: "subject", value: String(localized: "ChapterFlow support")),
            URLQueryItem(
                name: "body",
                value: String(localized: "\n\n—\nChapterFlow \(version) (build \(build))")
            )
        ]
        return components.url
    }
}

extension SettingsView {

    /// Contact Support (email, prefilled with the app version only) and the
    /// support page on the web app.
    var supportSection: some View {
        Section {
            let version = AppVersionInfo.current
            if let mail = SupportContact.mailtoURL(version: version.version, build: version.build) {
                Link(destination: mail) {
                    Label("Contact Support", systemImage: "envelope")
                        .foregroundStyle(Color.cfLabel)
                }
                .accessibilityLabel("Contact Support by email")
                .accessibilityHint("Opens an email to \(SupportContact.address) with the app version filled in")
            }

            Link(destination: ChapterFlowWebLinks.support) {
                Label("Help & Support Website", systemImage: "questionmark.circle")
                    .foregroundStyle(Color.cfLabel)
            }
            .accessibilityLabel("Open ChapterFlow support website in browser")
        } header: {
            Text("Support")
        } footer: {
            Text("The email includes this app's version and build, and nothing about your account.")
                .foregroundStyle(.secondary)
        }
    }
}
