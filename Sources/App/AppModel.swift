import Foundation
import SwiftUI

/// Glue: polls the music source, feeds the protocol store, runs Flipper commands.
final class AppModel: ObservableObject {
    let store = PlaybackStore()
    let link: BluetoothLink
    let music = MusicSource()
    let volume = VolumeControl()
    private let keeper = BackgroundKeeper()
    private var timer: Timer?
    private var started = false

    @Published private(set) var current: Playback?
    @Published private(set) var artworkBits: [UInt8]?
    @Published private(set) var musicAuthorized = false
    @Published var keepAlive: Bool = UserDefaults.standard.object(forKey: "keepAlive") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepAlive, forKey: "keepAlive"); keeper.setEnabled(keepAlive) }
    }

    init() {
        link = BluetoothLink(store: store)
        store.volumeAvailable = { [volume] in volume.isAvailable }
        link.perform = { [weak self] action in self?.perform(action) ?? FNP.Status.internalError }
    }

    func start() {
        guard !started else { return }
        started = true
        keeper.setEnabled(keepAlive)
        musicAuthorized = music.authorized
        music.requestAccess { [weak self] granted in
            guard let self else { return }
            self.musicAuthorized = granted
            if granted { self.music.observe { [weak self] in self?.poll() } }
            self.poll()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
    }

    func poll() {
        let next = music.snapshot()
        store.update(next)
        if next != current { current = next }
        let bits = store.artworkPixels
        if bits != artworkBits { artworkBits = bits }
    }

    private func perform(_ action: UInt8) -> UInt8 {
        let ok: Bool
        switch action {
        case FNP.Command.volumeUp: ok = volume.change(by: 1.0 / 16)
        case FNP.Command.volumeDown: ok = volume.change(by: -1.0 / 16)
        default: ok = music.perform(action)
        }
        // Report the new track/state quickly instead of waiting for the next poll.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.poll() }
        return ok ? FNP.Status.dispatched : FNP.Status.unsupported
    }
}
