import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Sight's on-screen layer: shows where the agent is about to act, what it is doing, annotations
/// for "show me how", and the countdown before risky steps. It also watches the user's own
/// mouse and keyboard: Esc twice stops the agent, and any input pauses it (see Signals).
///
/// One `sightd overlay` process per user session, started on demand by whoever needs it
/// (the MCP tools, the agent session). Messages are JSON datagrams on a Unix socket.
/// The windows are excluded from screen capture, so Sight never sees (or OCRs) its own overlay.
/// Coordinates are global screen points, top-left origin (the same space as observe/click).
enum Overlay {
    static let dir: URL = {
        let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/sight", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static var socketPath: String { dir.appendingPathComponent("overlay.sock").path }
    static var lockPath: String { dir.appendingPathComponent("overlay.lock").path }
    static var disabled: Bool { ProcessInfo.processInfo.environment["SIGHT_OVERLAY"] == "0" }

    // MARK: client

    static func point(_ x: Double, _ y: Double, label: String = "") { send(["t": "point", "x": x, "y": y, "label": label]) }
    static func status(_ text: String, style: String = "work", seconds: Double = 0) {
        send(["t": "status", "text": text, "style": style, "seconds": seconds])
    }
    static func hideStatus() { send(["t": "status", "text": ""]) }
    static func annotate(_ shapes: [[String: Any]], seconds: Double) { send(["t": "annotate", "shapes": shapes, "seconds": seconds]) }
    static func clearAnnotations() { send(["t": "clear"]) }
    static func countdown(_ text: String, seconds: Int) { send(["t": "countdown", "text": text, "seconds": seconds]) }
    static func alive() { send(["t": "alive"]) }

    nonisolated(unsafe) private static var lastSpawn = Date.distantPast
    private static let spawnLock = NSLock()

    static func send(_ msg: [String: Any]) {
        guard !disabled, let data = try? JSONSerialization.data(withJSONObject: msg) else { return }
        ensureRunning()
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var addr = unixAddr(socketPath)
        _ = data.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        }
    }

    static func isRunning() -> Bool {
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return true
    }

    /// Starts `sightd overlay` in its own session (so it outlives the caller's process group).
    static func ensureRunning() {
        spawnLock.lock(); defer { spawnLock.unlock() }
        if isRunning() { return }
        if Date().timeIntervalSince(lastSpawn) < 5 { return }
        lastSpawn = Date()
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        for fd: Int32 in [0, 1, 2] { posix_spawn_file_actions_addopen(&fa, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
        let path = Agent.selfPath()
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(path), strdup("overlay"), nil]
        var pid: pid_t = 0
        posix_spawn(&pid, path, &fa, &attr, argv, environ)
        argv.forEach { free($0) }
        posix_spawn_file_actions_destroy(&fa)
        posix_spawnattr_destroy(&attr)
        // Give it a moment to bind its socket so the first message isn't lost.
        for _ in 0..<20 where !FileManager.default.fileExists(atPath: socketPath) || !isRunning() { usleep(50_000) }
        usleep(150_000)
    }

    static func unixAddr(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { p in
            p.withMemoryRebound(to: CChar.self, capacity: 104) { strncpy($0, path, 103) }
        }
        return addr
    }
}

// MARK: - server (`sightd overlay`)

final class OverlayServer: NSObject {
    private var views: [(display: CGRect, scale: CGFloat, root: CALayer, window: NSWindow)] = []
    private var statusLayer: CALayer?
    private var statusHide: DispatchWorkItem?
    private var annotationLayers: [CALayer] = []
    private var annotationHide: DispatchWorkItem?
    private var countdownTimer: Timer?
    private var countdownActive = false
    private var lastMessage = Date()
    private var lastEsc = Date.distantPast
    private var lockFD: Int32 = -1
    private var tap: CFMachPort?

    static let pink = NSColor(red: 1.0, green: 0.23, blue: 0.55, alpha: 1)
    static let amber = NSColor(red: 1.0, green: 0.72, blue: 0.2, alpha: 1)
    static let green = NSColor(red: 0.2, green: 0.84, blue: 0.55, alpha: 1)

    func run() -> Never {
        lockFD = open(Overlay.lockPath, O_RDWR | O_CREAT, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { exit(0) }   // another overlay is running
        unlink(Overlay.socketPath)
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        var addr = Overlay.unixAddr(Overlay.socketPath)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { exit(1) }
        chmod(Overlay.socketPath, 0o600)

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        buildWindows()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.buildWindows()
        }
        startInputWatch()

        Thread.detachNewThread { [weak self] in
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                guard n > 0, let msg = (try? JSONSerialization.jsonObject(with: Data(buf[0..<n]))) as? [String: Any] else { continue }
                DispatchQueue.main.async { self?.handle(msg) }
            }
        }
        // Exit after 3 idle minutes; live agents send "alive" every minute.
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastMessage) > 180 { unlink(Overlay.socketPath); exit(0) }
        }
        app.run()
        exit(0)
    }

    // MARK: windows

    private func buildWindows() {
        views.forEach { $0.window.orderOut(nil) }
        views = []
        for screen in NSScreen.screens {
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.ignoresMouseEvents = true
            w.level = .screenSaver
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            // Keep it out of screenshots: Sight must not read its own overlay. (SIGHT_OVERLAY_CAPTURE=1 for testing.)
            w.sharingType = ProcessInfo.processInfo.environment["SIGHT_OVERLAY_CAPTURE"] == "1" ? .readOnly : .none
            w.isReleasedWhenClosed = false
            // A flipped, layer-backed view: AppKit flips its layer, so sublayers use a top-left
            // origin like the global points we receive.
            let v = FlippedView(frame: NSRect(origin: .zero, size: screen.frame.size))
            v.wantsLayer = true
            let root = v.layer!
            w.contentView = v
            w.setFrame(screen.frame, display: false)
            w.orderFrontRegardless()
            views.append((CGDisplayBounds(id), screen.backingScaleFactor, root, w))
        }
    }

    /// The screen containing a global point (top-left origin), and the point in its local space.
    private func locate(_ x: Double, _ y: Double) -> (root: CALayer, scale: CGFloat, local: CGPoint, display: CGRect)? {
        let p = CGPoint(x: x, y: y)
        guard let v = views.first(where: { $0.display.contains(p) }) ?? views.first else { return nil }
        return (v.root, v.scale, CGPoint(x: p.x - v.display.minX, y: p.y - v.display.minY), v.display)
    }

    /// Screen the pointer is on (for the status pill).
    private func pointerScreen() -> (root: CALayer, scale: CGFloat, display: CGRect)? {
        let p = CGEvent(source: nil)?.location ?? .zero
        guard let v = views.first(where: { $0.display.contains(p) }) ?? views.first else { return nil }
        return (v.root, v.scale, v.display)
    }

    // MARK: messages

    private func handle(_ m: [String: Any]) {
        lastMessage = Date()
        func d(_ k: String) -> Double? { (m[k] as? Double) ?? (m[k] as? Int).map(Double.init) }
        switch m["t"] as? String {
        case "point":
            if let x = d("x"), let y = d("y") { ring(x, y, label: m["label"] as? String ?? "") }
        case "status":
            let text = m["text"] as? String ?? ""
            if text.isEmpty { hideStatusPill() } else {
                showStatus(text, style: m["style"] as? String ?? "work", seconds: d("seconds") ?? 0)
            }
        case "annotate":
            annotate(m["shapes"] as? [[String: Any]] ?? [], seconds: d("seconds") ?? 20)
        case "clear":
            clearAnnotations()
        case "countdown":
            countdown(m["text"] as? String ?? "", seconds: Int(d("seconds") ?? 3))
        default: break   // "alive"
        }
    }

    // MARK: drawing

    private func textLayer(_ s: String, size: CGFloat, weight: NSFont.Weight = .medium, color: NSColor = .white, scale: CGFloat) -> (CATextLayer, CGSize) {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let attr = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
        let sz = attr.size()
        let t = CATextLayer()
        t.string = attr
        t.contentsScale = scale
        t.frame = CGRect(x: 0, y: 0, width: ceil(sz.width) + 1, height: ceil(sz.height))
        return (t, CGSize(width: ceil(sz.width) + 1, height: ceil(sz.height)))
    }

    private func pill(_ s: String, size: CGFloat = 13, dot: NSColor?, scale: CGFloat) -> CALayer {
        let (t, sz) = textLayer(s, size: size, scale: scale)
        let padX: CGFloat = 12, padY: CGFloat = 7, dotW: CGFloat = dot == nil ? 0 : 16
        let p = CALayer()
        p.bounds = CGRect(x: 0, y: 0, width: sz.width + padX * 2 + dotW, height: sz.height + padY * 2)
        p.backgroundColor = NSColor(white: 0.08, alpha: 0.86).cgColor
        p.cornerRadius = p.bounds.height / 2
        p.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
        p.borderWidth = 1
        if let dot {
            let c = CALayer()
            c.frame = CGRect(x: padX, y: (p.bounds.height - 8) / 2, width: 8, height: 8)
            c.cornerRadius = 4
            c.backgroundColor = dot.cgColor
            p.addSublayer(c)
        }
        t.frame.origin = CGPoint(x: padX + dotW, y: padY)
        p.addSublayer(t)
        return p
    }

    /// A ring that lands on the target, then fades: "I'm about to act here".
    private func ring(_ x: Double, _ y: Double, label: String) {
        guard let s = locate(x, y) else { return }
        let r: CGFloat = 20
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
        ring.position = s.local
        ring.strokeColor = Self.pink.cgColor
        ring.fillColor = Self.pink.withAlphaComponent(0.14).cgColor
        ring.lineWidth = 3
        let group = CALayer()
        group.addSublayer(ring)
        if !label.isEmpty {
            let p = pill(String(label.prefix(40)), size: 12, dot: nil, scale: s.scale)
            p.position = CGPoint(x: s.local.x, y: s.local.y + r + 8 + p.bounds.height / 2)
            group.addSublayer(p)
        }
        s.root.addSublayer(group)
        let land = CABasicAnimation(keyPath: "transform.scale")
        land.fromValue = 2.4; land.toValue = 1; land.duration = 0.22
        land.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(land, forKey: "land")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.35)
            CATransaction.setCompletionBlock { group.removeFromSuperlayer() }
            group.opacity = 0
            CATransaction.commit()
        }
    }

    private func showStatus(_ text: String, style: String, seconds: Double) {
        statusHide?.cancel()
        statusLayer?.removeFromSuperlayer()
        guard let s = pointerScreen() else { return }
        let color = style == "paused" || style == "risky" ? Self.amber : style == "done" ? Self.green : Self.pink
        let hint = style == "done" ? "" : "   ·   Esc Esc to stop"
        let p = pill(String(text.prefix(90)) + hint, size: 13, dot: color, scale: s.scale)
        p.position = CGPoint(x: s.display.width / 2, y: s.display.height - 70)
        s.root.addSublayer(p)
        statusLayer = p
        if style == "work" {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1; pulse.toValue = 0.35; pulse.duration = 0.7
            pulse.autoreverses = true; pulse.repeatCount = .infinity
            p.sublayers?.first?.add(pulse, forKey: "pulse")
        }
        if seconds > 0 {
            let w = DispatchWorkItem { [weak self] in self?.hideStatusPill() }
            statusHide = w
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
        }
    }

    private func hideStatusPill() {
        statusHide?.cancel()
        guard let l = statusLayer else { return }
        statusLayer = nil
        CATransaction.begin()
        CATransaction.setCompletionBlock { l.removeFromSuperlayer() }
        l.opacity = 0
        CATransaction.commit()
    }

    private func countdown(_ text: String, seconds: Int) {
        countdownTimer?.invalidate()
        countdownActive = true
        var left = max(1, seconds)
        showStatus("\(text) in \(left)…  Esc to cancel", style: "risky", seconds: 0)
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { return }
            left -= 1
            if left <= 0 {
                t.invalidate(); self.countdownActive = false
                self.showStatus(text, style: "work", seconds: 0)
            } else {
                self.showStatus("\(text) in \(left)…  Esc to cancel", style: "risky", seconds: 0)
            }
        }
    }

    /// shapes: [{kind: circle|box|arrow|label, x, y, w?, h?, r?, from_x?, from_y?, text?}]
    private func annotate(_ shapes: [[String: Any]], seconds: Double) {
        clearAnnotations()
        for sh in shapes {
            func d(_ k: String) -> Double? { (sh[k] as? Double) ?? (sh[k] as? Int).map(Double.init) }
            guard let x = d("x"), let y = d("y"), let s = locate(x, y) else { continue }
            let kind = sh["kind"] as? String ?? "circle"
            let text = sh["text"] as? String ?? ""
            let layer = CALayer()
            var labelAnchor = s.local
            switch kind {
            case "box":
                let w = d("w") ?? 80, h = d("h") ?? 30
                let b = CAShapeLayer()
                b.path = CGPath(roundedRect: CGRect(x: s.local.x - w / 2 - 4, y: s.local.y - h / 2 - 4, width: w + 8, height: h + 8),
                                cornerWidth: 8, cornerHeight: 8, transform: nil)
                b.strokeColor = Self.pink.cgColor; b.fillColor = NSColor.clear.cgColor; b.lineWidth = 4
                layer.addSublayer(b)
                labelAnchor.y += h / 2 + 4
            case "arrow":
                let fx = d("from_x").map { $0 - s.display.minX } ?? Double(s.local.x) - 120
                let fy = d("from_y").map { $0 - s.display.minY } ?? Double(s.local.y) + 90
                let a = CAShapeLayer()
                let path = CGMutablePath()
                let from = CGPoint(x: fx, y: fy), to = s.local
                path.move(to: from); path.addLine(to: to)
                let ang = atan2(to.y - from.y, to.x - from.x)
                for side in [-1.0, 1.0] {
                    path.move(to: to)
                    path.addLine(to: CGPoint(x: to.x - 18 * cos(ang + side * 0.45), y: to.y - 18 * sin(ang + side * 0.45)))
                }
                a.path = path; a.strokeColor = Self.pink.cgColor; a.lineWidth = 4; a.lineCap = .round; a.fillColor = nil
                layer.addSublayer(a)
                labelAnchor = from
            case "label":
                break
            default:   // circle
                let r = d("r") ?? 26
                let c = CAShapeLayer()
                c.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
                c.position = s.local
                c.strokeColor = Self.pink.cgColor; c.fillColor = Self.pink.withAlphaComponent(0.10).cgColor; c.lineWidth = 4
                let pulse = CABasicAnimation(keyPath: "transform.scale")
                pulse.fromValue = 1; pulse.toValue = 1.12; pulse.duration = 0.6
                pulse.autoreverses = true; pulse.repeatCount = .infinity
                c.add(pulse, forKey: "pulse")
                layer.addSublayer(c)
                labelAnchor.y += r
            }
            if !text.isEmpty {
                let p = pill(String(text.prefix(120)), size: 14, dot: Self.pink, scale: s.scale)
                let half = p.bounds.width / 2
                let cx = min(max(labelAnchor.x, half + 8), s.display.width - half - 8)
                p.position = CGPoint(x: cx, y: labelAnchor.y + 14 + p.bounds.height / 2)
                layer.addSublayer(p)
            }
            s.root.addSublayer(layer)
            annotationLayers.append(layer)
        }
        let w = DispatchWorkItem { [weak self] in self?.clearAnnotations() }
        annotationHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + max(2, min(seconds, 600)), execute: w)
    }

    private func clearAnnotations() {
        annotationHide?.cancel()
        annotationLayers.forEach { $0.removeFromSuperlayer() }
        annotationLayers = []
    }

    // MARK: input watch

    /// Sees every input event; Sight's own carry Signals.marker. Everything else is the user.
    private func startInputWatch() {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel, .keyDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: mask, callback: { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let s = Unmanaged<OverlayServer>.fromOpaque(info).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = s.tap { CGEvent.tapEnable(tap: t, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            if event.getIntegerValueField(.eventSourceUserData) == Signals.marker { return Unmanaged.passUnretained(event) }
            Signals.markHuman()
            if type == .keyDown, event.getIntegerValueField(.keyboardEventKeycode) == 53 {   // Esc
                DispatchQueue.main.async { s.escape() }
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: me)
        guard let tap else {
            FileHandle.standardError.write(Data("overlay: no event tap (Accessibility permission?); Esc-Esc and pause-on-input are off\n".utf8))
            return
        }
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func escape() {
        let now = Date()
        // One Esc cancels a countdown; otherwise two within 0.8 s stop the agent.
        guard countdownActive || now.timeIntervalSince(lastEsc) < 0.8 else { lastEsc = now; return }
        lastEsc = .distantPast
        countdownTimer?.invalidate(); countdownActive = false
        Signals.requestStop()
        clearAnnotations()
        if statusLayer != nil { showStatus("Stopped", style: "paused", seconds: 2) }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
