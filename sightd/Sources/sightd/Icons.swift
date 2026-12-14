import CoreGraphics
import CoreText
import CryptoKit
import Foundation

/// Names for icon-only buttons that have no accessibility label: each icon is cropped and
/// shown to the local vision model ("what does this icon do?"). Answers are cached on disk
/// by the icon's pixels, so an app's toolbar is labelled once and is free afterwards.
enum Icons {
    private static let cacheURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/sight/icons.json")
    nonisolated(unsafe) private static var cache: [String: String] = {
        (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: cacheURL))) ?? [:]
    }()

    /// Labels up to `limit` unnamed elements. Returns id → label.
    static func label(_ items: [(id: Int, box: Box)], frame: Frame, app: String, vlm: VLMClient, limit: Int = 24) async -> [Int: String] {
        var out: [Int: String] = [:]
        var dirty = false
        for item in items.prefix(limit) {
            // A little margin so the icon isn't clipped; skip things too small or too big to be icons.
            guard item.box.w >= 8, item.box.h >= 8, item.box.w <= 160, item.box.h <= 120 else { continue }
            let pad = 3.0
            let b = Box(x: item.box.x - pad, y: item.box.y - pad, w: item.box.w + 2 * pad, h: item.box.h + 2 * pad)
            guard let crop = Imaging.crop(frame.image, frame.toPixels(b)) else { continue }
            let key = hash(crop)
            if let hit = cache[key] { if !hit.isEmpty { out[item.id] = hit }; continue }
            // Upscale small icons so the model sees them clearly.
            let side = max(crop.width, crop.height)
            let img = side < 96 ? (upscale(crop, to: 96) ?? crop) : crop
            guard let path = try? Imaging.write(img, name: "icon-\(key.prefix(10)).png"),
                  let r = try? await vlm.describe(image: path, question:
                    "This is one button icon from the Mac app \(app). In 1 to 3 words, what does clicking it do? Reply with only those words, e.g. 'search', 'new message', 'settings', 'play'. If it is not an icon, reply 'none'.",
                    maxTokens: 12) else { continue }
            var name = r.text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
            if name.count > 30 || name.contains("none") || name.isEmpty { name = "" }
            cache[key] = name
            dirty = true
            if !name.isEmpty { out[item.id] = name }
        }
        if dirty {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(cache).write(to: cacheURL)
        }
        return out
    }

    private static func hash(_ img: CGImage) -> String {
        guard let data = img.dataProvider?.data as Data? else { return UUID().uuidString }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func upscale(_ img: CGImage, to side: Int) -> CGImage? {
        let s = Double(side) / Double(max(img.width, img.height))
        let w = Int(Double(img.width) * s), h = Int(Double(img.height) * s)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// The window image with numbered boxes over elements, for the planner to pick from
    /// ("set of marks"). Boxes are in global points.
    static func marked(_ frame: Frame, _ marks: [(id: Int, box: Box)]) -> CGImage? {
        let img = frame.image
        guard let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let H = Double(img.height)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 11 * frame.scale, nil)
        for m in marks {
            let p = frame.toPixels(m.box)
            let r = CGRect(x: p.x, y: H - p.y - p.h, width: p.w, height: p.h)   // flip to CG's bottom-left origin
            ctx.setStrokeColor(CGColor(red: 1, green: 0.1, blue: 0.4, alpha: 0.95))
            ctx.setLineWidth(2 * frame.scale / 2)
            ctx.stroke(r)
            let attr = NSAttributedString(string: "\(m.id)", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1)])
            let line = CTLineCreateWithAttributedString(attr)
            let tw = CTLineGetTypographicBounds(line, nil, nil, nil)
            let tag = CGRect(x: r.minX, y: r.maxY - 14 * frame.scale, width: tw + 6 * frame.scale, height: 14 * frame.scale)
            ctx.setFillColor(CGColor(red: 1, green: 0.1, blue: 0.4, alpha: 0.9))
            ctx.fill(tag)
            ctx.textPosition = CGPoint(x: tag.minX + 3 * frame.scale, y: tag.minY + 3 * frame.scale)
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage()
    }
}
