import SwiftUI
import Models
import DesignSystem
import Observation

/// Renders public remote artwork over the book's generated fallback when available.
///
/// The design is an emoji centred on a vertical gradient derived from the
/// `cover.color` hex string — the dominant-color placeholder the real artwork
/// cross-fades over (0.2s) once loaded (DESIGN_LANGUAGE_SPEC §State treatments).
/// Falls back to a neutral DesignSystem fill when the cover data is absent or the
/// hex cannot be parsed.
///
/// Two layout modes:
/// - fixed `size` (default): a `size × size*aspect` cover, used in rows/heroes.
/// - `fillsWidth`: fills the available width at the given `aspect`, used in the
///   adaptive editorial shelf grid (DESIGN_LANGUAGE_SPEC §Spacing: covers 2:3).
public struct BookCoverView: View {

    let cover: Cover?
    let coverImageURL: String?
    let size: CGFloat
    /// Height ÷ width. Default `1.4` preserves existing row/hero geometry; the
    /// editorial cover ratio is `CFCoverMetrics.editorialAspect` (2:3 = 1.5).
    let aspect: CGFloat
    /// When true the cover fills the available width instead of using `size`.
    let fillsWidth: Bool
    private let artworkLoader: any BookArtworkLoading

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artworkState: BookArtworkViewState
    @State private var measuredWidth: CGFloat = 0

    public init(
        cover: Cover?,
        coverImageURL: String? = nil,
        size: CGFloat = 56,
        aspect: CGFloat = CFCoverMetrics.rowAspect,
        fillsWidth: Bool = false
    ) {
        self.cover = cover
        self.coverImageURL = coverImageURL
        self.size = size
        self.aspect = aspect
        self.fillsWidth = fillsWidth
        artworkLoader = BookArtworkLoader.shared
        _artworkState = State(initialValue: BookArtworkViewState())
    }

    init(
        cover: Cover?,
        coverImageURL: String?,
        size: CGFloat,
        aspect: CGFloat = CFCoverMetrics.rowAspect,
        fillsWidth: Bool = false,
        artworkLoader: any BookArtworkLoading,
        artworkState: BookArtworkViewState = BookArtworkViewState()
    ) {
        self.cover = cover
        self.coverImageURL = coverImageURL
        self.size = size
        self.aspect = aspect
        self.fillsWidth = fillsWidth
        self.artworkLoader = artworkLoader
        _artworkState = State(initialValue: artworkState)
    }

    public var body: some View {
        if fillsWidth {
            fillingCover
        } else {
            fixedCover
        }
    }

    // MARK: - Fixed-size cover (rows / hero)

    private var fixedCover: some View {
        coverStack(width: size, height: size * aspect)
            .frame(width: size, height: size * aspect)
            .clipShape(RoundedRectangle(cornerRadius: CFCornerRadius.cover, style: .continuous))
            .animation(
                reduceMotion ? nil : Motion.quick,
                value: artworkState.image(for: request(width: size)) != nil
            )
            .task(id: request(width: size)) {
                await artworkState.load(request: request(width: size), using: artworkLoader)
            }
            .accessibilityHidden(true)
    }

    // MARK: - Width-filling cover (editorial grid)

    private var fillingCover: some View {
        Rectangle()
            .fill(Color.clear)
            .aspectRatio(1 / aspect, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let width = proxy.size.width
                    coverStack(width: width, height: width * aspect)
                        .frame(width: width, height: width * aspect)
                        .onAppear { measuredWidth = width }
                        .onChange(of: width) { _, newValue in measuredWidth = newValue }
                }
            }
            // 8pt cover radius per spec (DESIGN_LANGUAGE_SPEC §Materials/radius).
            .clipShape(RoundedRectangle(cornerRadius: CFCornerRadius.cover, style: .continuous))
            .animation(
                reduceMotion ? nil : Motion.quick,
                value: artworkState.image(for: request(width: measuredWidth)) != nil
            )
            .task(id: request(width: measuredWidth)) {
                await artworkState.load(request: request(width: measuredWidth), using: artworkLoader)
            }
            .accessibilityHidden(true)
    }

    // MARK: - Shared content

    private func coverStack(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            fallback(width: width)

            if let image = artworkState.image(for: request(width: width)) {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
                    .transition(.opacity)
            }
        }
    }

    // MARK: - Derived

    private func request(width: CGFloat) -> BookArtworkRequest? {
        guard let coverImageURL, width > 0 else { return nil }
        return BookArtworkRequest(
            rawURL: coverImageURL,
            pixelWidth: Int(ceil(width * displayScale)),
            pixelHeight: Int(ceil(width * aspect * displayScale))
        )
    }

    private func fallback(width: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: CFCornerRadius.cover, style: .continuous)
                .fill(gradient)
            Text(cover?.emoji ?? "📖")
                .font(.system(size: max(width, 1) * 0.45))
                .minimumScaleFactor(0.5)
        }
    }

    private var gradient: LinearGradient {
        let base = parseHex(cover?.color) ?? Color.cfSecondaryFill
        return LinearGradient(
            colors: [base.opacity(0.95), base.opacity(0.65)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private func parseHex(_ hex: String?) -> Color? {
        guard let hex else { return nil }
        let clean = hex.trimmingCharacters(in: .init(charactersIn: "#"))
        guard clean.count == 6, let rgb = UInt64(clean, radix: 16) else { return nil }
        return Color(
            red:   Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8)  & 0xFF) / 255,
            blue:  Double( rgb        & 0xFF) / 255
        )
    }
}

/// Canonical cover aspect ratios (height ÷ width).
public enum CFCoverMetrics {
    /// Compact row/hero covers (existing geometry, kept for continuity).
    public static let rowAspect: CGFloat = 1.4
    /// Editorial shelf covers — 2:3 portrait per DESIGN_LANGUAGE_SPEC §Spacing.
    public static let editorialAspect: CGFloat = 3.0 / 2.0
    /// Minimum adaptive grid column width for book shelves (spec §Spacing).
    public static let shelfColumnMinimum: CGFloat = 156
}

struct BookArtworkRequest: Hashable, Sendable {
    let rawURL: String
    let pixelWidth: Int
    let pixelHeight: Int

    var pixelSize: CGSize {
        CGSize(width: pixelWidth, height: pixelHeight)
    }
}

@MainActor
@Observable
final class BookArtworkViewState {
    private(set) var image: CGImage?
    private(set) var publishedRequest: BookArtworkRequest?
    private var generation = 0

    func image(for request: BookArtworkRequest?) -> CGImage? {
        guard publishedRequest == request else { return nil }
        return image
    }

    func load(request: BookArtworkRequest?, using loader: any BookArtworkLoading) async {
        generation += 1
        let loadGeneration = generation
        image = nil
        publishedRequest = nil

        guard let request else { return }
        let loadedImage = await loader.image(for: request.rawURL, pixelSize: request.pixelSize)
        guard !Task.isCancelled, generation == loadGeneration else { return }

        image = loadedImage
        publishedRequest = loadedImage == nil ? nil : request
    }

    func seed(image: CGImage, for request: BookArtworkRequest) {
        generation += 1
        self.image = image
        publishedRequest = request
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Cover sizes", traits: .sizeThatFitsLayout) {
    HStack(spacing: 16) {
        BookCoverView(cover: PreviewData.atomicHabits.cover, size: 40)
        BookCoverView(cover: PreviewData.deepWork.cover, size: 56)
        BookCoverView(cover: PreviewData.thinkingFastAndSlow.cover, size: 72)
        BookCoverView(cover: nil, size: 56)
    }
    .padding()
}

#Preview("Editorial 2:3 fill", traits: .sizeThatFitsLayout) {
    LazyVGrid(columns: [GridItem(.adaptive(minimum: 156), spacing: .cfSpacing16)], spacing: .cfSpacing16) {
        BookCoverView(cover: PreviewData.atomicHabits.cover, aspect: CFCoverMetrics.editorialAspect, fillsWidth: true)
        BookCoverView(cover: PreviewData.deepWork.cover, aspect: CFCoverMetrics.editorialAspect, fillsWidth: true)
    }
    .padding()
}

#Preview("Dark mode", traits: .sizeThatFitsLayout) {
    HStack(spacing: 16) {
        BookCoverView(cover: PreviewData.atomicHabits.cover, size: 56)
        BookCoverView(cover: PreviewData.deepWork.cover, size: 56)
    }
    .padding()
    .preferredColorScheme(.dark)
}
#endif
