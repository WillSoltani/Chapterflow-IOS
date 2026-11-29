import Foundation

// MARK: - Acknowledgements (CR1-release-binary-hygiene-07)

/// The open-source licences of every Swift package the app links, as
/// `scripts/release/generate_acknowledgements.py` writes them into the bundled
/// `Acknowledgements.json`: one entry per pin of the workspace `Package.resolved`,
/// with the pin's version (or revision) and the package's licence and NOTICE
/// texts copied verbatim from its checkout. Nothing here is fetched or derived
/// at run time.
public struct Acknowledgements: Decodable, Equatable, Sendable {
    /// One linked package.
    public struct Package: Decodable, Equatable, Sendable, Identifiable {
        /// The package's identity in `Package.resolved`.
        public let identity: String
        /// The repository the pin resolves from, verbatim.
        public let location: String
        /// The pinned version; `nil` when the pin names only a revision.
        public let version: String?
        /// The pinned commit, present only when the pin has no version.
        public let revision: String?
        /// The licence file's name in the checkout (`LICENSE`, `LICENSE.txt`, …).
        public let licenseFile: String
        /// The licence, verbatim.
        public let licenseText: String
        /// The NOTICE file, verbatim, when the package ships one (Apache-2.0 §4).
        public let noticeText: String?

        public var id: String { identity }

        /// The repository's own name (`SQLite.swift`, `swift-nio`), read from
        /// ``location``; the identity when the location has no path.
        public var displayName: String {
            var name = location.split(separator: "/").last.map(String.init) ?? identity
            if name.hasSuffix(".git") { name.removeLast(4) }
            return name.isEmpty ? identity : name
        }

        /// The version as the row states it: the pinned version, or the first
        /// seven characters of the pinned commit.
        public var versionLabel: String {
            if let version { return version }
            if let revision { return String(revision.prefix(7)) }
            return ""
        }
    }

    public let schemaVersion: Int
    /// The `Package.resolved` the entries were generated from, repository-relative.
    public let source: String
    public let packages: [Package]

    /// The schema this build reads.
    public static let supportedSchemaVersion = 1

    /// Why the bundled acknowledgements could not be read.
    public enum LoadError: Error, Equatable {
        case missing
        case unreadable
        case unsupportedSchema(Int)
    }

    /// Decodes `Acknowledgements.json` from `bundle` (SettingsFeature's own by
    /// default). A missing, malformed or newer-schema resource throws: the
    /// screen then says the licences could not be shown, never an empty list.
    static func load(from bundle: Bundle = .module) throws -> Acknowledgements {
        guard let url = bundle.url(forResource: "Acknowledgements", withExtension: "json") else {
            throw LoadError.missing
        }
        let decoded: Acknowledgements
        do {
            decoded = try JSONDecoder().decode(Acknowledgements.self, from: Data(contentsOf: url))
        } catch {
            throw LoadError.unreadable
        }
        guard decoded.schemaVersion == supportedSchemaVersion else {
            throw LoadError.unsupportedSchema(decoded.schemaVersion)
        }
        return decoded
    }
}
