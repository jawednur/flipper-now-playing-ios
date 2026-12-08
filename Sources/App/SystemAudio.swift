import Foundation
import AVFoundation
import MediaPlayer
import UIKit

/// iOS has no public "set system volume" API. The long-standing workaround is the
/// slider inside an MPVolumeView that lives (invisibly) in the view hierarchy.
final class VolumeControl {
    let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
    private var lastTarget: Float?
    private var lastChange = Date.distantPast

    private var slider: UISlider? { view.subviews.compactMap { $0 as? UISlider }.first }
    var isAvailable: Bool { slider != nil }

    /// iPhone volume moves in 1/16 steps, the same as the side buttons.
    func change(by step: Float) -> Bool {
        guard let slider else { return false }
        try? AVAudioSession.sharedInstance().setActive(true)
        // While a button is held the Flipper repeats every 125 ms; build on our own
        // last target rather than outputVolume, which lags behind.
        let base = Date().timeIntervalSince(lastChange) < 1 ? (lastTarget ?? slider.value)
                                                            : AVAudioSession.sharedInstance().outputVolume
        let target = min(1, max(0, base + step))
        slider.setValue(target, animated: false)
        slider.sendActions(for: .valueChanged)
        lastTarget = target; lastChange = Date()
        return true
    }
}

/// Plays an inaudible, mixable loop so iOS keeps the app running in the background.
/// Without it iOS suspends the app, the Flipper hears nothing for 35 s, and it drops
/// the session. It does not interrupt Apple Music or any other audio.
final class BackgroundKeeper {
    private var player: AVAudioPlayer?
    private(set) var running = false

    init() {
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: nil, queue: .main) { [weak self] note in
            guard let self, self.running,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self.start()
        }
    }

    func setEnabled(_ on: Bool) { on ? start() : stop() }

    private func start() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: [.mixWithOthers])
        try? session.setActive(true)
        if player == nil {
            player = try? AVAudioPlayer(data: Self.silentWAV())
            player?.numberOfLoops = -1
            player?.volume = 0
        }
        player?.play()
        running = true
    }

    private func stop() {
        player?.stop()
        running = false
    }

    /// One second of 8 kHz 16-bit mono silence.
    private static func silentWAV() -> Data {
        let samples = 8000, dataBytes = samples * 2
        var d = Data("RIFF".utf8)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        u32(UInt32(36 + dataBytes)); d.append(contentsOf: Data("WAVEfmt ".utf8))
        u32(16); u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16)
        d.append(contentsOf: Data("data".utf8)); u32(UInt32(dataBytes))
        d.append(Data(count: dataBytes))
        return d
    }
}
