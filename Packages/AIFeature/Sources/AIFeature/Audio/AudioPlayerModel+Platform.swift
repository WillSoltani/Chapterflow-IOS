@preconcurrency import AVFoundation
import MediaPlayer
import Models
import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

@MainActor
extension AudioPlayerModel {
    func setupAudioSession() {
        #if canImport(UIKit)
        do {
            try AVAudioSession.sharedInstance().setCategory(
                .playback,
                mode: .spokenAudio,
                options: []
            )
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // Non-fatal: audio still works without background-session optimization.
        }
        #endif
    }

    // MARK: - MPNowPlayingInfoCenter
    //
    // Lock-screen / Control Center metadata. Relocated here from
    // `AudioPlayerModel.swift` so the producer file keeps room for the
    // listening-time accounting it owns; nothing below measures or posts time.

    func updateNowPlaying(
        plan: AudioNarrationPlan,
        time: Double,
        timeline: AudioTimeline
    ) {
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = plan.chapterTitle ?? "Chapter \(plan.chapterNumber)"
        info[MPMediaItemPropertyAlbumTitle] = plan.bookTitle ?? ""
        info[MPMediaItemPropertyPlaybackDuration] = timeline.totalDuration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        info[MPNowPlayingInfoPropertyPlaybackRate] = Double(rate)

        #if canImport(UIKit)
        if let artwork = makeArtworkImage(emoji: plan.coverEmoji, colorHex: plan.coverColor) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
                boundsSize: CGSize(width: 600, height: 600)
            ) { _ in artwork }
        }
        #endif

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func updateNowPlayingTime(_ time: Double) {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func updateNowPlayingPlayingState(_ playing: Bool) {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? Double(rate) : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - Artwork

    #if canImport(UIKit)
    func makeArtworkImage(emoji: String?, colorHex: String?) -> UIImage? {
        let resolvedEmoji = emoji ?? "📚"
        let color = Color(hex: colorHex ?? "#3B82F6")
        let view = AudioArtworkView(emoji: resolvedEmoji, color: color)
            .frame(width: 600, height: 600)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2.0
        return renderer.uiImage
    }
    #endif
}

private extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let red = Double((int >> 16) & 0xFF) / 255
        let green = Double((int >> 8) & 0xFF) / 255
        let blue = Double(int & 0xFF) / 255
        self.init(red: red, green: green, blue: blue)
    }
}
