import AppKit
import Foundation

/// Incremental scanner over a tool call's input JSON as Claude streams it (`input_json_delta`).
/// Reports each complete element of the top-level "steps" array the moment its closing brace
/// arrives, and the whole input once the top-level object closes.
struct StepScanner {
    /// Bytes so far (JSON structure is ASCII, so scanning UTF-8 bytes is safe).
    private(set) var bytes: [UInt8] = []
    private var depth = 0
    private var inString = false
    private var escape = false
    private var stringStart = 0
    private var lastDepth1String = ""
    private var arrayKey = ""          // key of the depth-2 array we're inside
    private var elementStart = -1
    private(set) var complete = false
    var text: String { String(decoding: bytes, as: UTF8.self) }

    /// Feeds a chunk; returns the raw JSON text of each "steps" element completed by it.
    mutating func feed(_ chunk: String) -> [String] {
        var done: [String] = []
        var i = bytes.count
        bytes += Array(chunk.utf8)
        while i < bytes.count {
            let c = bytes[i]
            if inString {
                if escape { escape = false }
                else if c == 0x5C { escape = true }                 // backslash
                else if c == 0x22 {                                  // closing quote
                    inString = false
                    if depth == 1 { lastDepth1String = String(decoding: bytes[(stringStart + 1)..<i], as: UTF8.self) }
                }
            } else {
                switch c {
                case 0x22: inString = true; stringStart = i
                case 0x7B, 0x5B:                                     // { [
                    depth += 1
                    if depth == 2, c == 0x5B { arrayKey = lastDepth1String }
                    if depth == 3, c == 0x7B, arrayKey == "steps" { elementStart = i }
                case 0x7D, 0x5D:                                     // } ]
                    if depth == 3, c == 0x7D, arrayKey == "steps", elementStart >= 0 {
                        done.append(String(decoding: bytes[elementStart...i], as: UTF8.self)); elementStart = -1
                    }
                    if depth == 2 { arrayKey = "" }
                    depth -= 1
                    if depth == 0 { complete = true }
                default: break
                }
            }
            i += 1
        }
        return done
    }
}

/// Early execution ("the first click runs while the plan is still coming").
/// Claude Code calls an MCP tool only once Claude has finished writing the whole tool call; a
/// `steps` batch takes ~0.5–0.9 s to stream, and its first step is complete after ~0.3 s. The agent
/// session (StreamWatch) sees each step the moment its JSON closes and sends it over a Unix datagram
/// socket to its own MCP server (EarlyRunner), which starts running it through the same code as
/// `steps` (MCP.runStep: stop checks, beforeAction, risk countdown, expect checks). When the real
/// tools/call arrives, it is matched by tool_use id and exact step equality, and continues from
/// where the early run got to; no step runs twice. SIGHT_EARLY=0 turns it off.
enum Early {
    static var enabled: Bool { ProcessInfo.processInfo.environment["SIGHT_EARLY"] != "0" }
    nonisolated(unsafe) private static var counter = 0
    /// A fresh socket path per agent session.
    static func newSocketPath() -> String {
        counter += 1
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/sight")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("early-\(getpid())-\(counter).sock").path
    }

    static func address(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        return addr
    }
}

/// Follows `stream_event`s from `claude --include-partial-messages` (Session.handle feeds it).
/// Logs timings (SIGHT_TIMING) and, unless SIGHT_EARLY=0, sends each complete step of a `steps`
/// call to the MCP server for early execution.
final class StreamWatch: @unchecked Sendable {
    private struct Block { var id: String; var name: String; var scan = StepScanner(); var steps = 0; var early: Bool }
    private var blocks: [Int: Block] = [:]
    private var toolsInMessage = 0
    private let lock = NSLock()
    /// Where the MCP server listens for early steps; nil when early execution is off.
    let earlySocket: String? = Early.enabled ? Early.newSocketPath() : nil
    private var fd: Int32 = -1

    init() {
        // Esc-Esc: the MCP server sees the stop itself (Signals); this just stops sending more steps.
        Signals.onStop { [weak self] in self?.cancel() }
    }

    deinit { if fd >= 0 { close(fd) } }

    /// The request was cancelled: stop the early run (steps already running finish their own stop checks).
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        for k in blocks.keys { blocks[k]?.early = false }
        _ = send(["t": "abort"])
    }

    /// Sends one datagram; false if it could not be delivered (then nothing more is sent for that call).
    private func send(_ o: [String: Any]) -> Bool {
        guard let path = earlySocket, let d = try? JSONSerialization.data(withJSONObject: o), var addr = Early.address(path) else { return false }
        if fd < 0 {
            fd = socket(AF_UNIX, SOCK_DGRAM, 0)
            var size: Int32 = 65536
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        guard fd >= 0 else { return false }
        let n = d.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            } }
        }
        return n == d.count
    }

    func handle(_ ev: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        let type = ev["type"] as? String ?? ""
        let index = ev["index"] as? Int ?? -1
        switch type {
        case "message_start":
            blocks = [:]; toolsInMessage = 0
            Timing.log("message_start")
        case "content_block_start":
            let cb = ev["content_block"] as? [String: Any] ?? [:]
            let kind = cb["type"] as? String ?? ""
            if kind == "tool_use" {
                let id = cb["id"] as? String ?? "", name = cb["name"] as? String ?? ""
                // Only the first tool call of a message: a later one must wait for the calls before it.
                let early = earlySocket != nil && name == "mcp__sight__steps" && toolsInMessage == 0
                blocks[index] = Block(id: id, name: name, early: early)
                toolsInMessage += 1
                Timing.log("tool_start", ["id": id, "name": name])
            } else {
                Timing.log("block_start", ["kind": kind])
            }
        case "content_block_delta":
            let delta = ev["delta"] as? [String: Any] ?? [:]
            guard delta["type"] as? String == "input_json_delta", var b = blocks[index] else { return }
            let part = delta["partial_json"] as? String ?? ""
            let done = b.scan.feed(part)
            Timing.log("delta", ["id": b.id, "len": part.count])
            for raw in done {
                Timing.log("step_written", ["id": b.id, "k": b.steps, "json": raw])
                if b.early, !send(["t": "step", "id": b.id, "k": b.steps, "raw": raw]) {
                    b.early = false
                    Timing.log("early_send_failed", ["id": b.id, "k": b.steps])
                }
                b.steps += 1
            }
            if b.scan.complete { Timing.log("input_written", ["id": b.id, "name": b.name, "steps": b.steps]) }
            blocks[index] = b
        case "content_block_stop":
            if let b = blocks[index] {
                Timing.log("tool_stop", ["id": b.id])
                if b.early { _ = send(["t": "end", "id": b.id, "n": b.steps]) }
            } else { Timing.log("block_stop") }
        case "message_stop":
            Timing.log("message_stop")
        default: break
        }
    }
}

/// MCP-server side of early execution: receives steps, runs them in order while Claude is still
/// writing the call, and hands what it did to the real tools/call.
final class EarlyRunner: @unchecked Sendable {
    final class Run: @unchecked Sendable {
        let id: String
        var steps: [[String: Any]] = []
        var next = 0                      // steps finished
        var out: [String] = []            // their result lines, as `steps` prints them
        var final: Operator.Result?       // the batch stopped during the early run (error, expect, Esc)
        var halted = false                // start no more early steps
        var ended = false                 // Claude finished writing the call
        var lastHeard = Date()
        var startMs: UInt64 = 0
        var task: Task<Void, Never>?
        var after: Task<Void, Never>?     // an abandoned earlier run still finishing a step
        init(id: String) { self.id = id }
    }

    private let op: Operator
    private let path: String
    private let fd: Int32
    private let lock = NSLock()
    private var run: Run?
    private var inCall = false

    private init(op: Operator, path: String, fd: Int32) { self.op = op; self.path = path; self.fd = fd }

    /// Listens on SIGHT_EARLY_SOCK (set by the agent session); nil when not under an agent or off.
    static func start(op: Operator) -> EarlyRunner? {
        guard Early.enabled, let path = ProcessInfo.processInfo.environment["SIGHT_EARLY_SOCK"], !path.isEmpty,
              var addr = Early.address(path) else { return nil }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        } }
        guard ok else { Darwin.close(fd); return nil }
        chmod(path, 0o600)
        var size: Int32 = 262_144
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        let r = EarlyRunner(op: op, path: path, fd: fd)
        Thread.detachNewThread { r.listen() }
        return r
    }

    func close() { unlink(path) }

    private func listen() {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n < 0 { if errno == EINTR { continue }; return }
            guard let o = (try? JSONSerialization.jsonObject(with: Data(buf[0..<n]))) as? [String: Any] else { continue }
            receive(o)
        }
    }

    private func receive(_ m: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        let id = m["id"] as? String ?? ""
        switch m["t"] as? String {
        case "abort":
            run?.halted = true
            Timing.log("early_abort")
        case "end":
            if let r = run, r.id == id { r.ended = true; r.lastHeard = Date() }
        case "step":
            let k = m["k"] as? Int ?? -1
            if k == 0, run?.id != id {
                let old = run
                old?.halted = true
                run = Run(id: id)
                run?.after = old?.task
            }
            guard let r = run, r.id == id, !r.halted else { return }
            guard k == r.steps.count, k < MCP.maxSteps,
                  let raw = m["raw"] as? String,
                  let step = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else {
                r.halted = true; return
            }
            r.steps.append(step); r.lastHeard = Date()
            Timing.log("early_recv", ["id": id, "k": k])
            if r.task == nil, !inCall { r.task = Task.detached { [self] in await execute(r) } }
        default: break
        }
    }

    /// Why a step must not start early (it then runs normally once the call arrives), or nil.
    /// Risky steps never run early: anything with risky_reason, anything in a messaging app or an
    /// auth prompt, clicks whose label Risk flags, keys Risk flags, drags.
    private func notEarly(_ step: [String: Any]) -> String? {
        let tool = step["tool"] as? String ?? ""
        guard ["click", "type", "key", "scroll", "open", "wait_for", "observe", "hover"].contains(tool) else { return "tool \(tool)" }
        if let r = step["risky_reason"] as? String, !r.isEmpty { return "risky_reason" }
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        if Risk.messagingApps.contains(where: { app.localizedCaseInsensitiveContains($0) }) { return "messaging app \(app)" }
        if Operator.authApps.contains(app) { return "auth prompt" }
        switch tool {
        case "click", "hover":
            let id = (step["id"] as? Int) ?? (step["id"] as? Double).map(Int.init) ?? (step["id"] as? String).flatMap(Int.init)
            let label = id.flatMap { op.label(forID: $0) } ?? (step["query"] as? String) ?? ""
            if Risk.forClick(label: label, role: nil) != nil { return "risky click '\(label.prefix(40))'" }
        case "key":
            if Risk.forKey(step["combo"] as? String ?? "", app: app) != nil { return "risky key" }
        case "type":
            if let id = (step["id"] as? Int), Risk.forClick(label: op.label(forID: id) ?? "", role: nil) != nil { return "risky field" }
        default: break
        }
        return nil
    }

    private func execute(_ r: Run) async {
        await r.after?.value
        while true {
            lock.lock()
            if r.halted || inCall { r.halted = true; lock.unlock(); return }
            if r.next < r.steps.count {
                let k = r.next, step = r.steps[k]
                if let why = notEarly(step) {
                    r.halted = true; lock.unlock()
                    Timing.log("early_skip", ["k": k, "why": why])
                    return
                }
                if k == 0 { r.startMs = Signals.nowMs() }
                if k == 0 { TaskState.refresh() }   // this turn's mode (dry-run/guide/private) before anything acts
                var out = r.out
                lock.unlock()
                op.callStartMs = r.startMs
                Timing.log("early_step", ["id": r.id, "k": k])
                var final: Operator.Result?
                do { final = try await MCP.runStep(k, step, op, &out) }
                catch { final = .init(text: "error: \(error)", isError: true) }
                lock.lock()
                r.out = out; r.next = k + 1
                if let final { r.final = final; r.halted = true }
                lock.unlock()
                continue
            }
            // Waiting for the next step. If the stream went quiet (interrupted), give up.
            if r.ended || Date().timeIntervalSince(r.lastHeard) > 10 { lock.unlock(); return }
            lock.unlock()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Called first for every tools/call: stops early execution and waits for a step in progress.
    /// Returns the early run if this call is the `steps` call it belongs to.
    func claim(useId: String?, name: String) async -> Run? {
        lock.lock()
        inCall = true
        guard let r = run else { lock.unlock(); return nil }
        r.halted = true
        run = nil
        let task = r.task
        lock.unlock()
        await task?.value
        // Same call: same tool_use id (or no id given, then step equality decides in resume).
        guard name == "steps", useId == nil || useId == r.id else {
            if r.next > 0 { Timing.log("early_orphaned", ["id": r.id, "ran": r.next]) }
            return nil
        }
        return r
    }

    func callEnded() { lock.lock(); inCall = false; lock.unlock() }

    /// Finishes a batch that began early: checks the steps that already ran are exactly the ones in
    /// the call, then runs the rest. nil if nothing ran early (the normal path runs it all).
    func resume(_ r: Run, args: [String: Any]) async throws -> Operator.Result? {
        guard r.next > 0 || r.final != nil else { return nil }
        op.callStartMs = r.startMs   // an Esc during the early run still counts
        let list = args["steps"] as? [[String: Any]] ?? []
        let same = r.next <= list.count && (0..<r.next).allSatisfy { NSDictionary(dictionary: list[$0]).isEqual(to: r.steps[$0]) }
        Timing.log("early_resume", ["id": r.id, "ran": r.next, "same": same, "stopped": r.final != nil])
        guard same else {
            var out = r.out
            out.append("These \(r.next) step(s) ran early but differ from this call; nothing else was run. Observe and continue.")
            out.append("\n" + ((try? await op.observe(filter: nil))?.text ?? ""))
            return .init(text: out.joined(separator: "\n"), isError: true)
        }
        if let f = r.final { return f }
        return try await MCP.runSteps(list, from: r.next, out: r.out, args, op)
    }
}
