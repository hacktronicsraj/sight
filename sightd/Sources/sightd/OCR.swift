import CoreGraphics
import Foundation
import ImageIO
import Vision
import CoreML

/// One recognized text line. Box is in image pixels, top-left origin.
struct TextLine: Codable {
    var text: String
    var confidence: Float
    var x: Double, y: Double, w: Double, h: Double
}

enum OCR {
    static func loadImage(_ path: String) throws -> CGImage {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw NSError(domain: "sight", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot read \(path)"])
        }
        return img
    }

    /// Apple Vision text recognition (accurate mode). Runs on the Neural Engine.
    static func recognize(_ image: CGImage, languages: [String] = ["en-US"]) throws -> [TextLine] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.recognitionLanguages = languages
        // The Neural Engine can transiently refuse work (e5rt errors) when another model
        // is loading; retry, then fall back to the CPU path.
        do {
            try VNImageRequestHandler(cgImage: image).perform([req])
        } catch {
            Thread.sleep(forTimeInterval: 0.5)
            do { try VNImageRequestHandler(cgImage: image).perform([req]) } catch {
                if let cpu = MLComputeDevice.allComputeDevices.first(where: { if case .cpu = $0 { return true }; return false }) {
                    req.setComputeDevice(cpu, for: .main)
                }
                try VNImageRequestHandler(cgImage: image).perform([req])
            }
        }
        let W = Double(image.width), H = Double(image.height)
        return (req.results ?? []).compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            let b = obs.boundingBox  // normalized, bottom-left origin
            return TextLine(text: top.string, confidence: top.confidence,
                            x: b.minX * W, y: (1 - b.maxY) * H, w: b.width * W, h: b.height * H)
        }
    }
}
