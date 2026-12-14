import Foundation

/// MCP over stdio (JSON-RPC 2.0, newline-delimited). Tools run in-process.
///   claude mcp add sight -- /path/to/sightd mcp
enum MCP {
    static let tools: [[String: Any]] = [
        tool("observe", "Look at the frontmost window: app, window, focused element, numbered interactive elements with centers, and on-screen text. Call this before acting and after anything changes. Element ids stay valid until the next observe.",
             ["filter": str("Optional words to keep only matching elements, e.g. 'search' or 'play'"),
              "icons": ["type": "boolean", "description": "Name unlabeled icon buttons with the local vision model (slower the first time per app, cached after)"]], []),
        tool("find", "Locate one element by description when it is not in observe's list (uses accessibility, OCR and a local vision model). Returns a new element id.",
             ["query": str("e.g. 'the search box', 'the first video thumbnail'")], ["query"]),
        tool("ask", "Ask a local vision model a question about the current screen (what is shown, what a chart says, which item is selected). Cheap; use before screenshot.",
             ["question": str("The question")], ["question"]),
        tool("screenshot", "Get an image of the frontmost window. Use only when observe/ask are not enough (visual-only content). marks=true draws the last observe's element ids on it, to pick an unlabeled element by number.",
             ["marks": ["type": "boolean", "description": "Draw numbered element boxes"]], []),
        tool("click", "Click an element by id (preferred), by description, or at x,y screen points.",
             ["id": int("Element id from observe/find"), "query": str("Description, if no id"),
              "x": num("Screen x (points)"), "y": num("Screen y (points)"),
              "button": str("left (default) or right"), "count": int("1 (default) or 2 for double-click"),
              "risky_reason": str("Set if this click sends, buys, deletes, posts, or is otherwise hard to undo; the user will be asked first")], []),
        tool("type", "Type text into the focused field, or click a field (id/query) first. submit=true presses Return after typing.",
             ["text": str("Text to type"), "id": int("Field id to click first"), "query": str("Field description to click first"),
              "submit": ["type": "boolean", "description": "Press Return after typing"],
              "risky_reason": str("Set if submitting sends a message, posts, or pays")], ["text"]),
        tool("key", "Press a key or shortcut: 'return', 'escape', 'tab', 'space', 'cmd+l', 'cmd+t', 'cmd+shift+t', 'left', 'pagedown', 'f5'.",
             ["combo": str("Key combo"), "risky_reason": str("Set if this key sends/deletes/buys")], ["combo"]),
        tool("scroll", "Scroll the window (or at an element id / point).",
             ["direction": str("down (default), up, left, right"), "amount": int("Lines, default 10"),
              "id": int("Element to scroll at"), "x": num("Screen x"), "y": num("Screen y")], []),
        tool("open", "Open an app by name and/or a URL (in the default browser, or in the given app). Prefer this over clicking through menus; URLs with query parameters (search, timestamps) skip many steps.",
             ["app": str("App name, e.g. 'Google Chrome', 'Spotify', 'Notes'"), "url": str("URL or file path")], []),
        tool("wait_for", "Wait until some text or element name appears on screen (e.g. after a page load). Only wait for text you are sure will appear verbatim (a page title, a result you searched for); otherwise just observe.",
             ["text": str("Text to wait for"), "timeout": num("Seconds, default 5, max 30")], ["text"]),
        tool("drag", "Drag from one place to another (files, sliders, reordering, selecting text, moving windows). Each end is an element id, a description, or x,y.",
             ["from_id": int("Start element id"), "from_query": str("Start description"), "from_x": num("Start x"), "from_y": num("Start y"),
              "to_id": int("End element id"), "to_query": str("End description"), "to_x": num("End x"), "to_y": num("End y"),
              "seconds": num("Drag duration, default 0.6"), "modifiers": str("Keys held while dragging, e.g. 'option' (copy) or 'cmd'")], []),
        tool("hover", "Move the pointer over an element without clicking, to open hover menus or tooltips. Observe afterwards.",
             ["id": int("Element id"), "query": str("Description, if no id"), "x": num("Screen x"), "y": num("Screen y"),
              "seconds": num("How long to wait while hovering, default 0.8")], []),
        tool("handoff", "Pause and ask the user to do something only they can do: sign in, enter a 2FA code or password, approve an admin/Touch ID prompt, solve a captcha. Waits until they finish, then continue the task.",
             ["reason": str("Short instruction shown to the user, e.g. 'sign in to Slack' or 'enter the 2FA code'")], ["reason"]),
        tool("steps", "Run several actions in one call, in order, then observe once. Use whenever you already know the next few actions (pressing a sequence of buttons, open → wait_for → type, cmd+l → type URL). Stops at the first failed or denied step. Element ids come from the latest observe; an observe inside the list refreshes them.",
             ["steps": ["type": "array", "description": "Actions, each an object with a 'tool' (click, type, key, scroll, open, wait_for, observe, drag, hover) plus that tool's arguments, e.g. {\"tool\":\"click\",\"id\":7}",
                        "items": ["type": "object", "properties": ["tool": str("Tool name")], "required": ["tool"]]],
              "observe_after": ["type": "boolean", "description": "Observe at the end (default true)"],
              "filter": str("Optional filter for that final observe")], ["steps"]),
    ]

    static func run(pipeline: Pipeline) async {
        let op = Operator(pipeline: pipeline)
        while let line = readLine(strippingNewline: true) {
            guard let d = line.data(using: .utf8),
                  let msg = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
            guard let id = msg["id"] else { continue }  // notifications
            let method = msg["method"] as? String ?? ""
            let params = msg["params"] as? [String: Any] ?? [:]
            var result: Any = [:]
            var error: [String: Any]?
            switch method {
            case "initialize":
                result = ["protocolVersion": (params["protocolVersion"] as? String) ?? "2025-06-18",
                          "capabilities": ["tools": [:]],
                          "serverInfo": ["name": "sight", "version": "2.1.0"]]
            case "tools/list":
                result = ["tools": tools]
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let a = params["arguments"] as? [String: Any] ?? [:]
                let r: Operator.Result
                do { r = try await call(name, a, op) } catch { r = .init(text: "error: \(error)", isError: true) }
                var content: [[String: Any]] = [["type": "text", "text": r.text]]
                if let img = r.imagePNGBase64 { content.append(["type": "image", "data": img, "mimeType": "image/png"]) }
                result = ["content": content, "isError": r.isError]
            case "ping":
                result = [:]
            default:
                error = ["code": -32601, "message": "method not found: \(method)"]
            }
            var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
            if let error { reply["error"] = error } else { reply["result"] = result }
            if let out = try? JSONSerialization.data(withJSONObject: reply) {
                FileHandle.standardOutput.write(out + Data("\n".utf8))
            }
        }
    }

    static func call(_ name: String, _ a: [String: Any], _ op: Operator) async throws -> Operator.Result {
        func s(_ k: String) -> String? { (a[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        func i(_ k: String) -> Int? { (a[k] as? Int) ?? (a[k] as? Double).map(Int.init) ?? (a[k] as? String).flatMap(Int.init) }
        func n(_ k: String) -> Double? { (a[k] as? Double) ?? (a[k] as? Int).map(Double.init) }
        switch name {
        case "observe": return try await op.observe(filter: s("filter"), icons: a["icons"] as? Bool ?? false)
        case "find": return try await op.find(s("query") ?? "")
        case "ask": return try await op.ask(s("question") ?? "")
        case "screenshot": return try await op.screenshot(marks: a["marks"] as? Bool ?? false)
        case "click":
            return try await op.click(id: i("id"), query: s("query"), x: n("x"), y: n("y"),
                                      button: s("button") ?? "left", count: i("count") ?? 1, reason: s("risky_reason"))
        case "type":
            guard let t = a["text"] as? String else { throw SightError("text required") }
            return try await op.type(t, id: i("id"), query: s("query"), submit: a["submit"] as? Bool ?? false, reason: s("risky_reason"))
        case "key": return try await op.key(s("combo") ?? "", reason: s("risky_reason"))
        case "scroll":
            return try await op.scroll(id: i("id"), x: n("x"), y: n("y"), direction: s("direction") ?? "down", amount: i("amount") ?? 10)
        case "open": return try await op.open(app: s("app"), url: s("url"))
        case "wait_for": return try await op.waitFor(s("text") ?? "", timeout: n("timeout") ?? 5)
        case "drag":
            return try await op.drag(from: (i("from_id"), s("from_query"), n("from_x"), n("from_y")),
                                     to: (i("to_id"), s("to_query"), n("to_x"), n("to_y")),
                                     seconds: n("seconds") ?? 0.6, modifiers: s("modifiers"))
        case "hover":
            return try await op.hover(id: i("id"), query: s("query"), x: n("x"), y: n("y"), seconds: n("seconds") ?? 0.8)
        case "handoff": return try await op.handoff(s("reason") ?? "finish this step")
        case "steps":
            guard let list = a["steps"] as? [[String: Any]], !list.isEmpty else { throw SightError("steps: give a non-empty list") }
            let allowed: Set<String> = ["click", "type", "key", "scroll", "open", "wait_for", "observe", "drag", "hover"]
            var out: [String] = []
            for (k, step) in list.prefix(25).enumerated() {
                let tool = step["tool"] as? String ?? ""
                guard allowed.contains(tool) else {
                    out.append("\(k + 1). \(tool): not allowed in steps; stopped")
                    return .init(text: out.joined(separator: "\n"), isError: true)
                }
                let r: Operator.Result
                do { r = try await call(tool, step, op) } catch { r = .init(text: "error: \(error)", isError: true) }
                out.append("\(k + 1). \(tool): \(tool == "observe" ? "done" : r.text)")
                if r.isError {
                    out.append("stopped at step \(k + 1); later steps were not run.")
                    return .init(text: out.joined(separator: "\n"), isError: true)
                }
            }
            if list.count > 25 { out.append("only the first 25 steps were run") }
            if a["observe_after"] as? Bool ?? true {
                try await Task.sleep(nanoseconds: 300_000_000)
                out.append("\n" + (try await op.observe(filter: s("filter"))).text)
            }
            return .init(text: out.joined(separator: "\n"))
        default: throw SightError("unknown tool \(name)")
        }
    }

    private static func str(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
    private static func int(_ d: String) -> [String: Any] { ["type": "integer", "description": d] }
    private static func num(_ d: String) -> [String: Any] { ["type": "number", "description": d] }
    private static func tool(_ n: String, _ d: String, _ props: [String: Any], _ req: [String]) -> [String: Any] {
        ["name": n, "description": d, "inputSchema": ["type": "object", "properties": props, "required": req]]
    }
}
