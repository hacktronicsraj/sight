import AppKit
import Foundation

// sightd — local visual context service.
//
//   sightd serve [port]               HTTP on 127.0.0.1 (default 7878)
//   sightd mcp                        MCP server over stdio
//   sightd context [--file img]       print structured context JSON
//   sightd locate "<query>" [--file img] [--no-ax] [--no-apple]
//   sightd ask "<question>" [--file img] [--no-apple]
//   sightd eval-capture <dir> [count] / sightd eval <dir> [--quick]
//   sightd status                     permissions + model availability
//   sightd ax | ocr <image>           raw probes

setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
func flag(_ f: String) -> Bool {
    if let i = args.firstIndex(of: f) { args.remove(at: i); return true }
    return false
}
func option(_ f: String) -> String? {
    guard let i = args.firstIndex(of: f), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func emit<T: Encodable>(_ v: T) { print(String(decoding: try! encode(v, pretty: true), as: UTF8.self)) }
func fail(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }

let pipeline = Pipeline()
let file = option("--file")
let jsonOut = flag("--json")
let modelOpt = option("--model")
let noAX = flag("--no-ax"), noApple = flag("--no-apple"), quick = flag("--quick"), full = flag("--full")
let cmd = args.first ?? "help"

do {
    switch cmd {
    case "serve":
        let port = UInt16(args.dropFirst().first ?? "7878") ?? 7878
        let server = Server(pipeline: pipeline, port: port)  // must stay alive for the process lifetime
        try server.start()
        FileHandle.standardError.write(Data("sightd listening on http://127.0.0.1:\(port)\n".utf8))
        // Warm-up: the first Vision OCR call per binary compiles its Neural Engine model
        // (can take ~30-50 s); pay that at startup instead of on the first request.
        Task.detached {
            let t0 = Date()
            _ = try? await pipeline.snapshot(useAX: false)
            FileHandle.standardError.write(Data("warm-up done in \(Int(Date().timeIntervalSince(t0)))s; apple model: \(pipeline.apple.status)\n".utf8))
        }
        while true { try await Task.sleep(nanoseconds: 1 << 40); _ = server }
    case "mcp":
        await MCP.run(pipeline: pipeline)
    case "context":
        var c = pipeline.context(try await pipeline.snapshot(file: file, useAX: !noAX))
        if !full { c.text = Array(c.text.prefix(40)); c.elements = Array(c.elements.prefix(40)) }
        emit(c)
    case "locate":
        guard args.count > 1 else { fail("usage: sightd locate \"<query>\"") }
        var c = try await pipeline.locate(args[1], in: try await pipeline.snapshot(file: file, useAX: !noAX),
                                          useAX: !noAX, useApple: !noApple)
        c.text = []; c.elements = []
        emit(c)
    case "ask":
        guard args.count > 1 else { fail("usage: sightd ask \"<question>\"") }
        var c = try await pipeline.ask(args[1], in: try await pipeline.snapshot(file: file), useApple: !noApple)
        c.text = []; c.elements = []
        emit(c)
    case "eval-capture":
        guard args.count > 1 else { fail("usage: sightd eval-capture <dir> [count]") }
        try await Eval.capture(dir: args[1], count: Int(args.dropFirst(2).first ?? "8") ?? 8, pipeline: pipeline)
    case "eval":
        guard args.count > 1 else { fail("usage: sightd eval <dir> [--quick]") }
        try await Eval.run(dir: args[1], quick: quick, pipeline: pipeline)
    case "remote":   // phone remote: live screen + touch + voice tasks over a token WebSocket
        let remote = Remote()
        try remote.start()
        if flag("--managed") {
            // Started by Dr Watson: exit once it's gone (we'd be reparented to launchd).
            let parent = getppid()
            Task.detached { while true { try? await Task.sleep(nanoseconds: 2_000_000_000); if getppid() != parent { exit(0) } } }
        }
        while true { try await Task.sleep(nanoseconds: 3_600_000_000_000); _ = remote }
    case "overlay":   // on-screen layer + Esc/pause input watch; started on demand
        OverlayServer().run()
    case "remote-token":
        print(Remote.loadOrCreateToken())
    case "agent":
        if flag("--session") { exit(try await Agent.serve(json: jsonOut, model: modelOpt)) }
        guard args.count > 1 else { fail("usage: sightd agent \"<task>\" [--json] [--model m] | sightd agent --session [--json]") }
        let code = try await Agent.run(task: args[1...].joined(separator: " "), json: jsonOut, model: modelOpt)
        exit(code)
    case "route-test":     // the model router (fast vs strong) against known requests; or: sightd route-test "request"
        if args.count > 1 {
            let c = Router.route(args[1...].joined(separator: " "))
            print("\(c.tier.rawValue) → \(Router.model(c.tier)) (\(c.reason))")
            exit(0)
        }
        exit(Router.selfTest())
    case "instant-test":   // the instant-command grammar against known phrases; or: sightd instant-test "phrase"
        if args.count > 1 {
            let phrase = args[1...].filter { $0 != "--run" }.joined(separator: " ")
            let t0 = Date()
            let c = Instant.parse(phrase)
            print("\(Instant.normalize(phrase)) → \(c?.name ?? "model") (\(String(format: "%.2f", Date().timeIntervalSince(t0) * 1000)) ms)")
            if let c, flag("--run") || args.contains("--run") {
                guard let p = Instant.prepare(c, privateApp: ProcessInfo.processInfo.environment["SIGHT_PRIVATE_APP"]) else { print("doesn't fit the front app → model"); exit(0) }
                let t1 = Date()
                print("\(await Instant.execute(p, since: Signals.nowMs())) in \(Int(Date().timeIntervalSince(t1) * 1000)) ms")
            }
            exit(0)
        }
        exit(Instant.selfTest())
    case "say":   // speak a reply the way the agent does: sightd say "text"
        guard args.count > 1 else { fail("usage: sightd say \"text\"") }
        guard let line = Speech.brief(args[1...].joined(separator: " ")) else { print("(nothing to say)"); exit(0) }
        print("saying: \(line)")
        Speech.say(line)
        await Speech.waitUntilDone(timeout: 20)
    case "do":   // single tool call for testing: sightd do <tool> '<json args>'
        guard args.count > 1 else { fail("usage: sightd do <tool> '{json}'") }
        let a = args.count > 2 ? ((try? JSONSerialization.jsonObject(with: Data(args[2].utf8))) as? [String: Any] ?? [:]) : [:]
        let r = try await MCP.call(args[1], a, Operator(pipeline: pipeline))
        print(r.text + (r.imagePNGBase64 != nil ? "\n(+ image, \(r.imagePNGBase64!.count / 1024) KB base64)" : ""))
    case "settle-probe":   // sightd settle-probe [app] [seconds]
        await SettleBench.probe(app: args.count > 1 ? args[1] : nil, seconds: Double(args.count > 2 ? args[2] : "10") ?? 10)
    case "settle-bench":   // sightd settle-bench <tasks.json> [runs]
        guard args.count > 1 else { fail("usage: sightd settle-bench <tasks.json> [runs]") }
        try await SettleBench.bench(file: args[1], runs: Int(args.count > 2 ? args[2] : "5") ?? 5, pipeline: pipeline)
        SettleHistory.shared.flush()
    case "ask-eval":
        guard args.count > 1 else { fail("usage: sightd ask-eval <questions.json>") }
        try await AskEval.run(file: args[1], pipeline: pipeline)
    case "status":
        if !AX.trusted { AX.promptForTrust() }
        let screen = CGPreflightScreenCaptureAccess()
        if !screen { CGRequestScreenCaptureAccess() }
        print("accessibility:   \(AX.trusted ? "granted" : "MISSING (System Settings > Privacy & Security > Accessibility)")")
        print("screen capture:  \(screen ? "granted" : "MISSING (System Settings > Privacy & Security > Screen Recording)")")
        print("lfm3 sidecar:    \(await pipeline.vlm.healthy() ? "up" : "down (cd sidecar && uv run python server.py)")")
        print("apple model:     \(pipeline.apple.status)")
    case "ax":
        let (app, nodes) = AX.frontmostWindow()
        struct Out: Encodable { let app: String; let nodes: [AXNode] }
        emit(Out(app: app, nodes: nodes))
    case "ocr":
        guard args.count > 1 else { fail("usage: sightd ocr <image>") }
        emit(try OCR.recognize(try OCR.loadImage(args[1])))
    default:
        print("usage: sightd serve [port] | mcp | context | locate \"q\" | ask \"q\" | eval-capture <dir> [n] | eval <dir> | status | ax | ocr <img>")
        print("flags: --file <img>  --no-ax  --no-apple  --full  --quick")
    }
} catch {
    fail("error: \(error)")
}
