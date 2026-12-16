import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Live screen: a continuous low-resolution stream of the display with the front window,
/// reduced to a tiny luminance grid per frame. It answers "has the screen changed since t?"
/// and "wait until it settles", so actions wait exactly as long as the app needs instead of
/// fixed sleeps, and the next observe can be prepared while the planner thinks.
/// (Sight's counterpart to a live video feed; the planner never sees the frames.)
final class LiveScreen: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = LiveScreen()

    private let lock = NSLock()
    private var stream: SCStream?
    private var displayID: CGDirectDisplayID = 0
    private var displayBounds = CGRect.zero
    private var region: CGRect?             // global points; nil = whole display
    private var prev: [Float] = []
    private var _lastChange = Date.distantPast
    private var _lastFrame = Date.distantPast
    private var starting = false
    private var privacyKey = ""             // private mode's app when the stream started
    private let queue = DispatchQueue(label: "sight.live")
    static let gridW = 40, gridH = 26

    var running: Bool { lock.lock(); defer { lock.unlock() }; return stream != nil && Date().timeIntervalSince(_lastFrame) < 2 }
    var lastChange: Date { lock.lock(); defer { lock.unlock() }; return _lastChange }
    var disabled: Bool { ProcessInfo.processInfo.environment["SIGHT_LIVE"] == "0" }

    /// Watch the area of this window (global points). Restarts the stream if it's on another display.
    func watch(_ window: CGRect?) {
        guard !disabled else { return }
        lock.lock()
        region = window
        let needDisplay = window.flatMap { displayFor($0) } ?? CGMainDisplayID()
        let restart = stream == nil || needDisplay != displayID || (Privacy.app ?? "") != privacyKey
        let busy = starting
        if restart && !busy { privacyKey = Privacy.app ?? "" }
        lock.unlock()
        if restart && !busy { Task { await self.start(display: needDisplay) } }
    }

    private func displayFor(_ r: CGRect) -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8), n: UInt32 = 0
        CGGetActiveDisplayList(8, &ids, &n)
        return ids.prefix(Int(n)).max { a, b in
            let ia = CGDisplayBounds(a).intersection(r), ib = CGDisplayBounds(b).intersection(r)
            return (ia.isNull ? 0 : ia.width * ia.height) < (ib.isNull ? 0 : ib.width * ib.height)
        }
    }

    private func start(display: CGDirectDisplayID) async {
        lock.lock(); starting = true; let old = stream; stream = nil; lock.unlock()
        defer { lock.lock(); starting = false; lock.unlock() }
        if let old { try? await old.stopCapture() }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let d = content.displays.first(where: { $0.displayID == display }) ?? content.displays.first else { return }
            let cfg = SCStreamConfiguration()
            cfg.width = 480
            cfg.height = max(2, Int(480.0 * Double(d.height) / Double(max(1, d.width))))
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.showsCursor = false
            cfg.queueDepth = 3
            let filter = Privacy.filter(display: d, content: content) ?? SCContentFilter(display: d, excludingWindows: [])
            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            lock.lock(); stream = s; displayID = d.displayID; displayBounds = CGDisplayBounds(d.displayID); prev = []; lock.unlock()
        } catch {
            log("live: stream failed: \(error)")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock(); if self.stream === stream { self.stream = nil }; lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = sb.imageBuffer else { return }
        // Idle frames (nothing changed) are still delivered with status .idle; skip their pixels.
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = atts.first?[.status] as? Int, let st = SCFrameStatus(rawValue: raw), st != .complete {
            lock.lock(); _lastFrame = Date(); lock.unlock()
            return
        }
        lock.lock(); let reg = region; let db = displayBounds; lock.unlock()
        let grid = Self.signature(pb, region: reg, display: db)
        lock.lock()
        _lastFrame = Date()
        if !prev.isEmpty, prev.count == grid.count {
            var changedCells = 0
            for i in 0..<grid.count where abs(grid[i] - prev[i]) > 10 { changedCells += 1 }
            if changedCells > 0 { _lastChange = Date() }
        }
        prev = grid
        lock.unlock()
    }

    /// Average luminance of a gridW × gridH grid over the region (or the whole frame).
    static func signature(_ pb: CVPixelBuffer, region: CGRect?, display: CGRect) -> [Float] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let p = base.assumingMemoryBound(to: UInt8.self)
        var x0 = 0, y0 = 0, x1 = w, y1 = h
        if let r = region, display.width > 0 {
            let sx = Double(w) / display.width, sy = Double(h) / display.height
            let c = r.intersection(display)
            if !c.isNull, c.width > 20, c.height > 20 {
                x0 = max(0, Int((c.minX - display.minX) * sx)); x1 = min(w, Int((c.maxX - display.minX) * sx))
                y0 = max(0, Int((c.minY - display.minY) * sy)); y1 = min(h, Int((c.maxY - display.minY) * sy))
            }
        }
        var out = [Float](repeating: 0, count: gridW * gridH)
        let cw = max(1, (x1 - x0) / gridW), ch = max(1, (y1 - y0) / gridH)
        for gy in 0..<gridH {
            for gx in 0..<gridW {
                var sum = 0, n = 0
                // 3×3 samples per cell is enough to see real changes and ignore a blinking caret.
                for sy in 0..<3 {
                    let y = min(h - 1, y0 + gy * ch + (sy * 2 + 1) * ch / 6)
                    for sx in 0..<3 {
                        let x = min(w - 1, x0 + gx * cw + (sx * 2 + 1) * cw / 6)
                        let o = y * row + x * 4
                        sum += (Int(p[o]) + 2 * Int(p[o + 1]) + Int(p[o + 2])) / 4
                        n += 1
                    }
                }
                out[gy * gridW + gx] = Float(sum) / Float(max(1, n))
            }
        }
        return out
    }

    struct Settle { var changed: Bool; var waited: Double; var settled: Bool }

    /// After an action at `since`: wait until the screen has been still for `quiet` seconds.
    /// Waits at least `atLeast` (apps react after a beat), at most `max`.
    /// Without a live stream, falls back to a fixed `fallback` sleep.
    func settle(since: Date, atLeast: Double = 0.15, quiet: Double = 0.3, max: Double = 2.5, fallback: Double) async -> Settle {
        guard running else {
            try? await Task.sleep(nanoseconds: UInt64(fallback * 1e9))
            return Settle(changed: true, waited: fallback, settled: false)
        }
        while true {
            let now = Date()
            let waited = now.timeIntervalSince(since)
            let last = lastChange
            let changed = last > since
            if waited >= max { return Settle(changed: changed, waited: waited, settled: false) }
            if waited >= atLeast {
                // Nothing changed yet: give slow apps a little longer before calling it "no change".
                if changed ? now.timeIntervalSince(last) >= quiet : waited >= Swift.max(0.6, atLeast) {
                    return Settle(changed: changed, waited: waited, settled: true)
                }
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    /// Waits up to `timeout` for the next screen change after `since`. true if one came.
    func nextChange(after since: Date, timeout: Double) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if lastChange > since { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return lastChange > since
    }
}
