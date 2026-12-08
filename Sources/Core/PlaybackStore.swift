import Foundation
import CoreGraphics

/// What is playing right now, as read from the phone.
struct Playback: Equatable {
    var source = "iPhone"
    var title = ""
    var artist = ""
    var album = ""
    var playing = false
    var position: Double?
    var duration: Double?
    /// Changes whenever the cover art changes; the image itself isn't compared.
    var artworkKey = ""
    var artwork: CGImage?

    var identity: String { [source, title, artist, album].joined(separator: "\u{1f}") }

    static func == (a: Playback, b: Playback) -> Bool {
        a.identity == b.identity && a.playing == b.playing && a.position == b.position &&
            a.duration == b.duration && a.artworkKey == b.artworkKey
    }
}

/// Text the Flipper font can draw. Protocol v3 accepts printable ASCII plus UTF-8
/// Cyrillic (U+0400–U+047F); older peers get transliterated Latin.
func displayText(_ input: String, maxBytes: Int, unicode: Bool) -> (Data, Bool) {
    if unicode {
        var result = Data(), changed = false, truncated = false
        for scalar in input.unicodeScalars {
            let v = scalar.value
            let text: String
            if (32...126).contains(v) || (0x400...0x47f).contains(v) {
                text = String(scalar)
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                text = " "
            } else { text = " "; changed = true }
            let bytes = Data(text.utf8)
            if result.count + bytes.count > maxBytes { changed = true; truncated = true; break }
            result.append(bytes)
        }
        if truncated && result.count + 3 <= maxBytes { result.append(contentsOf: Data("...".utf8)) }
        return (result, changed || String(decoding: result, as: UTF8.self) != input)
    }
    let latin = input.applyingTransform(.toLatin, reverse: false) ?? input
    let plain = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
    let swapped = plain.replacingOccurrences(of: "—", with: "-")
        .replacingOccurrences(of: "–", with: "-")
        .replacingOccurrences(of: "’", with: "'")
    var output = String(swapped.unicodeScalars.map { s in
        (32...126).contains(s.value) ? Character(s) : " "
    }).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let truncated = output.utf8.count > maxBytes
    if truncated { output = String(output.prefix(max(0, maxBytes - 3))) + "..." }
    return (Data(output.utf8), output != input || truncated)
}

/// Owns the epoch/revision/sequence counters and builds SNAPSHOT, STATE and ARTWORK payloads.
final class PlaybackStore {
    private(set) var current: Playback?
    private(set) var epoch: UInt32 = 1
    private(set) var revision: UInt32 = 1
    private(set) var sequence: UInt32 = 0
    /// Called with (metadataChanged, artworkChanged) when the Flipper should hear about it.
    var changed: ((Bool, Bool) -> Void)?
    /// Whether volume up/down can be offered to the Flipper.
    var volumeAvailable: () -> Bool = { false }

    private var anchorPosition: Double?
    private var anchorDate = Date()
    private var artworkCache: (key: String, pixels: [UInt8]?) = ("", nil)

    func update(_ next: Playback?, now: Date = Date()) {
        let metadataChanged = current?.identity != next?.identity
        let artworkChanged = current?.artworkKey != next?.artworkKey
        // The Flipper extrapolates position itself, so only resend when we drift.
        var expected = anchorPosition
        if let a = anchorPosition, current?.playing == true { expected = a + now.timeIntervalSince(anchorDate) }
        let drifted: Bool = {
            switch (expected, next?.position) {
            case (nil, nil): return false
            case let (e?, n?): return abs(e - n) > 1.5
            default: return true
            }
        }()
        let stateChanged = metadataChanged || artworkChanged || drifted ||
            current?.playing != next?.playing || current?.duration != next?.duration
        if metadataChanged { revision = revision == .max ? 1 : revision + 1 }
        current = next
        if stateChanged { anchorPosition = next?.position; anchorDate = now }
        if stateChanged { changed?(metadataChanged, artworkChanged) }
    }

    func resetConnection() { epoch = epoch == .max ? 1 : epoch + 1; sequence = 0 }

    var capabilities: UInt16 { volumeAvailable() ? 31 : 7 } // bit n-1 = command n allowed

    func payload(snapshot: Bool, unicode: Bool) -> Data {
        sequence = sequence == .max ? 1 : sequence + 1
        let item = current
        let fields: [(Data, Bool)] = [
            displayText(item?.title ?? "", maxBytes: 192, unicode: unicode),
            displayText(item?.artist ?? "", maxBytes: 128, unicode: unicode),
            displayText(item?.album ?? "", maxBytes: 192, unicode: unicode),
            displayText(item?.source ?? "iPhone", maxBytes: 48, unicode: unicode),
        ]
        let maxMs: Double = 315_360_000_000
        let validPosition = item?.position.flatMap { $0.isFinite && $0 >= 0 ? UInt64(min($0 * 1000, maxMs)) : nil }
        let validDuration = item?.duration.flatMap { $0.isFinite && $0 > 0 ? UInt64(min($0 * 1000, maxMs)) : nil }
        let position = min(validPosition ?? 0, validDuration ?? .max)
        let flags: UInt8 = item == nil ? 0 :
            (validPosition == nil ? 0 : 1) | (validDuration == nil ? 0 : 2) | (fields.contains { $0.1 } ? 4 : 0)

        var body = Data()
        FNP.put32(item == nil ? 0 : epoch, &body)
        FNP.put32(item == nil ? 0 : revision, &body)
        FNP.put32(sequence, &body)
        body.append(item == nil ? 0 : (item!.playing ? 3 : 2))   // NO_SESSION / PAUSED / PLAYING
        body.append(flags)                                        // 1 position, 2 duration, 4 text altered
        FNP.put16(item?.playing == true ? 1000 : 0, &body)        // speed ×1000
        FNP.put64(item == nil ? 0 : position, &body)              // ms
        FNP.put64(item == nil ? 0 : (validDuration ?? 0), &body)  // ms
        FNP.put16(item == nil ? 0 : capabilities, &body)
        body.append(0); body.append(0)                            // mode, reserved
        if snapshot {
            for f in fields { FNP.put16(UInt16(f.0.count), &body) }
            for f in fields { body.append(f.0) }
        }
        return body
    }

    /// 1-bit 45×45 cover for the current item (nil = no art), cached per artwork key.
    var artworkPixels: [UInt8]? {
        guard let item = current else { return nil }
        if artworkCache.key != item.artworkKey || item.artworkKey.isEmpty {
            artworkCache = (item.artworkKey, Artwork.pixels(item.artwork))
        }
        return artworkCache.pixels
    }

    func artworkPayload() -> Data {
        Artwork.payload(artworkPixels, epoch: epoch, revision: revision)
    }
}
