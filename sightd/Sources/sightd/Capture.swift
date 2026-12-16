import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// A captured frame plus the mapping from its pixels to global screen points.
struct Frame {
    var image: CGImage           // full-resolution pixels
    var origin: (x: Double, y: Double)  // global screen point of pixel (0,0)
    var scale: Double            // pixels per point (2 on Retina; 1 for files)
    var app: String
    var windowTitle: String?
    var isScreen: Bool

    /// Pixel box -> global screen points (identity for files).
    func toPoints(_ b: Box) -> Box { b.scaled(1 / scale).offset(origin.x, origin.y) }
    func toPixels(_ b: Box) -> Box { b.offset(-origin.x, -origin.y).scaled(scale) }
    var bounds: Box { toPoints(Box(x: 0, y: 0, w: Double(image.width), h: Double(image.height))) }
}

enum Capture {
    /// Captures the display that holds the frontmost window (any monitor; the main one
    /// when there is no window) and crops to that window's frame when `window` is true.
    /// The frame comes from the AX tree, so it is exact. Coordinates stay global points.
    static func screen(window: Bool, windowFrame: Box?, app: String, title: String?) async throws -> Frame {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else { throw SightError("no display (Screen Recording permission missing?)") }
        let display = pickDisplay(content.displays, for: windowFrame)
        let bounds = CGDisplayBounds(display.displayID)   // global points, top-left origin
        let scale = Double(NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID }?.backingScaleFactor ?? 2)
        let cfg = SCStreamConfiguration()
        cfg.width = Int(Double(display.width) * scale)
        cfg.height = Int(Double(display.height) * scale)
        cfg.showsCursor = false
        cfg.captureResolution = .best
        var frame: Frame
        if Privacy.app != nil {
            // Private mode: only that app's windows, composited at their screen positions.
            let (img, origin) = try await Privacy.capture(display: display, content: content, scale: scale)
            frame = Frame(image: img, origin: origin, scale: scale, app: app, windowTitle: title, isScreen: true)
        } else {
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let full = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            frame = Frame(image: full, origin: (Double(bounds.minX), Double(bounds.minY)), scale: scale,
                          app: app, windowTitle: title, isScreen: true)
        }
        if window, let wf = windowFrame, wf.w > 50, wf.h > 50 {
            // Only the part of the window in the captured image (this display).
            let fb = frame.bounds
            let x0 = max(wf.x, fb.x), y0 = max(wf.y, fb.y)
            let x1 = min(wf.x + wf.w, fb.x + fb.w), y1 = min(wf.y + wf.h, fb.y + fb.h)
            if x1 - x0 > 50, y1 - y0 > 50, let cropped = Imaging.crop(frame.image, frame.toPixels(Box(x: x0, y: y0, w: x1 - x0, h: y1 - y0))) {
                frame.image = cropped
                frame.origin = (x0, y0)
            }
        }
        return frame
    }

    /// The display covering most of the window; else the one under the pointer; else main.
    static func pickDisplay(_ displays: [SCDisplay], for wf: Box?) -> SCDisplay {
        if let wf, wf.w > 0, wf.h > 0 {
            let r = CGRect(x: wf.x, y: wf.y, width: wf.w, height: wf.h)
            let best = displays.max { a, b in
                let ia = CGDisplayBounds(a.displayID).intersection(r), ib = CGDisplayBounds(b.displayID).intersection(r)
                return (ia.isNull ? 0 : ia.width * ia.height) < (ib.isNull ? 0 : ib.width * ib.height)
            }
            if let best, !CGDisplayBounds(best.displayID).intersection(r).isNull { return best }
        }
        if let loc = CGEvent(source: nil)?.location,
           let d = displays.first(where: { CGDisplayBounds($0.displayID).contains(loc) }) { return d }
        return displays.first { $0.displayID == CGMainDisplayID() } ?? displays[0]
    }

    static func file(_ path: String) throws -> Frame {
        Frame(image: try OCR.loadImage(path), origin: (0, 0), scale: 1,
              app: "", windowTitle: (path as NSString).lastPathComponent, isScreen: false)
    }
}
