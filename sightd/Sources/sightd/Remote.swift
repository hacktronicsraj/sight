import AppKit
import CoreMedia
import Foundation
import ImageIO
import Network
import ScreenCaptureKit
import UniformTypeIdentifiers

/// `sightd remote`: the Mac's screen live on the phone, with touch and voice control.
///
/// One WebSocket on 127.0.0.1:7880 (a Cloudflare tunnel exposes it). The client must send
/// the header `x-sight-token` matching ~/.config/sight/remote-token.
///   server → client: binary JPEG frames of the main display; text JSON
///     {"t":"hello","w":pts,"h":pts}  {"t":"agent","event":…,"text":…}  {"t":"error","text":…}
///   client → server: text JSON, coordinates normalised 0…1 over the display
///     {"t":"tap","x","y","button"?,"count"?}  {"t":"scroll","x","y","dx","dy"}
///     {"t":"drag","x0","y0","x1","y1"}  {"t":"text","text"}  {"t":"key","combo"}
///     {"t":"task","text"} (steers a running task)  {"t":"cancel"}  {"t":"reset"}  {"t":"quality","fps","width"}
final class Remote: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let port: UInt16 = UInt16(ProcessInfo.processInfo.environment["SIGHT_REMOTE_PORT"] ?? "") ?? 7880
    static let tokenURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/sight/remote-token")

    private let queue = DispatchQueue(label: "sight.remote")
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var stream: SCStream?
    private var displayBounds = CGRect.zero
    private var fps = 8.0
    private var maxWidth = 1024
    private var agent: Process?
    private var agentIn: FileHandle?
    private let token: String
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    final class Client {
        let conn: NWConnection
        var busy = false   // a frame is still being sent: drop newer ones rather than queue
        init(_ c: NWConnection) { conn = c }
    }

    override init() {
        token = Remote.loadOrCreateToken()
        super.init()
    }

    static func loadOrCreateToken() -> String {
        if let t = try? String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), t.count >= 32 {
            return t
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let t = bytes.map { String(format: "%02x", $0) }.joined()
        try? FileManager.default.createDirectory(at: tokenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? t.write(to: tokenURL, atomically: true, encoding: .utf8)
        chmod(tokenURL.path, 0o600)
        return t
    }

    // MARK: server

    func start() throws {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 1 << 20
        let expected = token
        ws.setClientRequestHandler(queue) { _, headers in
            let given = headers.first { $0.name.lowercased() == "x-sight-token" }?.value ?? ""
            let ok = Remote.constantTimeEqual(given, expected)
            if !ok { log("remote: rejected a connection with a bad token") }
            return NWProtocolWebSocket.Response(status: ok ? .accept : .reject, subprotocol: nil, additionalHeaders: nil)
        }
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { s in
            if case .failed(let e) = s { FileHandle.standardError.write(Data("remote: listener failed: \(e)\n".utf8)); exit(1) }
        }
        l.start(queue: queue)
        listener = l
        FileHandle.standardError.write(Data("sight remote on 127.0.0.1:\(Self.port)\n".utf8))
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count, !x.isEmpty else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func accept(_ c: NWConnection) {
        let client = Client(c)
        let id = ObjectIdentifier(client)
        c.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready:
                self.clients[id] = client
                log("remote: client connected (\(self.clients.count))")
                Task { await self.ensureStream() }
                self.receive(client)
            case .failed, .cancelled:
                self.clients[id] = nil
                log("remote: client gone (\(self.clients.count))")
                if self.clients.isEmpty { self.stopStream() }
            default: break
            }
        }
        c.start(queue: queue)
    }

    private func receive(_ client: Client) {
        client.conn.receiveMessage { [weak self] data, ctx, _, err in
            guard let self else { return }
            if err != nil { client.conn.cancel(); return }
            if let data, let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
               meta.opcode == .text,
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                self.handle(obj, from: client)
            }
            self.receive(client)
        }
    }

    private func send(_ client: Client, json: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: json) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "t", metadata: [meta])
        client.conn.send(content: d, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func broadcast(_ json: [String: Any]) { for c in clients.values { send(c, json: json) } }

    // MARK: input

    private func point(_ o: [String: Any], _ kx: String = "x", _ ky: String = "y") -> (Double, Double)? {
        guard let x = num(o[kx]), let y = num(o[ky]) else { return nil }
        let b = displayBounds
        return (b.minX + min(max(x, 0), 1) * b.width, b.minY + min(max(y, 0), 1) * b.height)
    }

    private func num(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) ?? (v as? NSNumber)?.doubleValue }

    private func handle(_ o: [String: Any], from client: Client) {
        let kind = o["t"] as? String ?? ""
        // Touch input from the phone is the user taking over: a running agent pauses for it.
        if ["tap", "move", "scroll", "drag", "text", "key"].contains(kind) { Signals.markHuman() }
        switch kind {
        case "tap":
            if let p = point(o) {
                Actions.click(x: p.0, y: p.1, button: (o["button"] as? String) ?? "left", count: Int(num(o["count"]) ?? 1))
            }
        case "move":
            if let p = point(o) { Actions.move(x: p.0, y: p.1) }
        case "scroll":
            if let p = point(o) {
                // Phone drags are in display fractions; one "line" ≈ 1/40 of the screen.
                Actions.scroll(x: p.0, y: p.1, dx: Int((num(o["dx"]) ?? 0) * 40), dy: Int((num(o["dy"]) ?? 0) * 40))
            }
        case "drag":
            if let a = point(o, "x0", "y0"), let b = point(o, "x1", "y1") {
                DispatchQueue.global().async { Actions.drag(from: a, to: b, seconds: 0.4) }
            }
        case "text":
            if let t = o["text"] as? String, !t.isEmpty { DispatchQueue.global().async { Actions.type(t) } }
        case "key":
            if let k = o["combo"] as? String { do { try Actions.key(k) } catch { send(client, json: ["t": "error", "text": "\(error)"]) } }
        case "task":
            if let t = o["text"] as? String { runAgent(t, extra: o) }
        case "cancel":
            writeAgent(["t": "cancel"])
        case "reset":
            writeAgent(["t": "reset"])
        case "quality":
            if let f = num(o["fps"]) { fps = max(1, min(f, 20)) }
            if let w = num(o["width"]) { maxWidth = Int(max(480, min(w, 2560))) }
            Task { self.stopStream(); await self.ensureStream() }
        default: break
        }
    }

    // MARK: agent

    /// One persistent agent session shared by all phone clients: follow-ups remember earlier
    /// requests, a task sent while one runs steers it, cancel interrupts without losing the session.
    private func runAgent(_ task: String, extra: [String: Any] = [:]) {
        if agent?.isRunning != true { startAgent() }
        var msg: [String: Any] = ["t": "task", "text": task]
        for k in ["voice", "mode", "private_app"] { if let v = extra[k] { msg[k] = v } }   // optional task fields
        writeAgent(msg)
    }

    private func writeAgent(_ obj: [String: Any]) {
        guard agent?.isRunning == true, var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(0x0A)
        try? agentIn?.write(contentsOf: d)
    }

    private func startAgent() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Agent.selfPath())
        p.arguments = ["agent", "--session", "--json"]
        let inp = Pipe()
        p.standardInput = inp
        p.standardError = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        var buf = Data()
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard !chunk.isEmpty else { h.readabilityHandler = nil; return }
            self?.queue.async {
                buf.append(chunk)
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = buf[buf.startIndex..<nl]; buf.removeSubrange(buf.startIndex...nl)
                    if let ev = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                       let e = ev["event"] as? String, e != "ready" {
                        self?.broadcast(["t": "agent", "event": e, "text": ev["text"] ?? ""])
                    }
                }
            }
        }
        do { try p.run(); agent = p; agentIn = inp.fileHandleForWriting } catch {
            broadcast(["t": "agent", "event": "error", "text": "Couldn't start the agent: \(error.localizedDescription)"])
        }
    }

    // MARK: screen stream

    private func ensureStream() async {
        guard stream == nil, !clients.isEmpty else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { return }
            displayBounds = CGDisplayBounds(display.displayID)
            let w = min(maxWidth, Int(displayBounds.width * 2))
            let h = Int(Double(w) * displayBounds.height / displayBounds.width)
            let cfg = SCStreamConfiguration()
            cfg.width = w; cfg.height = h
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            cfg.showsCursor = true
            cfg.queueDepth = 3
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            queue.async {
                self.stream = s
                self.broadcast(["t": "hello", "w": self.displayBounds.width, "h": self.displayBounds.height])
            }
        } catch {
            queue.async { self.broadcast(["t": "error", "text": "screen capture failed: \(error.localizedDescription)"]) }
        }
    }

    private func stopStream() {
        guard let s = stream else { return }
        stream = nil
        Task { try? await s.stopCapture() }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        queue.async { self.stream = nil; Task { await self.ensureStream() } }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !clients.isEmpty,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let px = CMSampleBufferGetImageBuffer(sb) else { return }
        let ready = clients.values.filter { !$0.busy }
        guard !ready.isEmpty else { return }
        let ci = CIImage(cvPixelBuffer: px)
        guard let cg = ciContext.createCGImage(ci, from: ci.extent), let jpeg = Self.jpeg(cg, quality: 0.45) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "f", metadata: [meta])
        for c in ready {
            c.busy = true
            c.conn.send(content: jpeg, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.queue.async { c.busy = false }
            })
        }
    }

    static func jpeg(_ img: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
