import SwiftUI
import CoreKit
import DesignSystem
import Persistence

/// A persistent mini-player bar shown above the tab bar whenever audio is active.
///
/// Survives navigation changes because it is owned by the root tab view, not
/// by individual feature screens. Tapping the bar opens `NowPlayingView`.
public struct MiniPlayerBar: View {

    @Environment(AudioPlayerModel.self) private var model
    @State private var showNowPlaying = false

    public init() {}

    public var body: some View {
        if model.showMiniPlayer {
            bar
        }
    }

    /// A failure is NOT tappable-to-open, and that is deliberate rather than a
    /// simplification. `NowPlayingView` renders a scrubber, transport controls
    /// and a chapter title over `model.plan`, which is nil for a load that never
    /// succeeded — opening it would present a screen pretending a chapter is
    /// ready. The failure layout therefore carries its own controls, and they
    /// are un-nested: inside a `Button`'s label their taps went to the outer
    /// button, so neither control did what it said.
    @ViewBuilder
    private var bar: some View {
        if model.phase.isFailure {
            barContent
                .accessibilityElement(children: .contain)
                .accessibilityLabel(accessibilityLabel)
        } else {
            Button {
                showNowPlaying = true
            } label: {
                barContent
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabel)
            #if canImport(UIKit)
            .fullScreenCover(isPresented: $showNowPlaying) {
                NowPlayingView()
                    .environment(model)
            }
            #endif
        }
    }

    private var barContent: some View {
        HStack(spacing: .cfSpacing12) {
            // Micro artwork
            let emoji = model.plan?.coverEmoji ?? "📚"
            let hex = model.plan?.coverColor ?? "#3B82F6"
            AudioArtworkView(
                emoji: emoji,
                color: Color(hex: hex),
                size: 40
            )
            .clipShape(RoundedRectangle(cornerRadius: .cfRadius8))

            // Titles. The chapter title is nil until a plan loads — and for
            // a load that never succeeds it stays nil — so the phase says
            // what is happening instead of leaving an empty bar.
            VStack(alignment: .leading, spacing: 2) {
                Text(model.plan?.chapterTitle ?? primaryFallbackTitle)
                    .font(Font.cf(.subhead))
                    .foregroundStyle(Color.cfLabel)
                    .lineLimit(1)
                if let status = model.phase.statusMessage {
                    Label {
                        Text(status)
                    } icon: {
                        if let symbol = model.phase.statusSymbolName {
                            Image(systemName: symbol)
                        }
                    }
                    .font(Font.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .lineLimit(1)
                } else {
                    HStack(spacing: .cfSpacing4) {
                        Text(model.plan?.bookTitle ?? "")
                            .font(Font.cf(.caption))
                            .foregroundStyle(Color.cfSecondaryLabel)
                            .lineLimit(1)
                        // A chapter coming off this device says so, in the one
                        // place a listener can see while it plays. Shown only
                        // when every queued segment IS a local file — the model
                        // measures it from the plan rather than being told.
                        if let symbol = model.playbackSource.badgeSymbolName {
                            Image(systemName: symbol)
                                .font(Font.cf(.caption))
                                .foregroundStyle(Color.cfSecondaryLabel)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }

            Spacer()

            if model.phase.isFailure {
                retryButton
                // The X only when there is no audio to hide behind it; while a
                // chapter is still playing the transport takes its place, so the
                // one control that can stop what the listener can hear never
                // disappears. `model.canDismissPlaybackFailure` is the same gate
                // `dismissPlaybackFailure()` enforces, so this is never a button
                // that would silently do nothing (AGENTS §3/§14).
                if model.canDismissPlaybackFailure {
                    dismissButton
                } else {
                    transportButton
                }
            } else {
                // Progress indicator (thin ring)
                let fraction = model.timeline.fraction(at: model.currentGlobalTime)
                ZStack {
                    Circle()
                        .stroke(Color.cfSeparator, lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(Color.cfAccent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

                transportButton
            }
        }
        .padding(.horizontal, .cfSpacing12)
        .padding(.vertical, .cfSpacing8)
        // A capsule on `.regularMaterial`, floating clear of the tab bar
        // (DESIGN_LANGUAGE_SPEC §Reader: "persistent mini-player (capsule,
        // .regularMaterial) above the tab bar"). It replaced a full-bleed bar
        // with a hairline divider, which read as a second toolbar rather than
        // as something playing.
        //
        // The hairline stays, as the capsule's own edge: elevation in this
        // design language is materials plus hairlines, never a shadow stack,
        // and a material capsule with no edge dissolves into a light page.
        .background(.regularMaterial, in: CFCornerRadius.capsuleShape)
        .overlay {
            CFCornerRadius.capsuleShape
                .strokeBorder(Color.cfSeparator, lineWidth: 0.5)
        }
        .cfCardShadow()
        .padding(.horizontal, .cfSpacing12)
        .padding(.bottom, .cfSpacing4)
    }

    /// Play/pause. The only in-app transport control there is, so it is shown in
    /// the failure layout too whenever audio is actually playing: a load can
    /// fail while the PREVIOUS chapter is still audible (nothing pauses the
    /// queue before the fetch), and replacing this with retry+dismiss there left
    /// the listener no way to stop what they could hear.
    private var transportButton: some View {
        Button {
            Task { await model.togglePlayPause() }
        } label: {
            Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                .font(Font.cf(.headline))
                .foregroundStyle(Color.cfLabel)
                // Play and pause exchange glyphs rather than cross-fading
                // (DESIGN_LANGUAGE_SPEC §Motion). SwiftUI collapses a symbol
                // effect to a plain change under Reduce Motion itself, so this
                // needs no branch of its own.
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44)
                // The frame is the target, not just the glyph (measured 11×15 pt
                // by the accessibility matrix without it).
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.isPlaying ? "Pause" : "Play")
    }

    /// The retry affordance. Shown only when there is a request to replay, so
    /// the control is never a dead one (AGENTS §14: no visible control that is
    /// unwired).
    @ViewBuilder
    private var retryButton: some View {
        if model.canRetryPlayback {
            Button {
                Task { await model.retryLastPlay() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(Font.cf(.headline))
                    .foregroundStyle(Color.cfAccent)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Try again")
        }
    }

    /// The way out. A failure phase is otherwise permanent: this bar is owned by
    /// the root tab view, so one failed Listen pinned "Audio unavailable" above
    /// EVERY tab for the rest of the session, and nothing but a successful load
    /// could clear it. Offered whenever there is no live audio behind it,
    /// because a user who has read the message and does not want to try again
    /// still has to be able to put it away.
    private var dismissButton: some View {
        Button {
            model.dismissPlaybackFailure()
        } label: {
            Image(systemName: "xmark")
                .font(Font.cf(.footnote))
                .foregroundStyle(Color.cfSecondaryLabel)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss audio message")
    }

    /// What the first line says before a plan exists.
    private var primaryFallbackTitle: String {
        switch model.phase {
        case .offline, .offlineNotDownloaded, .offlineIncompleteDownload, .dailyLimitReached, .error: return "Audio unavailable"
        default: return "Audio"
        }
    }

    /// VoiceOver reads the state, not just the title: a bar that is showing a
    /// failure must not be announced as a playing chapter.
    private var accessibilityLabel: String {
        let title = model.plan?.chapterTitle ?? primaryFallbackTitle
        // The download badge is a glyph, so VoiceOver would otherwise never hear
        // it — and "this is playing from your device" is exactly what a listener
        // about to lose signal needs to know.
        let source = model.playbackSource.badgeText.map { ", \($0)" } ?? ""
        guard let status = model.phase.statusMessage else {
            return "Audio player — \(title)\(source). Tap to open."
        }
        // A failure bar does not open anything, so it must not say it does.
        let action = model.phase.isFailure ? "" : " Tap to open."
        return "Audio player — \(title). \(status).\(action)"
    }
}

// MARK: - Color hex helper

private extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let r = Double((int >> 16) & 0xFF) / 255
        let g = Double((int >> 8) & 0xFF) / 255
        let b = Double(int & 0xFF) / 255
        self.init(red: r, green: g, blue: b)
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Mini player — playing") {
    let model = AudioPlayerModel(
        player: AudioPlayer(repository: FakeAudioRepository()),
        preferences: AppPreferences()
    )
    VStack {
        Spacer()
        MiniPlayerBar()
            .environment(model)
    }
    .background(Color.cfBackground)
}

#Preview("Mini player — daily narration limit") {
    // The plan route's daily-cap answer as `ErrorEnvelope` maps it; a fake
    // repository, so nothing is requested.
    let model = AudioPlayerModel(
        player: AudioPlayer(repository: FakeAudioRepository(errorToThrow: AppError.rateLimited(
            retryAfter: nil,
            envelope: .init(
                code: "rate_limited",
                message: "You've reached today's limit for new chapter audio. Try again tomorrow.",
                requestId: nil
            ),
            scope: .daily
        ))),
        preferences: AppPreferences()
    )
    VStack {
        Spacer()
        MiniPlayerBar()
            .environment(model)
    }
    .background(Color.cfBackground)
    .task { await model.play(bookId: "preview-book", chapterNumber: 1) }
}

#Preview("Mini player — dark") {
    let model = AudioPlayerModel(
        player: AudioPlayer(repository: FakeAudioRepository()),
        preferences: AppPreferences()
    )
    VStack {
        Spacer()
        MiniPlayerBar()
            .environment(model)
    }
    .background(Color.cfBackground)
    .preferredColorScheme(.dark)
}
#endif
