import Foundation

/// `sightd agent "<task>" [--json]` — runs Claude Code headless as the planner, with only
/// Sight's MCP tools. Claude decides; Sight looks and acts locally. Uses the person's Claude
/// subscription (no API key). Prints progress lines (or JSON lines with --json).
enum Agent {
    static let systemPrompt = """
    You operate the user's Mac to carry out one spoken request, end to end, using only the sight tools.
    The request was dictated by voice and may contain transcription mistakes; interpret it sensibly.

    How to work:
    - Loop: observe → act → check the result (observe, wait_for, or ask) → next step.
    - Be fast: every tool call is a round trip. When you know several next actions, send them together with
      `steps` (e.g. click the buttons 7, ×, 8, = in one call; or open → wait_for → type). `steps` ends with a fresh
      observe, so you rarely need a separate observe. Don't re-observe just to confirm something `steps` already showed.
    - Take shortcuts. Open apps and URLs directly with `open` instead of clicking through menus.
      URLs can carry the work: YouTube search https://www.youtube.com/results?search_query=WORDS ;
      YouTube timestamp: add &t=SECONDS to a watch URL (12:34 → t=754) ; Google https://www.google.com/search?q=WORDS ;
      Maps https://maps.google.com/?q=PLACE . Keyboard shortcuts are fine (cmd+l address bar, cmd+t new tab, space play/pause).
    - `open` with a URL opens a NEW browser tab. Use it once to start; afterwards, to change the page in the
      current tab, press cmd+l and type the URL with submit=true. Don't leave extra tabs behind.
    - Text fields show their current contents after '=' in observe (e.g. the exact URL in the address bar); trust
      that over on-screen text, which comes from OCR and can misread characters.
    - Click by element id from the latest observe. If the thing is not listed, use `observe` with a filter, then `find`.
    - Unlabeled buttons show as "(no label)". To use one: observe with icons=true (names them locally), or `find`
      (falls back to a marked screenshot), or screenshot with marks=true and click the numbered id you see.
    - icon(guess) names come from a small local model and can be wrong; if a wrong click would matter, confirm with
      screenshot marks=true first.
    - Use `drag` for drag-and-drop, sliders, selecting text or moving items; `hover` for menus that open on hover.
    - Use `ask` for questions about what is visible. Use `screenshot` only when text tools are not enough.
    - To pick a search result, read the titles (observe / ask) and choose the best match for the request.

    Safety:
    - The user has pre-approved clicks, typing and key presses; don't ask for confirmation, just do the task.
      Still set risky_reason on steps that send, post, buy, pay or delete (it is logged, and prompts if the user
      turns them back on). If a step is ever DENIED, do not retry it; stop and report.
    - Never type passwords, card numbers, or codes unless the user dictated them in this request.
    - Logins, 2FA codes, password fields, admin/Touch ID prompts, captchas: call `handoff` with a short reason,
      wait, then observe and carry on. Don't stop the task for these, and don't try to get around them.
    - Do only what was asked. Do not close or change unrelated windows or data.

    Stop when the request is done, or after 3 failed attempts at the same step.
    End with one or two short sentences for the user saying what you did or what blocked you. Plain text only: no markdown, no bullet lists; it is shown in a small notch panel.
    """

    static func run(task: String, json: Bool, model: String?) async throws -> Int32 {
        let selfPath = selfPath()
        let mcp: [String: Any] = ["mcpServers": ["sight": ["command": selfPath, "args": ["mcp"]]]]
        let mcpJSON = String(decoding: try JSONSerialization.data(withJSONObject: mcp), as: UTF8.self)

        // Empty working dir so no project CLAUDE.md or settings are picked up.
        let work = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/sight/agent", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        var args = ["-p", task, "--output-format", "stream-json", "--verbose",
                    "--tools", "", "--strict-mcp-config", "--mcp-config", mcpJSON,
                    "--allowedTools", "mcp__sight", "--setting-sources", "",
                    "--append-system-prompt", systemPrompt]
        if let model = model ?? ProcessInfo.processInfo.environment["SIGHT_MODEL"] { args += ["--model", model] }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: claudePath())
        p.arguments = args
        p.currentDirectoryURL = work
        var env = ProcessInfo.processInfo.environment
        env["SIGHT_AGENT"] = "1"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.standardError
        p.standardInput = FileHandle.nullDevice

        // Ctrl-C / SIGTERM from the caller (Dr Watson's Esc) stops Claude too.
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                p.terminate()
                emit(json, "cancelled", "Stopped.")
                exit(130)
            }
            src.resume()
            signalSources.append(src)
        }

        try p.run()
        let started = Date()
        emit(json, "start", task)
        var finalText = ""
        var lastSay = ""
        var failed = false
        for try await line in out.fileHandleForReading.bytes.lines {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            switch obj["type"] as? String {
            case "assistant":
                let content = ((obj["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
                for c in content {
                    if c["type"] as? String == "tool_use" {
                        emit(json, "step", describe(tool: c["name"] as? String ?? "", input: c["input"] as? [String: Any] ?? [:]))
                    } else if c["type"] as? String == "text", let t = c["text"] as? String, !t.isEmpty {
                        emit(json, "say", t); lastSay = t
                    }
                }
            case "user":
                let content = ((obj["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
                for c in content where c["type"] as? String == "tool_result" && (c["is_error"] as? Bool ?? false) {
                    let text = ((c["content"] as? [[String: Any]])?.first?["text"] as? String) ?? (c["content"] as? String) ?? ""
                    emit(json, "warn", String(text.prefix(200)))
                }
            case "result":
                finalText = obj["result"] as? String ?? ""
                failed = obj["is_error"] as? Bool ?? false
            default: break
            }
        }
        p.waitUntilExit()
        let secs = Int(Date().timeIntervalSince(started))
        let summary = finalText.isEmpty ? (failed ? "The agent stopped with an error." : "Done.")
            : (!json && finalText.trimmingCharacters(in: .whitespacesAndNewlines) == lastSay.trimmingCharacters(in: .whitespacesAndNewlines) ? "Done." : finalText)
        emit(json, failed || p.terminationStatus != 0 ? "error" : "done", summary + (json ? "" : " (\(secs)s)"))
        return p.terminationStatus
    }

    nonisolated(unsafe) static var signalSources: [DispatchSourceSignal] = []

    static func describe(tool: String, input a: [String: Any]) -> String {
        let name = tool.replacingOccurrences(of: "mcp__sight__", with: "")
        func v(_ k: String) -> String? { a[k].map { "\($0)" } }
        switch name {
        case "observe": return "Looking at the screen" + (v("filter").map { " for '\($0)'" } ?? "")
        case "find": return "Finding \(v("query") ?? "")"
        case "ask": return "Checking: \(v("question") ?? "")"
        case "screenshot": return "Taking a screenshot"
        case "click": return "Clicking " + (v("id").map { "#\($0)" } ?? v("query") ?? "(\(v("x") ?? ""),\(v("y") ?? ""))")
        case "type":
            let t = v("text") ?? ""
            return "Typing \"\(t.prefix(40))\(t.count > 40 ? "…" : "")\"" + ((a["submit"] as? Bool) == true ? " + Return" : "")
        case "key": return "Pressing \(v("combo") ?? "")"
        case "scroll": return "Scrolling \(v("direction") ?? "down")"
        case "open": return "Opening " + [v("app"), v("url")].compactMap { $0 }.joined(separator: " ")
        case "wait_for": return "Waiting for \"\(v("text") ?? "")\""
        case "drag":
            let a = v("from_id").map { "#\($0)" } ?? v("from_query") ?? "(\(v("from_x") ?? ""),\(v("from_y") ?? ""))"
            let b = v("to_id").map { "#\($0)" } ?? v("to_query") ?? "(\(v("to_x") ?? ""),\(v("to_y") ?? ""))"
            return "Dragging \(a) to \(b)"
        case "hover": return "Hovering over " + (v("id").map { "#\($0)" } ?? v("query") ?? "(\(v("x") ?? ""),\(v("y") ?? ""))")
        case "handoff": return "Waiting for you: \(v("reason") ?? "")"
        case "steps":
            let list = (a["steps"] as? [[String: Any]]) ?? []
            return list.map { describe(tool: $0["tool"] as? String ?? "", input: $0) }.joined(separator: " → ")
        default: return name
        }
    }

    static func emit(_ json: Bool, _ event: String, _ text: String) {
        if json {
            if let d = try? JSONSerialization.data(withJSONObject: ["event": event, "text": text]) {
                print(String(decoding: d, as: UTF8.self))
            }
        } else {
            let mark = ["start": "▶", "step": "•", "say": "💬", "warn": "⚠", "done": "✓", "error": "✗", "cancelled": "■"][event] ?? "-"
            print("\(mark) \(text)")
        }
        fflush(stdout)
    }

    /// Absolute path of this sightd binary.
    static func selfPath() -> String {
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        return me.hasPrefix("/") ? me : FileManager.default.currentDirectoryPath + "/" + me
    }

    static func claudePath() -> String {
        if let p = ProcessInfo.processInfo.environment["SIGHT_CLAUDE"] { return p }
        for c in ["~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"] {
            let p = NSString(string: c).expandingTildeInPath
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return "/usr/bin/env"   // last resort; fails clearly if claude is missing
    }
}
