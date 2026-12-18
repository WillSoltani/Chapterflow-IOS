import CoreKit
import SettingsFeature
import SwiftUI

// MARK: - InvalidConfigurationGuidance (CR2-merged-candidate-build-02)

/// The copy `InvalidDevelopmentConfigurationView` draws under its issues.
///
/// A Debug build tells the developer how to fix `Secrets.xcconfig`. Every other
/// build names where to write, the one support address
/// (``SettingsFeature/SupportContact/address``, owner-open until the owner
/// supplies the final value; read through it so that value flows here too), and
/// asks for the support code the screen shows. Neither carries a configuration
/// value: the record they read holds only field and category names.
enum InvalidConfigurationGuidance {
    static func guidance(for configuration: AppBuildConfiguration) -> String {
        switch configuration {
        case .debug:
            "Copy Secrets.example.xcconfig to Secrets.xcconfig, replace every example API and Cognito value with your authorized development configuration, then rebuild the app."
        case .nonDebug:
            String(localized: "Email ChapterFlow support at \(SupportContact.address) and include the support code below.")
        }
    }

    /// The support-code line, e.g. "Support code: CF-CFG-001".
    static func supportCodeLine(_ code: String) -> LocalizedStringKey {
        "Support code: \(code)"
    }
}
