import Foundation
import CoreGraphics

/// Converts cover art to the Flipper's 45×45 1-bit format:
/// rows of 6 bytes, LSB = leftmost pixel, 1 = black, padding bits zero.
enum Artwork {
    static let side = 45
    static let stride = 6

    /// Light blur so tiny details don't turn into stray pixels.
    private static func blurred(_ g: [UInt8]) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: g.count), out = h
        for y in 0..<side {
            for x in 0..<side {
                let l = Int(g[y * side + max(0, x - 1)]), c = Int(g[y * side + x]), r = Int(g[y * side + min(side - 1, x + 1)])
                h[y * side + x] = UInt8((l + 7 * c + r + 4) / 9)
            }
        }
        for y in 0..<side {
            for x in 0..<side {
                let t = Int(h[max(0, y - 1) * side + x]), c = Int(h[y * side + x]), b = Int(h[min(side - 1, y + 1) * side + x])
                out[y * side + x] = UInt8((t + 7 * c + b + 4) / 9)
            }
        }
        return out
    }

    /// 270 packed pixel bytes, or nil if there is no usable image.
    static func pixels(_ image: CGImage?) -> [UInt8]? {
        guard let image, image.width > 0, image.height > 0 else { return nil }
        var gray = [UInt8](repeating: 255, count: side * side)
        let drew = gray.withUnsafeMutableBytes { mem -> Bool in
            guard let ctx = CGContext(data: mem.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            // Aspect-fill, centred.
            let scale = max(Double(side) / Double(image.width), Double(side) / Double(image.height))
            let w = Double(image.width) * scale, h = Double(image.height) * scale
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: (Double(side) - w) / 2, y: (Double(side) - h) / 2, width: w, height: h))
            return true
        }
        guard drew else { return nil }
        let smooth = blurred(gray)
        let sorted = smooth.sorted()
        let lower = Int(sorted[(sorted.count - 1) * 12 / 100])
        let upper = Int(sorted[(sorted.count - 1) * 88 / 100])
        let cutoff = (48 * lower + 52 * upper) / 100
        var bits = [UInt8](repeating: 0, count: side * stride)
        for y in 0..<side {
            for x in 0..<side where Int(smooth[y * side + x]) <= cutoff {
                bits[y * stride + x / 8] |= 1 << (x % 8)
            }
        }
        return bits
    }

    /// ARTWORK payload: epoch, revision, then either [0,0,0,0] (no art, 12 bytes)
    /// or [45,45,1,0] + 270 pixel bytes (282 bytes).
    static func payload(_ pixels: [UInt8]?, epoch: UInt32, revision: UInt32) -> Data {
        var out = Data()
        FNP.put32(epoch, &out); FNP.put32(revision, &out)
        guard let pixels, pixels.count == side * stride else {
            out.append(contentsOf: [0, 0, 0, 0]); return out
        }
        out.append(contentsOf: [UInt8(side), UInt8(side), 1, 0])
        out.append(contentsOf: pixels)
        return out
    }
}
