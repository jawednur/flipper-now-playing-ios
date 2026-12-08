import Foundation

/// FNP/1 — the wire protocol spoken by the "Now Playing" Flipper app.
/// Reverse engineered from Vchekryzhov/mac-media-remote (protocol/constants.json,
/// flipper/now_playing/core/np_protocol.c). Everything is little-endian.
///
/// Frame layout (20 + N bytes):
///   0  "FNP1" magic
///   4  version (1)
///   5  message type
///   6  payload length N (u16, ≤ 768)
///   8  session (u32, ≠ 0, chosen by the phone)
///  12  frame id (u32, strictly increasing per sender)
///  16  payload (N bytes)
///  16+N CRC-32/ISO-HDLC over bytes [4, 16+N)
enum FNP {
    static let magic = Data("FNP1".utf8)
    static let maxPayload = 768
    static let maxFrame = 788
    static let chunk = 20

    enum Message {
        static let hello: UInt8 = 1
        static let helloAck: UInt8 = 2
        static let snapshot: UInt8 = 16
        static let state: UInt8 = 17
        static let snapshotApplied: UInt8 = 18
        static let artwork: UInt8 = 19
        static let command: UInt8 = 32
        static let commandResult: UInt8 = 33
        static let requestSnapshot: UInt8 = 48
        static let ping: UInt8 = 64
        static let pong: UInt8 = 65
        static let error: UInt8 = 126
        static let bye: UInt8 = 127
    }

    enum Command {
        static let playPause: UInt8 = 1
        static let previous: UInt8 = 2
        static let next: UInt8 = 3
        static let volumeUp: UInt8 = 4
        static let volumeDown: UInt8 = 5
    }

    enum Status {
        static let dispatched: UInt8 = 0
        static let noPlayer: UInt8 = 1
        static let staleEpoch: UInt8 = 2
        static let unsupported: UInt8 = 3
        static let internalError: UInt8 = 6
        static let notReady: UInt8 = 7
    }

    // MARK: byte helpers (index-safe for Data slices)

    static func byte(_ data: Data, _ index: Int) -> UInt8 {
        data[data.startIndex + index]
    }
    static func u16(_ data: Data, _ index: Int) -> UInt16 {
        UInt16(byte(data, index)) | (UInt16(byte(data, index + 1)) << 8)
    }
    static func u32(_ data: Data, _ index: Int) -> UInt32 {
        UInt32(u16(data, index)) | (UInt32(u16(data, index + 2)) << 16)
    }
    static func put16(_ value: UInt16, _ data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value)); data.append(UInt8(truncatingIfNeeded: value >> 8))
    }
    static func put32(_ value: UInt32, _ data: inout Data) {
        for shift in stride(from: 0, to: 32, by: 8) { data.append(UInt8(truncatingIfNeeded: value >> shift)) }
    }
    static func put64(_ value: UInt64, _ data: inout Data) {
        for shift in stride(from: 0, to: 64, by: 8) { data.append(UInt8(truncatingIfNeeded: value >> shift)) }
    }

    /// CRC-32/ISO-HDLC (zlib). Check value for "123456789" is 0xCBF43926.
    static func crc32(_ bytes: Data) -> UInt32 {
        var c: UInt32 = 0xffff_ffff
        for b in bytes {
            c ^= UInt32(b)
            for _ in 0..<8 { c = (c >> 1) ^ ((c & 1) == 1 ? 0xedb8_8320 : 0) }
        }
        return c ^ 0xffff_ffff
    }

    // MARK: fixed payloads

    /// HELLO: min version 1, max version 3, max payload 768, max write 128, flags 0, features 1.
    static func helloPayload() -> Data {
        var p = Data([1, 3])
        put16(768, &p); put16(128, &p); put16(0, &p); put32(1, &p)
        return p
    }

    /// COMMAND_RESULT: echoed command frame id, status, reserved, current epoch (0 = no player).
    static func commandResultPayload(commandID: UInt32, status: UInt8, epoch: UInt32) -> Data {
        var p = Data()
        put32(commandID, &p)
        p.append(status); p.append(0); put16(0, &p)
        put32(epoch, &p)
        return p
    }
}

struct Frame: Equatable {
    let type: UInt8
    let session: UInt32
    let id: UInt32
    let payload: Data

    func encoded() -> Data {
        precondition(payload.count <= FNP.maxPayload && session != 0 && id != 0)
        var out = FNP.magic
        out.append(1); out.append(type)
        FNP.put16(UInt16(payload.count), &out)
        FNP.put32(session, &out); FNP.put32(id, &out)
        out.append(payload)
        FNP.put32(FNP.crc32(out.subdata(in: 4..<out.count)), &out)
        return out
    }

    static func decode(_ raw: Data) -> Frame? {
        let bytes = Data(raw)
        guard bytes.count >= 20, bytes.prefix(4) == FNP.magic, FNP.byte(bytes, 4) == 1 else { return nil }
        let length = Int(FNP.u16(bytes, 6))
        guard length <= FNP.maxPayload, bytes.count == length + 20,
              FNP.crc32(bytes.subdata(in: 4..<(16 + length))) == FNP.u32(bytes, 16 + length) else { return nil }
        return Frame(type: FNP.byte(bytes, 5), session: FNP.u32(bytes, 8), id: FNP.u32(bytes, 12),
                     payload: bytes.subdata(in: 16..<(16 + length)))
    }
}

/// Reassembles frames from 20-byte BLE indication chunks, resyncing on the magic.
final class FrameStream {
    private var buffer = Data()
    func reset() { buffer.removeAll(keepingCapacity: true) }

    func feed(_ chunk: Data) -> [Frame] {
        guard chunk.count <= 128 else { reset(); return [] }
        buffer.append(chunk)
        buffer = Data(buffer) // normalise indices to 0
        var frames: [Frame] = []
        while buffer.count >= 4 {
            if buffer.prefix(4) != FNP.magic { buffer = Data(buffer.dropFirst()); continue }
            if buffer.count < 16 { break }
            let length = Int(FNP.u16(buffer, 6))
            if FNP.byte(buffer, 4) != 1 || length > FNP.maxPayload { buffer = Data(buffer.dropFirst()); continue }
            if buffer.count < length + 20 { break }
            if let frame = Frame.decode(buffer.prefix(length + 20)) {
                frames.append(frame); buffer = Data(buffer.dropFirst(length + 20))
            } else {
                buffer = Data(buffer.dropFirst())
            }
        }
        if buffer.count > FNP.maxFrame { reset() }
        return frames
    }
}
