import SwiftUI
import DesignSystem

// MARK: - AcknowledgementsView (CR1-release-binary-hygiene-07)

/// The open-source licences of every Swift package the app links, reached from
/// Settings ▸ About (signed-in and guest alike). Each row names a package and
/// its pinned version and opens its licence (and NOTICE, when it ships one),
/// verbatim, from the bundled `Acknowledgements.json`. It reads nothing from the
/// network. When the bundled list cannot be read the screen says so; it never
/// shows an empty list in its place.
struct AcknowledgementsView: View {
    @Environment(\.dismiss) private var dismiss

    private let content: Result<Acknowledgements, Acknowledgements.LoadError>

    init(content: Result<Acknowledgements, Acknowledgements.LoadError>? = nil) {
        self.content = content ?? Result {
            try Acknowledgements.load()
        }.mapError { $0 as? Acknowledgements.LoadError ?? .unreadable }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch content {
                case .success(let acknowledgements):
                    packageList(acknowledgements.packages)
                case .failure:
                    unavailable
                }
            }
            .navigationTitle("Acknowledgements")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityHint("Closes the acknowledgements")
                }
            }
        }
    }

    private func packageList(_ packages: [Acknowledgements.Package]) -> some View {
        List {
            Section {
                ForEach(packages) { package in
                    NavigationLink {
                        AcknowledgementDetailView(package: package)
                    } label: {
                        AcknowledgementRow(package: package)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(package.displayName), version \(package.versionLabel)")
                    .accessibilityHint("Shows this package's licence")
                }
            } footer: {
                Text("ChapterFlow is built with these open-source packages. Each one's licence is reproduced as its authors published it.")
                    .font(.cf(.footnote))
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
        }
    }

    private var unavailable: some View {
        VStack(spacing: .cfSpacing12) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.cf(.titleXL))
                .foregroundStyle(Color.cfTertiaryLabel)
                .accessibilityHidden(true)
            Text("Acknowledgements Unavailable")
                .font(.cf(.headline))
                .foregroundStyle(Color.cfLabel)
            Text("This build couldn't read its list of open-source licences.")
                .font(.cf(.body))
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
        }
        .padding(.cfSpacing24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.cfGroupedBackground)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Row

private struct AcknowledgementRow: View {
    let package: Acknowledgements.Package

    var body: some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            Text(package.displayName)
                .font(.cf(.body))
                .foregroundStyle(Color.cfLabel)
            Text(package.versionLabel)
                .font(.cf(.footnote).monospacedDigit())
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .frame(maxWidth: .infinity, minHeight: .cfIconLarge, alignment: .leading)
    }
}

// MARK: - Detail

private struct AcknowledgementDetailView: View {
    let package: Acknowledgements.Package

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: .cfSpacing16) {
                licenceBlock(heading: package.licenseFile, text: package.licenseText)
                if let notice = package.noticeText {
                    licenceBlock(heading: "NOTICE", text: notice)
                }
            }
            .padding(.cfSpacing16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.cfGroupedBackground)
        .navigationTitle(package.displayName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func licenceBlock(heading: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Text(verbatim: heading)
                .font(.cf(.headline))
                .foregroundStyle(Color.cfLabel)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: text)
                .font(.cf(.footnote).monospaced())
                .foregroundStyle(Color.cfSecondaryLabel)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Previews

#if DEBUG
private extension Acknowledgements {
    static let preview = Acknowledgements(
        schemaVersion: 1,
        source: "ChapterFlow.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
        packages: [
            Package(
                identity: "swift-log", location: "https://github.com/apple/swift-log.git", version: "1.14.0",
                revision: nil, licenseFile: "LICENSE.txt", licenseText: "Apache License\nVersion 2.0, January 2004",
                noticeText: "The SwiftLog Project\n===================="
            ),
            Package(
                identity: "sqlite.swift", location: "https://github.com/stephencelis/SQLite.swift.git",
                version: nil, revision: "392dd6058624d9f6c5b4c769d165ddd8c7293394", licenseFile: "LICENSE.txt",
                licenseText: "MIT License", noticeText: nil
            ),
        ]
    )
}

#Preview("Acknowledgements — bundled") {
    AcknowledgementsView()
}

#Preview("Acknowledgements — sample, dark · AX3") {
    AcknowledgementsView(content: .success(.preview))
        .preferredColorScheme(.dark)
        .dynamicTypeSize(.accessibility3)
}

#Preview("Acknowledgements — unavailable") {
    AcknowledgementsView(content: .failure(.missing))
}
#endif
