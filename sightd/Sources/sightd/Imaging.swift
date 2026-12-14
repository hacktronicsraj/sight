import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Axis-aligned box. Used for screen points (global, top-left) and image pixels.
struct Box: Codable, Equatable {
    var x: Double, y: Double, w: Double, h: Double
    var midX: Double { x + w / 2 }
    var midY: Double { y + h / 2 }
    var area: Double { w * h }
    func contains(_ px: Double, _ py: Double, pad: Double = 0) -> Bool {
        px >= x - pad && px <= x + w + pad && py >= y - pad && py <= y + h + pad
    }
    func distance(to px: Double, _ py: Double) -> Double {
        let dx = max(x - px, 0, px - (x + w)), dy = max(y - py, 0, py - (y + h))
        return (dx * dx + dy * dy).squareRoot()
    }
    func scaled(_ s: Double) -> Box { Box(x: x * s, y: y * s, w: w * s, h: h * s) }
    func offset(_ dx: Double, _ dy: Double) -> Box { Box(x: x + dx, y: y + dy, w: w, h: h) }
    func clamped(to b: Box) -> Box {
        let x0 = max(x, b.x), y0 = max(y, b.y)
        let x1 = min(x + w, b.x + b.w), y1 = min(y + h, b.y + b.h)
        return Box(x: x0, y: y0, w: max(0, x1 - x0), h: max(0, y1 - y0))
    }
    var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}

enum Imaging {
    static var workDir: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("sight", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// Delete captures older than `age` seconds so the work dir doesn't grow without bound.
    static func prune(olderThan age: TimeInterval = 600) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-age)
        for f in (try? fm.contentsOfDirectory(at: workDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < cutoff {
                try? fm.removeItem(at: f)
            }
        }
    }

    static func crop(_ img: CGImage, _ r: Box) -> CGImage? {
        img.cropping(to: r.clamped(to: Box(x: 0, y: 0, w: Double(img.width), h: Double(img.height)))
            .cgRect.integral)
    }

    /// Downscale so the longest side is at most `maxSide` pixels. Returns the image and scale applied.
    static func fit(_ img: CGImage, maxSide: Int) -> (CGImage, Double) {
        let long = max(img.width, img.height)
        guard long > maxSide else { return (img, 1) }
        let s = Double(maxSide) / Double(long)
        let w = Int(Double(img.width) * s), h = Int(Double(img.height) * s)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return (img, 1) }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (ctx.makeImage() ?? img, s)
    }

    /// Writes a PNG into the work dir and returns its absolute path.
    @discardableResult
    static func write(_ img: CGImage, name: String, to dir: URL? = nil) throws -> String {
        let url = (dir ?? workDir).appendingPathComponent(name)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw SightError("cannot write \(url.path)")
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { throw SightError("cannot write \(url.path)") }
        return url.path
    }
}

struct SightError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}
