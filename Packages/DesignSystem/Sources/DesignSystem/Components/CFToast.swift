import SwiftUI

/// A floating notification pill anchored as an overlay (`.top` or `.bottom`).
///
/// On iOS/macOS 26+ uses Liquid Glass (`glassEffect(in: Capsule())`).
/// On older OS or when Reduce Transparency is enabled falls back to
/// a `.regularMaterial` or solid capsule.
public struct CFToast: View {
    public let message: String
    public let systemImage: String?

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(_ message: String, systemImage: String? = nil) {
        self.message = message
        self.systemImage = systemImage
    }

    public var body: some View {
        Group {
            // glassEffect(in:) ships with the iOS 26 SDK (Xcode 26 / Swift 6.1+).
            // The #if guard lets Xcode 16 compile the fallback path without knowing
            // about the new API; the runtime #available check handles older OS at run time.
#if swift(>=6.2)
            if #available(iOS 26, macOS 26, *) {
                label
                    .glassEffect(in: Capsule())
            } else {
                label
                    .background(
                        Capsule().fill(
                            reduceTransparency
                                ? AnyShapeStyle(Color.cfSecondaryBackground)
                                : AnyShapeStyle(.regularMaterial)
                        )
                    )
            }
#else
            label
                .background(
                    Capsule().fill(
                        reduceTransparency
                            ? AnyShapeStyle(Color.cfSecondaryBackground)
                            : AnyShapeStyle(.regularMaterial)
                    )
                )
#endif
        }
    }

    private var label: some View {
        HStack(spacing: .cfSpacing8) {
            if let icon = systemImage {
                Image(systemName: icon)
                    .font(.cfCaption)
                    .accessibilityHidden(true)
            }
            Text(message)
                .font(.cfFootnote)
                .lineLimit(1)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, .cfSpacing16)
        .padding(.vertical, .cfSpacing8)
    }
}

// MARK: - View modifier helper

public extension View {
    /// Presents a `CFToast` as a top overlay with an entrance/exit transition.
    func cfToast(
        _ message: String,
        systemImage: String? = nil,
        isPresented: Bool,
        announcesPresentation: Bool = false
    ) -> some View {
        modifier(CFToastOverlay(
            message: message, systemImage: systemImage,
            isPresented: isPresented, announcesPresentation: announcesPresentation
        ))
    }
}

private struct CFToastOverlay: ViewModifier {
    let message: String
    let systemImage: String?
    let isPresented: Bool
    let announcesPresentation: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if isPresented {
                CFToast(message, systemImage: systemImage)
                    .padding(.top, .cfSpacing8)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .cfAnnouncement(isPresented && announcesPresentation ? message : nil)
        .cfAnimation(Motion.standard, value: isPresented, reduceMotion: reduceMotion)
    }
}

// MARK: - Preview

#Preview("CFToast") {
    VStack(spacing: .cfSpacing24) {
        CFToast("Chapter saved to library", systemImage: "checkmark.circle.fill")
        CFToast("No internet connection", systemImage: "wifi.slash")
        CFToast("Syncing…")
    }
    .padding(.cfSpacing24)
}

#Preview("CFToast overlay") {
    @Previewable @State var show = false
    ZStack {
        Color.cfBackground.ignoresSafeArea()
        Button("Toggle Toast") { show.toggle() }
    }
    .cfToast("Reading progress saved", systemImage: "checkmark", isPresented: show)
}
