// Render-guard snapshot tests for the Social profile screen.
//
// Deterministic & hermetic: renders the real screen off-screen with
// `ImageRenderer` (fed by `FakeSocialRepository` — no network, no live clock)
// and asserts a non-empty bitmap. No reference image is committed, so it can't
// flake across renderer versions / CI hosts while still catching layout traps
// and crashes across the light / dark / Dynamic-Type / device-size matrix.
// See docs/VISUAL-QA.md.

import Foundation
import Models
import SwiftUI
import Testing
@testable import SocialFeature

// MARK: - Shared render-guard harness

@MainActor
private func assertRenders(
    _ view: some View,
    _ label: Comment,
    size: CGSize = RenderDevice.phone
) {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 2
#if canImport(AppKit)
    #expect(renderer.nsImage != nil, label)
#else
    #expect(renderer.uiImage != nil, label)
#endif
}

private enum RenderDevice {
    static let se = CGSize(width: 320, height: 568)
    static let phone = CGSize(width: 393, height: 852)
    static let proMax = CGSize(width: 440, height: 956)
    static let ipad = CGSize(width: 834, height: 1112)
}

@MainActor
private func assertMatrix<V: View>(_ name: String, _ make: () -> V) {
    assertRenders(make().environment(\.colorScheme, .light), "\(name) — light")
    assertRenders(make().environment(\.colorScheme, .dark), "\(name) — dark")
    assertRenders(make().environment(\.dynamicTypeSize, .xSmall), "\(name) — XS type")
    assertRenders(make().environment(\.dynamicTypeSize, .accessibility5), "\(name) — AX5 type")
    assertRenders(make(), "\(name) — iPhone SE", size: RenderDevice.se)
    assertRenders(make(), "\(name) — Pro Max", size: RenderDevice.proMax)
    assertRenders(make(), "\(name) — iPad", size: RenderDevice.ipad)
    assertRenders(make().environment(\.layoutDirection, .rightToLeft), "\(name) — RTL")
}

// MARK: - Profile

@MainActor
@Suite("Social — render guards")
struct SocialRenderGuardTests {

    @Test("ProfileView renders across the matrix (loaded)")
    func loadedMatrix() {
        assertMatrix("Profile (loaded)") {
            ProfileView(repository: FakeSocialRepository.loaded)
        }
    }

    @Test("ProfileView renders its error state")
    func erroredMatrix() {
        assertMatrix("Profile (error)") {
            ProfileView(repository: FakeSocialRepository.errored)
        }
    }

    /// The blocked list is the only screen that can undo a block, so it has to
    /// survive the same matrix as everything else — including accessibility type
    /// sizes, where its two-line status copy is most likely to break.
    @Test("BlockedPeopleView renders across the matrix")
    func blockedPeopleMatrix() {
        assertMatrix("Blocked people") {
            NavigationStack {
                BlockedPeopleView(
                    repository: FakeSocialRepository(
                        blockedUserIds: ["partner-1", "partner-2"],
                        blockedPersonNames: ["partner-1": "Alex Rivera"]
                    )
                )
            }
        }
    }

    @Test("BlockedPeopleView renders with nobody blocked")
    func blockedPeopleEmptyMatrix() {
        assertMatrix("Blocked people (empty)") {
            NavigationStack {
                BlockedPeopleView(repository: FakeSocialRepository())
            }
        }
    }

    /// The strip that WP-SAFE-03 puts in content on the invite screen (the gift
    /// screen it also served went with OD-11) carries two stacked banners and a
    /// retry button, which is the shape most likely to break at accessibility
    /// type sizes and under RTL — so a layout trap in it is a layout trap
    /// everywhere it is drawn.
    @Test("the safety strip renders across the matrix, failure and outcome together")
    func safetyStripMatrix() {
        assertMatrix("Safety strip (failure + outcome)") {
            SafetySurfaceStrip(
                error: "You appear to be offline.",
                reportState: .failed,
                onRetryAction: {},
                onRetryReport: {}
            )
            .padding()
        }
    }

    @Test("the safety strip renders the outcome on its own")
    func safetyStripOutcomeOnlyMatrix() {
        assertMatrix("Safety strip (outcome only)") {
            SafetySurfaceStrip(error: nil, reportState: .queued)
                .padding()
        }
    }
}

// MARK: - Public profile (CL-115)

/// The bitmap `view` renders at phone size, for comparing two renders.
///
/// It is drawn by CoreGraphics into a zero-filled sRGB buffer this helper owns,
/// not read from `ImageRenderer.cgImage`. Measured in the full suite under load
/// (W6-WIRE-SAFETY rem3): two `cgImage` renders of the same card, back to back,
/// differed by one level in 20 to 95 anti-aliased bytes (the initials, the tier
/// badge, the emoji and the material corners) in two of three runs, so a byte
/// comparison of `cgImage` output reports renderer noise as a drawn cosmetic.
@MainActor
private func renderedBitmap(_ view: some View) -> Data? {
    let renderer = ImageRenderer(
        content: view.frame(width: RenderDevice.phone.width, height: RenderDevice.phone.height)
    )
    var bitmap: Data?
    renderer.render(rasterizationScale: 1) { size, draw in
        let width = Int(size.width.rounded(.up))
        let height = Int(size.height.rounded(.up))
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        var bytes = Data(count: width * 4 * height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            draw(context)
            return true
        }
        if drawn { bitmap = bytes }
    }
    return bitmap
}

/// The W1 profile with every field the brief names as never drawn set to a
/// value, so a surface that draws any of them renders differently from one
/// that falls back to initials.
private func profileWithCosmetics(_ base: PublicProfile) -> PublicProfile {
    PublicProfile(
        userId: base.userId,
        displayName: base.displayName,
        avatarUrl: "https://example.invalid/avatar.png",
        tier: base.tier,
        currentStreak: base.currentStreak,
        booksFinished: base.booksFinished,
        equippedFrame: CosmeticItem(itemId: "frame-gold", name: "Gold", itemType: .avatarFrame),
        equippedTheme: CosmeticItem(itemId: "theme-dusk", name: "Dusk", itemType: .profileTheme),
        badgeCount: base.badgeCount,
        joinedAt: base.joinedAt
    )
}

@MainActor
@Suite("Social — public profile render guards (CL-115)")
struct PublicProfileRenderGuardTests {

    private func w1Profile() throws -> PublicProfile {
        try JSONDecoder.chapterFlow.decode(
            PublicProfileResponse.self, from: Data(DeployedPublicProfileTests.w1Fixture.utf8)
        ).profile
    }

    /// Target L (invariant 11). The W1 body hides the streak and the books
    /// figure (`null`): neither is stated, and nothing reads "0". A figure the
    /// server sent is stated as sent, and the owner's own privacy settings still
    /// hide it in "how others see me" mode. Already true at the base
    /// (`PrivacySettings.visibleStreak`/`visibleBooksFinished`); this pins it.
    @Test("a hidden streak and books figure render absent, never 0")
    func hiddenStreakAndBooksRenderAbsentNotZero() throws {
        let hidden = try w1Profile()
        let figures = PublicProfileView.figures(for: hidden, honoring: nil)
        #expect(figures.map(\.label) == ["Badges"], "only the badge count was sent")
        #expect(figures.map(\.value) == ["3"])
        #expect(!figures.contains { $0.value == "0" }, "an unknown figure was drawn as 0")

        let shown = PublicProfile(
            userId: hidden.userId, displayName: hidden.displayName, avatarUrl: nil,
            tier: hidden.tier, currentStreak: 5, booksFinished: 2,
            equippedFrame: nil, equippedTheme: nil, badgeCount: 3, joinedAt: nil
        )
        #expect(
            PublicProfileView.figures(for: shown, honoring: nil).map(\.value) == ["5", "2", "3"]
        )
        let ownerHidesBoth = PrivacySettings(
            showStreak: false, showBooksFinished: false
        )
        #expect(
            PublicProfileView.figures(for: shown, honoring: ownerHidesBoth).map(\.label) == ["Badges"]
        )

        assertMatrix("Public profile (W1, figures hidden)") {
            PublicProfileCard(profile: hidden, privacySettings: nil)
        }
    }

    /// Invariant 11 / OD-30. `avatarUrl`, `avatarEmoji`, `equippedFrame` and
    /// `equippedTheme` are decoded and never drawn: a profile carrying all four
    /// renders pixel-identical to the same profile without them (initials).
    @Test("the profile draws initials only: no emoji, frame, theme or remote avatar")
    func publicProfileDrawsInitialsOnly() throws {
        let plain = try w1Profile()
        let decorated = profileWithCosmetics(plain)
        let plainBitmap = try #require(renderedBitmap(PublicProfileCard(profile: plain, privacySettings: nil)))
        let decoratedBitmap = try #require(
            renderedBitmap(PublicProfileCard(profile: decorated, privacySettings: nil))
        )
        // The comparison is evidence only if the same card renders the same
        // bytes twice and the comparison can see a drawn change at all.
        let plainAgain = try #require(renderedBitmap(PublicProfileCard(profile: plain, privacySettings: nil)))
        #expect(plainBitmap == plainAgain, "the same card rendered two different bitmaps: renderer noise, not evidence")
        #expect(plainBitmap.contains { $0 != 0 }, "the card rendered an empty bitmap")
        let renamed = PublicProfile(
            userId: plain.userId, displayName: "Another Reader", avatarUrl: nil, tier: plain.tier,
            currentStreak: plain.currentStreak, booksFinished: plain.booksFinished,
            equippedFrame: nil, equippedTheme: nil, badgeCount: plain.badgeCount, joinedAt: plain.joinedAt
        )
        #expect(
            renderedBitmap(PublicProfileCard(profile: renamed, privacySettings: nil)) != plainBitmap,
            "the comparison cannot see a change to the drawn name"
        )
        let ring = CosmeticItem(itemId: "frame-gold", name: "Gold", itemType: .avatarFrame)
        #expect(
            renderedBitmap(AvatarView(avatarUrl: nil, initials: "SP", equippedFrame: ring, size: 84))
                != renderedBitmap(AvatarView(avatarUrl: nil, initials: "SP", equippedFrame: nil, size: 84)),
            "the comparison cannot see a drawn frame ring"
        )
        #expect(plainBitmap == decoratedBitmap, "a cosmetic or emoji the profile must not draw was drawn")
    }

    /// A tier the client does not recognise is not drawn as "Reader": the badge
    /// states only one of the five tiers the server defines.
    @Test("an unrecognised tier draws no tier badge")
    func unrecognisedTierDrawsNoBadge() {
        #expect(PublicProfileView.tierBadgeLabel(for: .analyst) == "Analyst")
        #expect(PublicProfileView.tierBadgeLabel(for: .unknown("archmage")) == nil)
    }
}

// MARK: - Chapter reflections part (CL-114)

@MainActor
@Suite("Social — chapter reflections part render guards (CL-114)")
struct ReflectionsPartRenderGuardTests {

    /// The part in a loaded state and in the failed-history state, across the
    /// matrix (iPad included: no fixed widths, OD-16).
    @Test("the reflections part renders loaded and history-unavailable states")
    func reflectionsPartMatrix() async {
        let loaded = ReflectionsModel(
            repository: FakeSocialRepository.reflectionsPreview, bookId: "atomic-habits", chapterN: 3,
            examples: ResolvedExample.reflectionPreviews
        )
        await loaded.load()
        #expect(loaded.historyPhase == .loaded)
        let failed = ReflectionsModel(
            repository: FakeSocialRepository(error: .offline), bookId: "atomic-habits", chapterN: 3,
            examples: ResolvedExample.reflectionPreviews
        )
        await failed.load()
        #expect(failed.historyPhase == .failed)
        assertMatrix("Reflections part (loaded)") { ScrollView { ReflectionsView(model: loaded).padding() } }
        assertMatrix("Reflections part (history unavailable)") { ScrollView { ReflectionsView(model: failed).padding() } }
    }

    /// Target J (invariant 20, OD-09, Q2). Asking for AI feedback sends the
    /// reader's text to an AI processor, which needs the consent W2-AI-ASK
    /// built. No UI may reach the JSON `requestFeedback` or
    /// `queueFeedbackForPending`: their only callers are the repository files
    /// that declare and implement them. Every non-comment line of every Swift
    /// source in the packages and the app host is read. Since V2-14 (W5) the
    /// one feedback control is drawn behind that consent from
    /// `ReflectionFeedbackModel` (pinned by `ReflectionFeedbackConsentTests`),
    /// so its reviewed label may appear in that file only.
    @Test("nothing outside the repository asks for feedback; the control's label lives only in the consent-gated model")
    func feedbackControlIsNotDrawn() throws {
        let packages = URL(fileURLWithPath: "\(#filePath)")
            .deletingLastPathComponent() // SocialFeatureTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SocialFeature
            .deletingLastPathComponent() // Packages
        let roots = try FileManager.default.contentsOfDirectory(at: packages, includingPropertiesForKeys: nil)
            .map { $0.appending(path: "Sources") }
            + [packages.deletingLastPathComponent().appending(path: "ChapterFlow")]
        let banned = ["requestFeedback(", "queueFeedbackForPending(", "onRequestFeedback", "Get AI feedback"]
        var scanned: [String] = []
        var offenders: [String] = []
        for root in roots {
            guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in files where file.pathExtension == "swift" {
                scanned.append(file.path)
                if file.path.contains("/SocialFeature/Repository/") { continue }
                let source = try String(contentsOf: file, encoding: .utf8)
                let allowed = file.path.hasSuffix("/Views/Reflections/ReflectionFeedbackModel.swift") ? ["Get AI feedback"] : []
                for line in source.split(separator: "\n")
                where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    if banned.contains(where: { !allowed.contains($0) && line.contains($0) }) {
                        offenders.append("\(file.lastPathComponent): \(line)")
                    }
                }
            }
        }
        #expect(scanned.contains { $0.hasSuffix("/Views/Reflections/ReflectionRowView.swift") }, "the scan missed the reflections views")
        #expect(scanned.contains { $0.hasSuffix("/AppFeature/Sources/AppFeature/AppRootView.swift") }, "the scan missed the shell")
        #expect(offenders.isEmpty, "a UI path reaches AI feedback: \(offenders)")
    }
}
