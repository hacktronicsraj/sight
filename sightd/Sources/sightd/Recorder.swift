import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Records every agent run as training data, locally only:
///   ~/Library/Application Support/sight/datasets/agent/<run-id>/
///     run.jsonl     the conversation: task, steers, Claude's text, tool calls and results, outcome
///     tools.jsonl   per tool call from the tools process: args, result, timing, screen frame
///     frames/*.jpg  the screen (front window) the planner was looking at before each action
///   ~/Library/Application Support/sight/datasets/agent/index.jsonl   one line per finished request
/// What it's for: find where the agent struggles (failed steps, Esc stops, takeovers, steers =
/// corrections), build eval sets from real use, and later fine-tune local models
/// (grounding, the decision model, a small planner).
/// No frames while a password field / Secure Input / an authentication prompt is up.
/// SIGHT_RECORD=0 turns it off. Oldest runs are deleted past SIGHT_RECORD_MAX_GB (default 10).
enum Recorder {
    static var enabled: Bool { ProcessInfo.processInfo.environment["SIGHT_RECORD"] != "0" }

    static let root: URL = {
        let d = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/sight/datasets/agent", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return d
    }()

    static func newRunDir() -> URL? {
        guard enabled else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let dir = root.appendingPathComponent("\(f.string(from: Date()))-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("frames"), withIntermediateDirectories: true)
        prune()
        return dir
    }

    private static let lock = NSLock()

    static func append(_ obj: [String: Any], to file: URL) {
        var o = obj
        o["ts"] = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        guard var d = try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes]) else { return }
        d.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        if let h = try? FileHandle(forWritingTo: file) {
            h.seekToEndOfFile(); h.write(d); try? h.close()
        } else {
            try? d.write(to: file)
        }
    }

    /// JPEG of the frame, ≤1280 px. Returns the file name.
    static func saveFrame(_ img: CGImage, in dir: URL, name: String) -> String? {
        let (small, _) = Imaging.fit(img, maxSide: 1280)
        let url = dir.appendingPathComponent("frames/\(name).jpg")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, small, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? "frames/\(name).jpg" : nil
    }

    static var sensitiveScreen: Bool {
        IsSecureEventInputEnabled() || Operator.authApps.contains(NSWorkspace.shared.frontmostApplication?.localizedName ?? "")
    }

    /// Keeps the dataset under the size cap by deleting the oldest runs.
    static func prune() {
        let capGB = Double(ProcessInfo.processInfo.environment["SIGHT_RECORD_MAX_GB"] ?? "") ?? 10
        let fm = FileManager.default
        guard let runs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var sized: [(URL, Int)] = runs.filter { $0.hasDirectoryPath }.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { run in
            let files = fm.enumerator(at: run, includingPropertiesForKeys: [.fileSizeKey])?.compactMap { $0 as? URL } ?? []
            return (run, files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) })
        }
        var total = sized.reduce(0) { $0 + $1.1 }
        let cap = Int(capGB * 1_073_741_824)
        while total > cap, !sized.isEmpty {
            let (run, size) = sized.removeFirst()
            try? fm.removeItem(at: run)
            total -= size
        }
    }
}

/// The tools-process side (sightd mcp): one line per tool call, with the frame it acted on.
final class ToolRecorder {
    let dir: URL?
    private var n = 0
    private var lastFrameSaved = Date.distantPast
    private var lastFrameName: String?

    init() {
        if Recorder.enabled, let p = ProcessInfo.processInfo.environment["SIGHT_TRACE_DIR"], !p.isEmpty {
            dir = URL(fileURLWithPath: p, isDirectory: true)
        } else {
            dir = nil
        }
    }

    /// The screen the planner last saw; only written again when it has changed since.
    func frameName(_ op: Operator) -> String? {
        guard let dir, let img = op.lastImage, !Recorder.sensitiveScreen else { return nil }
        if let last = lastFrameName, op.lastImageAt <= lastFrameSaved { return last }
        n += 1
        let name = Recorder.saveFrame(img, in: dir, name: String(format: "%04d", n))
        lastFrameName = name
        lastFrameSaved = Date()
        return name
    }

    func record(tool: String, args: [String: Any], result: Operator.Result, ms: Int, frame: String?, frameAfter: String?) {
        guard let dir else { return }
        var a = args
        // Typed text in secure contexts never reaches here (type refuses them), but be safe.
        if Recorder.sensitiveScreen, a["text"] != nil { a["text"] = "(redacted)" }
        var o: [String: Any] = ["tool": tool, "args": a, "result": String(result.text.prefix(20000)),
                                "error": result.isError, "ms": ms,
                                "app": NSWorkspace.shared.frontmostApplication?.localizedName ?? ""]
        if let frame { o["frame"] = frame }
        if let frameAfter, frameAfter != frame { o["frame_after"] = frameAfter }
        if result.imagePNGBase64 != nil { o["returned_image"] = true }
        Recorder.append(o, to: dir.appendingPathComponent("tools.jsonl"))
    }
}
