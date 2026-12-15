import AVFoundation
import CoreImage
import Foundation

/// One still frame from the Mac's camera, for "look at this" requests (a note held up to the
/// camera, a gesture). Only runs when the planner calls the `camera` tool. The camera light
/// is on for about a second.
enum Camera {
    final class Grabber: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        private var frames = 0
        private var done = false
        private let lock = NSLock()
        var onImage: ((CGImage?) -> Void)?

        func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
            lock.lock()
            frames += 1
            // Skip the first frames while exposure and white balance settle.
            guard !done, frames >= 12, let pb = sb.imageBuffer else { lock.unlock(); return }
            done = true
            lock.unlock()
            let ci = CIImage(cvPixelBuffer: pb)
            onImage?(CIContext().createCGImage(ci, from: ci.extent))
        }
    }

    static func still(timeout: Double = 6) async throws -> CGImage {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted:
            throw SightError("camera access is off for this app (System Settings > Privacy & Security > Camera)")
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { throw SightError("camera access was not granted") }
        default: break
        }
        guard let device = AVCaptureDevice.default(for: .video) else { throw SightError("no camera found") }
        let session = AVCaptureSession()
        session.sessionPreset = .high
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw SightError("camera busy") }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let grabber = Grabber()
        output.setSampleBufferDelegate(grabber, queue: DispatchQueue(label: "sight.camera"))
        guard session.canAddOutput(output) else { throw SightError("camera output unavailable") }
        session.addOutput(output)
        defer { session.stopRunning() }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<CGImage, Error>) in
            let once = NSLock(); var resumed = false
            func finish(_ r: Result<CGImage, Error>) {
                once.lock(); defer { once.unlock() }
                guard !resumed else { return }
                resumed = true; c.resume(with: r)
            }
            grabber.onImage = { img in finish(img.map { .success($0) } ?? .failure(SightError("camera frame unreadable"))) }
            session.startRunning()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(.failure(SightError("camera timed out"))) }
        }
    }
}
