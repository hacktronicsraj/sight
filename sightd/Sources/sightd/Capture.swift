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
    /// Captures the main display and crops to the frontmost window's frame when
    /// `window` is true (the frame comes from the AX tree, so it is exact).
    static func screen(window: Bool, windowFrame: Box?, app: String, title: String?) async throws -> Frame {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw SightError("no display (Screen Recording permission missing?)")
        }
        let scale = Double(NSScreen.main?.backingScaleFactor ?? 2)
        let cfg = SCStreamConfiguration()
        cfg.width = Int(Double(display.width) * scale)
        cfg.height = Int(Double(display.height) * scale)
        cfg.showsCursor = false
        cfg.captureResolution = .best
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let full = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        var frame = Frame(image: full, origin: (0, 0), scale: scale, app: app, windowTitle: title, isScreen: true)
        if window, let wf = windowFrame, wf.w > 50, wf.h > 50,
           let cropped = Imaging.crop(full, frame.toPixels(wf)) {
            frame.image = cropped
            frame.origin = (wf.x, wf.y)
        }
        return frame
    }

    static func file(_ path: String) throws -> Frame {
        Frame(image: try OCR.loadImage(path), origin: (0, 0), scale: 1,
              app: "", windowTitle: (path as NSString).lastPathComponent, isScreen: false)
    }
}
