import Foundation
import MediaPlayer
import UIKit

/// Reads and controls the system Music player (Apple Music + your library).
/// iOS gives third-party apps no access to other apps' Now Playing sessions,
/// so this is the one source that exposes both metadata and controls.
final class MusicSource {
    private let player = MPMusicPlayerController.systemMusicPlayer
    private var cachedKey = ""
    private var cachedImage: CGImage?

    var authorized: Bool { MPMediaLibrary.authorizationStatus() == .authorized }

    func requestAccess(_ done: @escaping (Bool) -> Void) {
        MPMediaLibrary.requestAuthorization { status in
            DispatchQueue.main.async { done(status == .authorized) }
        }
    }

    func observe(_ handler: @escaping () -> Void) {
        player.beginGeneratingPlaybackNotifications()
        for name: Notification.Name in [.MPMusicPlayerControllerNowPlayingItemDidChange,
                                        .MPMusicPlayerControllerPlaybackStateDidChange] {
            NotificationCenter.default.addObserver(forName: name, object: player, queue: .main) { _ in handler() }
        }
    }

    func snapshot() -> Playback? {
        guard authorized, let item = player.nowPlayingItem,
              let title = item.title, !title.isEmpty else { return nil }
        let key = "\(item.persistentID)|\(item.playbackStoreID)|\(title)"
        if key != cachedKey || cachedImage == nil {
            cachedKey = key
            cachedImage = item.artwork?.image(at: CGSize(width: 200, height: 200))?.cgImage
        }
        let state = player.playbackState
        let time = player.currentPlaybackTime
        return Playback(
            source: "Apple Music",
            title: title,
            artist: item.artist ?? "",
            album: item.albumTitle ?? "",
            playing: state == .playing || state == .seekingForward || state == .seekingBackward,
            position: time.isFinite && time >= 0 ? time : nil,
            duration: item.playbackDuration > 0 ? item.playbackDuration : nil,
            artworkKey: cachedImage == nil ? "" : key,
            artwork: cachedImage
        )
    }

    func perform(_ action: UInt8) -> Bool {
        guard authorized, player.nowPlayingItem != nil else { return false }
        switch action {
        case FNP.Command.playPause:
            if player.playbackState == .playing { player.pause() } else { player.play() }
        case FNP.Command.previous:
            // Same feel as a hardware remote: restart first, then go back.
            if player.currentPlaybackTime > 3 { player.skipToBeginning() } else { player.skipToPreviousItem() }
        case FNP.Command.next:
            player.skipToNextItem()
        default:
            return false
        }
        return true
    }
}
