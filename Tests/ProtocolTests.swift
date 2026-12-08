import XCTest
import CoreGraphics

/// Every frame the iOS companion produces is fed to the Flipper's real C decoder.
final class ProtocolTests: XCTestCase {

    private func flipperDecode(_ wire: Data) -> NpFrame? {
        var out = NpFrame()
        let ok = wire.withUnsafeBytes { raw in
            np_decode(raw.bindMemory(to: UInt8.self).baseAddress, wire.count, &out)
        }
        return ok ? out : nil
    }

    private func accepted(_ type: UInt8, _ payload: Data, id: UInt32 = 2,
                          file: StaticString = #filePath, line: UInt = #line) {
        let wire = Frame(type: type, session: 0xA5A5_0001, id: id, payload: payload).encoded()
        let decoded = flipperDecode(wire)
        XCTAssertNotNil(decoded, "Flipper rejected type \(type), \(payload.count) B", file: file, line: line)
        XCTAssertEqual(decoded.map { Int($0.length) }, payload.count, file: file, line: line)
    }

    private func store(_ p: Playback?, volume: Bool = true) -> PlaybackStore {
        let s = PlaybackStore(); s.volumeAvailable = { volume }; s.update(p); return s
    }

    func testCRCMatchesSpecAndFlipper() {
        let d = Data("123456789".utf8)
        XCTAssertEqual(FNP.crc32(d), 0xCBF4_3926)
        let c = d.withUnsafeBytes { np_crc($0.bindMemory(to: UInt8.self).baseAddress, d.count) }
        XCTAssertEqual(c, 0xCBF4_3926)
    }

    func testHelloAccepted() { accepted(FNP.Message.hello, FNP.helloPayload(), id: 1) }

    func testPlayingSnapshotAndStateAccepted() {
        let s = store(Playback(source: "Apple Music", title: "Группа крови — Кино", artist: "Beyoncé & The ’Band’",
                               album: String(repeating: "Long album name ", count: 30), playing: true,
                               position: 42.5, duration: 300))
        for unicode in [true, false] {
            accepted(FNP.Message.snapshot, s.payload(snapshot: true, unicode: unicode))
            accepted(FNP.Message.state, s.payload(snapshot: false, unicode: unicode))
        }
    }

    func testPausedPositionPastDurationIsClamped() {
        let s = store(Playback(title: "x", playing: false, position: 999, duration: 10), volume: false)
        accepted(FNP.Message.snapshot, s.payload(snapshot: true, unicode: true))
        accepted(FNP.Message.state, s.payload(snapshot: false, unicode: true))
    }

    func testUnknownTimesAccepted() {
        let s = store(Playback(title: "Live radio", playing: true, position: nil, duration: nil))
        accepted(FNP.Message.snapshot, s.payload(snapshot: true, unicode: true))
    }

    func testNothingPlayingAccepted() {
        let s = store(nil)
        accepted(FNP.Message.snapshot, s.payload(snapshot: true, unicode: true))
        accepted(FNP.Message.state, s.payload(snapshot: false, unicode: false))
    }

    func testArtworkAccepted() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1); ctx.fillEllipse(in: CGRect(x: 60, y: 10, width: 180, height: 180))
        let s = store(Playback(title: "Cover", playing: true, position: 1, duration: 2,
                               artworkKey: "k", artwork: try XCTUnwrap(ctx.makeImage())))
        let payload = s.artworkPayload()
        XCTAssertEqual(payload.count, 282)
        XCTAssertTrue(payload.dropFirst(12).contains { $0 != 0 }, "artwork should not be blank")
        accepted(FNP.Message.artwork, payload)
        accepted(FNP.Message.artwork, Artwork.payload(nil, epoch: s.epoch, revision: s.revision))
    }

    func testCommandResultAccepted() {
        accepted(FNP.Message.commandResult, FNP.commandResultPayload(commandID: 9, status: 0, epoch: 3))
        accepted(FNP.Message.commandResult, FNP.commandResultPayload(commandID: 9, status: FNP.Status.noPlayer, epoch: 0))
    }

    func testReassemblesChunkedFlipperFrame() throws {
        // Build a HELLO_ACK exactly as the Flipper does, then split into 20-byte indications.
        var f = NpFrame()
        f.type = FNP.Message.helloAck; f.session = 77; f.id = 1; f.length = 12
        let ack: [UInt8] = [3, 0, 0, 3, 128, 0, 0, 0, 1, 0, 0, 0]
        withUnsafeMutableBytes(of: &f.payload) { $0.copyBytes(from: ack) }
        var wire = [UInt8](repeating: 0, count: 788)
        let n = np_encode(&f, &wire)
        XCTAssertEqual(n, 32)
        let bytes = Data([0xFF, 0x00] + wire.prefix(n)) // leading noise must be skipped
        let stream = FrameStream()
        var got: [Frame] = []
        for start in stride(from: 0, to: bytes.count, by: 20) {
            got += stream.feed(bytes.subdata(in: start..<min(start + 20, bytes.count)))
        }
        let frame = try XCTUnwrap(got.first)
        XCTAssertEqual(got.count, 1)
        XCTAssertEqual(frame.type, FNP.Message.helloAck)
        XCTAssertEqual(frame.session, 77)
        XCTAssertEqual(Array(frame.payload), ack)
    }

    func testPositionDriftLogic() {
        let s = PlaybackStore()
        var sends = 0
        s.changed = { _, _ in sends += 1 }
        let t0 = Date()
        let base = Playback(title: "a", playing: true, position: 10, duration: 100)
        s.update(base, now: t0)                                   // new track
        var p = base; p.position = 11
        s.update(p, now: t0.addingTimeInterval(1))                // on schedule → quiet
        p.position = 40
        s.update(p, now: t0.addingTimeInterval(2))                // seek → resend
        XCTAssertEqual(sends, 2)
    }
}
