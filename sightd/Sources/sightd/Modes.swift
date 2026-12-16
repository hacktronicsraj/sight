import AppKit
import AVFoundation
import Foundation
import ScreenCaptureKit

/// Per-request options from the task JSON line:
///   {"t":"task","text":"…","voice":true,"mode":"dry-run"|"guide","private_app":"Safari"}
struct TaskOptions: Equatable {
    var voice = false
    /// normal | dry-run | guide
    var mode = "normal"
    /// Bundle id or app name; capture and actions are limited to this app.
    var privateApp: String?

    var noActing: Bool { mode != "normal" }

    init(mode: String = "normal", privateApp: String? = nil, voice: Bool = false) {
        self.mode = Self.normalizeMode(mode)
        self.privateApp = privateApp.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        self.voice = voice
    }

    /// From a task JSON object; missing fields fall back to SIGHT_MODE / SIGHT_PRIVATE_APP.
    init(_ o: [String: Any]?) {
        let env = ProcessInfo.processInfo.environment
        self.init(mode: (o?["mode"] as? String) ?? env["SIGHT_MODE"] ?? "normal",
                  privateApp: (o?["private_app"] as? String) ?? env["SIGHT_PRIVATE_APP"],
                  voice: (o?["voice"] as? Bool) ?? false)
    }

    static func normalizeMode(_ m: String) -> String {
        switch m.lowercased().replacingOccurrences(of: "_", with: "-") {
        case "dry-run", "dryrun", "dry", "preview": return "dry-run"
        case "guide", "teach", "show": return "guide"
        default: return "normal"
        }
    }

    /// Instruction put in front of the request for Claude in non-default modes.
    var preamble: String {
        var out: [String] = []
        switch mode {
        case "dry-run":
            out.append("[Dry run: the user wants to see what you would do, without doing it. Acting tools are simulated: they mark the target on screen with a numbered label and return \"dry-run: would …\"; the screen does not change. Plan the task with them as usual, then say briefly what you would do.]")
        case "guide":
            out.append("[Guide mode: don't do it for the user. Explain the steps for them to do themselves, one at a time, pointing at each control with annotate, then wait_for or observe until they've done it. Acting tools are disabled.]")
        default: break
        }
        if let p = privateApp { out.append("[Private mode: only \(p) is visible to you and only it can be acted on.]") }
        return out.joined(separator: "\n")
    }
}

/// The current request's options, shared from the agent session (`sightd agent --session`) with
/// its MCP tools process (a child of claude) through a small JSON file keyed by claude's pid:
/// ~/Library/Caches/sight/task-<claude pid>.json. The tools process reads it on every call, so the
/// mode can change per request. Without the file (e.g. `claude mcp add sight`), SIGHT_MODE and
/// SIGHT_PRIVATE_APP apply.
enum TaskState {
    nonisolated(unsafe) static var current = TaskOptions(nil)
    nonisolated(unsafe) static var turn = 0

    static func file(claudePid: Int32) -> URL { Overlay.dir.appendingPathComponent("task-\(claudePid).json") }

    static func write(claudePid: Int32, turn: Int, _ o: TaskOptions) {
        var obj: [String: Any] = ["turn": turn, "mode": o.mode, "voice": o.voice]
        if let p = o.privateApp { obj["private_app"] = p }
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? d.write(to: file(claudePid: claudePid), options: .atomic)
    }

    static func remove(claudePid: Int32) { try? FileManager.default.removeItem(at: file(claudePid: claudePid)) }

    /// Tools process: refresh `current` from the parent claude's state file (cheap: one small read).
    static func refresh() {
        guard let d = try? Data(contentsOf: file(claudePid: getppid())),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }
        current = TaskOptions(mode: o["mode"] as? String ?? "normal", privateApp: o["private_app"] as? String,
                              voice: o["voice"] as? Bool ?? false)
        turn = o["turn"] as? Int ?? 0
    }

    /// Drop state files from sessions that are gone.
    static func pruneStale() {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(atPath: Overlay.dir.path)) ?? [] where f.hasPrefix("task-") && f.hasSuffix(".json") {
            if let pid = Int32(f.dropFirst(5).dropLast(5)), kill(pid, 0) != 0 {
                try? fm.removeItem(at: Overlay.dir.appendingPathComponent(f))
            }
        }
    }
}

// MARK: private mode

/// Private mode: Sight sees only one app's windows and acts only inside them.
enum Privacy {
    static var app: String? { TaskState.current.privateApp }

    static func matchesName(_ name: String, _ p: String) -> Bool {
        let a = name.lowercased().replacingOccurrences(of: ".app", with: ""), b = p.lowercased()
        return a == b || running(p)?.localizedName?.lowercased() == a
    }

    static func matches(_ a: NSRunningApplication?, _ p: String) -> Bool {
        guard let a else { return false }
        return a.bundleIdentifier?.lowercased() == p.lowercased() || a.localizedName?.lowercased() == p.lowercased()
    }

    static func running(_ p: String) -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { matches($0, p) }
    }

    /// Whether the front app may be read (AX) and typed into.
    static var allowsFrontApp: Bool {
        guard let p = app else { return true }
        return matches(NSWorkspace.shared.frontmostApplication, p)
    }

    /// Capture filter that includes only the private app's windows; nil when private mode is off.
    static func filter(display: SCDisplay, content: SCShareableContent) -> SCContentFilter? {
        guard let p = app else { return nil }
        let apps = content.applications.filter {
            $0.bundleIdentifier.lowercased() == p.lowercased() || $0.applicationName.lowercased() == p.lowercased()
        }
        return SCContentFilter(display: display, including: apps, exceptingWindows: [])
    }

    /// Captures only the private app's windows on this display, each on its own (so nothing else
    /// can show through), composited back to front onto their bounding box. Returns the image and
    /// the global point of its top-left pixel.
    static func capture(display: SCDisplay, content: SCShareableContent, scale: Double) async throws -> (CGImage, (x: Double, y: Double)) {
        guard let p = app else { throw SightError("private mode is off") }
        let notOpen = SightError("private mode: no window of \(p) is on screen, and nothing else may be seen. Open \(p) first (open app=\"\(p)\").")
        guard let r = running(p) else { throw notOpen }
        let db = CGDisplayBounds(display.displayID)
        // Window-server order is front to back; draw back to front.
        let order = ((CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? [])
            .compactMap { $0[kCGWindowNumber as String] as? UInt32 }
        let wins = content.windows
            .filter { $0.owningApplication?.processID == r.processIdentifier && $0.isOnScreen && $0.windowLayer == 0
                      && $0.frame.width > 20 && $0.frame.height > 20 && $0.frame.intersects(db) }
            .sorted { (order.firstIndex(of: $0.windowID) ?? 0) > (order.firstIndex(of: $1.windowID) ?? 0) }
        guard !wins.isEmpty else { throw notOpen }
        let box = wins.map(\.frame).reduce(wins[0].frame) { $0.union($1) }.intersection(db)
        let W = Int(box.width * scale), H = Int(box.height * scale)
        guard W > 0, H > 0, let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw notOpen }
        ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        for w in wins {
            let cfg = SCStreamConfiguration()
            cfg.width = Int(w.frame.width * scale); cfg.height = Int(w.frame.height * scale)
            cfg.showsCursor = false
            cfg.captureResolution = .best
            cfg.ignoreShadowsSingleWindow = true
            guard let img = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: cfg) else { continue }
            // CG's origin is bottom-left.
            let x = (w.frame.minX - box.minX) * scale, yTop = (w.frame.minY - box.minY) * scale
            ctx.draw(img, in: CGRect(x: x, y: Double(H) - yTop - w.frame.height * scale, width: w.frame.width * scale, height: w.frame.height * scale))
        }
        guard let out = ctx.makeImage() else { throw notOpen }
        return (out, (Double(box.minX), Double(box.minY)))
    }

    /// Refuses a point that isn't on one of the private app's windows (the topmost normal window there).
    static func check(_ x: Double, _ y: Double) throws {
        guard let p = app else { return }
        guard let r = running(p) else { throw SightError("private mode: \(p) is not running; only \(p) may be acted on.") }
        let pt = CGPoint(x: x, y: y)
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        // Front to back: the first normal window under the point must be the private app's.
        for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let d = w[kCGWindowBounds as String] as? [String: Any],
                  let b = CGRect(dictionaryRepresentation: d as CFDictionary), b.contains(pt) else { continue }
            if (w[kCGWindowOwnerPID as String] as? Int32) == r.processIdentifier { return }
            break
        }
        throw SightError("private mode: (\(Int(x)),\(Int(y))) is outside \(p)'s windows; refused. Only \(p) may be acted on.")
    }
}

// MARK: dry-run / guide gate

/// In dry-run and guide modes the acting tools don't act: they mark their target on screen
/// ("1: click Search") and say what they would have done. Private mode's keyboard/open rules
/// are here too (point targets are checked in Operator.resolve).
enum Gate {
    static let acting: Set<String> = ["click", "type", "key", "scroll", "open", "drag", "hover"]
    nonisolated(unsafe) private static var shapes: [[String: Any]] = []
    nonisolated(unsafe) private static var count = 0
    nonisolated(unsafe) private static var shapesTurn = -1

    static func check(_ name: String, _ a: [String: Any], _ op: Operator) async throws -> Operator.Result? {
        guard acting.contains(name) else { return nil }
        let st = TaskState.current
        func s(_ k: String) -> String? { (a[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        func i(_ k: String) -> Int? { (a[k] as? Int) ?? (a[k] as? Double).map(Int.init) ?? (a[k] as? String).flatMap(Int.init) }
        func n(_ k: String) -> Double? { (a[k] as? Double) ?? (a[k] as? Int).map(Double.init) }
        let hasTarget = i("id") != nil || s("query") != nil

        if let p = st.privateApp {
            let refuse = { (why: String) in Operator.Result(text: "private mode: refused — \(why) Only \(p) may be seen or acted on.", isError: true) }
            switch name {
            case "open":
                guard let app = s("app"), Privacy.matchesName(app, p) else { return refuse("open is limited to \(p) itself (open app=\"\(p)\").") }
            case "key", "type":
                if !(name == "type" && hasTarget) && !Privacy.allowsFrontApp {
                    return refuse("the keyboard goes to \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app").")
                }
            case "scroll":
                if let x = n("x"), let y = n("y") { try Privacy.check(x, y) }
                else if let id = i("id"), let c = op.elementCenter(id) { try Privacy.check(c.0, c.1) }
                else if !Privacy.allowsFrontApp { return refuse("the front window is another app's.") }
            default: break   // click/hover/drag/type with a target: Operator.resolve checks the point
            }
        }
        guard st.noActing else { return nil }

        if shapesTurn != TaskState.turn { shapesTurn = TaskState.turn; shapes = []; count = 0 }
        count += 1
        let k = count
        var pt: (Double, Double)?
        var what = ""
        switch name {
        case "click", "hover":
            let (p, label) = try await op.previewTarget(id: i("id"), query: s("query"), x: n("x"), y: n("y"))
            pt = p
            let verb = name == "hover" ? "hover over" : (i("count") ?? 1) >= 2 ? "double-click" : s("button") == "right" ? "right-click" : "click"
            what = "\(verb) " + (label.isEmpty ? "(\(Int(p.0)),\(Int(p.1)))" : label.prefix(40).description)
        case "drag":
            let (f, lf) = try await op.previewTarget(id: i("from_id"), query: s("from_query"), x: n("from_x"), y: n("from_y"))
            let (t, lt) = try await op.previewTarget(id: i("to_id"), query: s("to_query"), x: n("to_x"), y: n("to_y"))
            pt = t
            what = "drag \(lf.isEmpty ? "here" : String(lf.prefix(25))) to \(lt.isEmpty ? "here" : String(lt.prefix(25)))"
            shapes.append(["kind": "arrow", "x": t.0, "y": t.1, "from_x": f.0, "from_y": f.1, "text": ""])
        case "type":
            let t = (a["text"] as? String) ?? ""
            what = "type \"\(t.prefix(30))\(t.count > 30 ? "…" : "")\"" + ((a["submit"] as? Bool) == true ? " + Return" : "")
            if hasTarget {
                let (p, label) = try await op.previewTarget(id: i("id"), query: s("query"), x: nil, y: nil)
                pt = p
                if !label.isEmpty { what += " into \(label.prefix(30))" }
            } else if let f = AX.focusedElement(), f.w > 0 {
                pt = (f.x + f.w / 2, f.y + f.h / 2)
            }
        case "scroll":
            what = "scroll \(s("direction") ?? "down")"
            if let x = n("x"), let y = n("y") { pt = (x, y) }
            else if let id = i("id"), let c = op.elementCenter(id) { pt = c }
            else if let b = Instant.frontWindowBounds(NSWorkspace.shared.frontmostApplication) { pt = (b.midX, b.midY) }
        case "key":
            what = "press \(s("combo") ?? "")"
            if let f = AX.focusedElement(), f.w > 0 { pt = (f.x + f.w / 2, f.y + f.h / 2) }
        case "open":
            what = "open " + [s("app"), s("url").map { String($0.prefix(60)) }].compactMap { $0 }.joined(separator: " ")
        default: break
        }
        let label = "\(k): \(what)"
        if let pt {
            if name != "drag" { shapes.append(["kind": "circle", "x": pt.0, "y": pt.1, "r": 22, "text": label]) }
            else { shapes[shapes.count - 1]["text"] = label }
            if shapes.count > 12 { shapes.removeFirst(shapes.count - 12) }
            Overlay.annotate(shapes, seconds: 120)
            Overlay.point(pt.0, pt.1, label: String(label.prefix(40)))
        }
        let guide = st.mode == "guide"
        Overlay.status((guide ? "Guide: " : "Dry run: ") + label, style: "paused")
        let at = pt.map { " at (\(Int($0.0)),\(Int($0.1)))" } ?? ""
        if guide {
            return .init(text: "guide mode: not done — the user does it themselves. Step \(k) (\(what))\(at) is marked on screen. Tell them what to do, then wait_for or observe until they have done it.")
        }
        return .init(text: "dry-run: would \(what)\(at) — not done, shown on screen as \(k). The screen is unchanged; continue with the next steps you would take.")
    }
}

// MARK: spoken replies

/// Speaks short final answers aloud with the on-device voice. SIGHT_SPEAK=1 always, =0 never;
/// by default only for requests that came by voice ({"voice": true}).
enum Speech {
    nonisolated(unsafe) private static var synth: AVSpeechSynthesizer?

    static func enabled(voice: Bool) -> Bool {
        switch (ProcessInfo.processInfo.environment["SIGHT_SPEAK"] ?? "").lowercased() {
        case "1", "on", "true", "yes", "always": return true
        case "0", "off", "false", "no", "never": return false
        default: return voice
        }
    }

    /// The first sentence(s), at most ~25 words; nil for nothing worth saying ("Done.").
    static func brief(_ text: String, maxWords: Int = 25) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.lowercased() != "done." && t.lowercased() != "done" else { return nil }
        var sentences: [String] = []
        t.enumerateSubstrings(in: t.startIndex..., options: .bySentences) { sub, _, _, _ in
            if let s = sub?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { sentences.append(s) }
        }
        var out: [String] = [], words = 0
        for s in sentences {
            let w = s.split(whereSeparator: { $0.isWhitespace }).count
            if out.isEmpty && w > maxWords {
                return s.split(whereSeparator: { $0.isWhitespace }).prefix(maxWords).joined(separator: " ") + "…"
            }
            if words + w > maxWords { break }
            out.append(s); words += w
        }
        return out.isEmpty ? nil : out.joined(separator: " ")
    }

    static func say(_ text: String) {
        DispatchQueue.main.async {
            let s = synth ?? AVSpeechSynthesizer()
            synth = s
            s.stopSpeaking(at: .immediate)
            let u = AVSpeechUtterance(string: text)
            u.prefersAssistiveTechnologySettings = true
            s.speak(u)
        }
    }

    static func stop() {
        DispatchQueue.main.async { synth?.stopSpeaking(at: .immediate) }
    }

    /// Waits until speech has finished (for the CLI test).
    static func waitUntilDone(timeout: Double) async {
        try? await Task.sleep(nanoseconds: 300_000_000)
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            let speaking = await MainActor.run { synth?.isSpeaking ?? false }
            if !speaking { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
