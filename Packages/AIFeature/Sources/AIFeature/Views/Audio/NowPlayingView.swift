@preconcurrency import AVKit
import SwiftUI
import DesignSystem
import Persistence

/// Full-screen Now Playing view for the audio narration player.
///
/// Shows artwork, chapter info, gapless scrubber, transport controls,
/// speed, sleep timer, and AirPlay. Presented full screen from the
/// ``MiniPlayerBar`` — in the tab shell and inside the reader.
public struct NowPlayingView: View {

    // MARK: - Dependencies

    @Environment(AudioPlayerModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    // MARK: - Local state

    @State private var showSpeedPicker = false
    @State private var showSleepTimer = false
    @State private var isDraggingSlider = false
    @State private var dragTime: Double = 0

    public init() {}

    // MARK: - View

    public var body: some View {
        ZStack {
            // Background — blurred tint from cover color.
            coverBackground

            ScrollView {
                VStack(spacing: 0) {
                    // The way out (see `closeButton`).
                    closeButton

                    // Artwork
                    artworkSection
                        .padding(.top, .cfSpacing24)
                        .padding(.bottom, .cfSpacing20)

                    // Chapter info
                    metaSection
                        .padding(.horizontal, .cfSpacing24)
                        .padding(.bottom, .cfSpacing24)

                    // What the player is actually doing — preparing,
                    // reconnecting, or failed. Read by NOTHING before
                    // WP-AUDIO-OFFLINE-01: this screen rendered a scrubber and a
                    // play button over a player that had stopped with an error,
                    // so a failure here was invisible (AGENTS §3, §14).
                    statusSection
                        .padding(.horizontal, .cfSpacing24)

                    // Scrubber
                    scrubberSection
                        .padding(.horizontal, .cfSpacing24)
                        .padding(.bottom, .cfSpacing24)

                    // Transport controls
                    transportControls
                        .padding(.horizontal, .cfSpacing24)
                        .padding(.bottom, .cfSpacing32)

                    // Accessories: speed, sleep, AirPlay
                    accessoryRow
                        .padding(.horizontal, .cfSpacing24)
                        .padding(.bottom, .cfSpacing32)
                }
            }
        }
        .sheet(isPresented: $showSpeedPicker) {
            SpeedPickerView(selectedRate: Binding(
                get: { model.rate },
                set: { newRate in Task { await model.setRate(newRate) } }
            ))
            .presentationDetents([.height(280)])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showSleepTimer) {
            SleepTimerSheet(
                selected: Binding(
                    get: { model.sleepTimer },
                    set: { opt in Task { await model.setSleepTimer(opt) } }
                ),
                onDismiss: { showSleepTimer = false }
            )
        }
    }

    // MARK: - Subviews

    private var coverBackground: some View {
        Rectangle()
            .fill(Color.cfSecondaryBackground)
            .ignoresSafeArea()
    }

    /// Closes Now Playing.
    ///
    /// This screen is a full-screen cover, which no swipe dismisses, and it
    /// used to draw a sheet's drag handle in place of a control — so a listener
    /// who opened it (from the reader too, since CL-021) had no way back to the
    /// app. The handle promised a gesture that did not exist; this button is
    /// the way out it implied.
    private var closeButton: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.cf(.headline))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Now Playing")
            Spacer()
        }
        .padding(.horizontal, .cfSpacing12)
        .padding(.top, .cfSpacing8)
    }

    private var artworkSection: some View {
        let emoji = model.plan?.coverEmoji ?? "📚"
        let hex = model.plan?.coverColor ?? "#3B82F6"
        return AudioArtworkView(
            emoji: emoji,
            color: Color(hex: hex),
            size: 240
        )
        .scaleEffect(model.isPlaying ? 1.0 : 0.92)
        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: model.isPlaying)
        .accessibilityHidden(true)
    }

    private var metaSection: some View {
        VStack(spacing: .cfSpacing4) {
            Text(model.plan?.chapterTitle ?? "Chapter \(model.plan?.chapterNumber ?? 1)")
                .font(.cfTitle2)
                .foregroundStyle(Color.cfLabel)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Text(model.plan?.bookTitle ?? "")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
            sourceBadge
        }
    }

    /// "Downloaded" — shown only when every segment in the queue is a file on
    /// this device, because that is the only claim the model can measure. It is
    /// what tells a listener their audio will survive losing the connection.
    @ViewBuilder
    private var sourceBadge: some View {
        if let badge = model.playbackSource.badgeText {
            HStack(spacing: .cfSpacing4) {
                if let symbol = model.playbackSource.badgeSymbolName {
                    Image(systemName: symbol)
                        .font(.cfCaption2)
                        .accessibilityHidden(true)
                }
                Text(badge)
                    .font(.cfCaption2)
            }
            .foregroundStyle(Color.cfSecondaryLabel)
            .padding(.horizontal, .cfSpacing8)
            .padding(.vertical, .cfSpacing4)
            .background(Color.cfSecondaryFill, in: Capsule())
            .padding(.top, .cfSpacing4)
            .accessibilityElement(children: .combine)
        }
    }

    /// The player's own voice: preparing, reconnecting, or a failure with the
    /// one action that can answer it.
    ///
    /// Nothing is rendered while a chapter is simply playing — ``AudioPlayerPhase``
    /// returns no message for `.ready`, so the screen stays as quiet as it was.
    @ViewBuilder
    private var statusSection: some View {
        if let status = model.phase.statusMessage {
            VStack(spacing: .cfSpacing8) {
                HStack(spacing: .cfSpacing8) {
                    if let symbol = model.phase.statusSymbolName {
                        Image(systemName: symbol)
                            .font(.cfSubheadline)
                            .accessibilityHidden(true)
                    }
                    Text(status)
                        .font(.cfSubheadline)
                        .multilineTextAlignment(.leading)
                }
                .foregroundStyle(
                    model.phase.isFailure ? Color.cfLabel : Color.cfSecondaryLabel
                )
                // A retry that provably cannot replay anything is worse than no
                // button at all (AGENTS §3), so the same gate the mini-player
                // keys on decides whether this exists.
                if model.phase.isFailure, model.canRetryPlayback {
                    Button {
                        Task { await model.retryLastPlay() }
                    } label: {
                        Text("Try again")
                            .font(.cfSubheadline)
                            .fontWeight(.semibold)
                            .foregroundStyle(Color.cfAccent)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing12)
            .padding(.horizontal, .cfSpacing16)
            .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: CFCornerRadius.card))
            .padding(.bottom, .cfSpacing16)
        }
    }

    private var scrubberSection: some View {
        VStack(spacing: .cfSpacing8) {
            // Progress slider
            Slider(
                value: Binding(
                    get: {
                        isDraggingSlider ? dragTime : model.currentGlobalTime
                    },
                    set: { newVal in
                        isDraggingSlider = true
                        dragTime = newVal
                    }
                ),
                in: 0...max(model.timeline.totalDuration, 1),
                onEditingChanged: { editing in
                    if !editing {
                        let target = dragTime
                        Task { await model.seek(to: target) }
                        isDraggingSlider = false
                    }
                }
            )
            .tint(Color.cfAccent)
            .accessibilityLabel("Chapter progress")
            .accessibilityValue(formatTime(model.currentGlobalTime))

            // Time labels
            HStack {
                Text(formatTime(isDraggingSlider ? dragTime : model.currentGlobalTime))
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .monospacedDigit()
                Spacer()
                Text("-\(formatTime(model.timeline.totalDuration - model.currentGlobalTime))")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .monospacedDigit()
            }
        }
    }

    // Every control below keeps a 44×44 pt target (`.contentShape` makes the
    // padding and frame hit-testable, which is also what VoiceOver and the
    // accessibility matrix measure): the glyphs alone measured 36×39 (skips),
    // 26×25 (sleep) and 41×36 (speed) when the matrix first reached this screen.
    private var transportControls: some View {
        HStack(spacing: .cfSpacing40) {
            // Skip back 15s
            Button {
                Task { await model.skipBackward() }
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(Color.cfLabel)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Skip back 15 seconds")

            // Play / Pause
            Button {
                Task { await model.togglePlayPause() }
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.cfAccent)
                        .frame(width: 72, height: 72)
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(.white)
                        .offset(x: model.isPlaying ? 0 : 2)
                }
            }
            .accessibilityLabel(model.isPlaying ? "Pause" : "Play")

            // Skip forward 15s
            Button {
                Task { await model.skipForward() }
            } label: {
                Image(systemName: "goforward.15")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(Color.cfLabel)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Skip forward 15 seconds")
        }
    }

    private var accessoryRow: some View {
        HStack(spacing: .cfSpacing32) {
            // Speed
            Button {
                showSpeedPicker = true
            } label: {
                Text(model.rate.formattedSpeed)
                    .font(.cfSubheadline)
                    .fontWeight(.semibold)
                    .foregroundStyle(Color.cfLabel)
                    .padding(.horizontal, .cfSpacing12)
                    .padding(.vertical, .cfSpacing8)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Color.cfSecondaryBackground, in: Capsule())
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Playback speed: \(model.rate.formattedSpeed)")

            Spacer()

            // Sleep timer
            Button {
                showSleepTimer = true
            } label: {
                Image(systemName: model.sleepTimer == .off ? "moon" : "moon.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(model.sleepTimer == .off ? Color.cfSecondaryLabel : Color.cfAccent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(model.sleepTimer == .off ? "Sleep timer off" : "Sleep timer: \(model.sleepTimer.displayName)")

            // AirPlay
            #if canImport(UIKit)
            AirPlayButton()
                .frame(width: 44, height: 44)
                .accessibilityLabel("AirPlay")
            #endif
        }
    }

    // MARK: - Helpers

    private func formatTime(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - AirPlay route picker

#if canImport(UIKit)
/// Wraps `AVRoutePickerView` for SwiftUI.
private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = UIColor(Color.cfLabel)
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = UIColor(Color.cfLabel)
    }
}
#endif

// MARK: - Helpers

private extension Float {
    var formattedSpeed: String {
        self == 1.0 ? "1×" : "\(String(format: "%g", self))×"
    }
}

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
#Preview("Now Playing — loading") {
    let model = AudioPlayerModel(
        player: AudioPlayer(repository: FakeAudioRepository()),
        preferences: AppPreferences()
    )
    NowPlayingView()
        .environment(model)
}

#Preview("Now Playing — dark") {
    let model = AudioPlayerModel(
        player: AudioPlayer(repository: FakeAudioRepository()),
        preferences: AppPreferences()
    )
    NowPlayingView()
        .environment(model)
        .preferredColorScheme(.dark)
}
#endif
