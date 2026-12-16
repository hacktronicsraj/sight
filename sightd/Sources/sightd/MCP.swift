import Foundation

/// MCP over stdio (JSON-RPC 2.0, newline-delimited). Tools run in-process.
///   claude mcp add sight -- /path/to/sightd mcp
enum MCP {
    static let tools: [[String: Any]] = [
        tool("observe", "Look at the frontmost window: app, window, focused element, numbered interactive elements with centers, and on-screen text. Call this before acting and after anything changes. Element ids stay valid until the next observe.",
             ["filter": str("Optional words to keep only matching elements, e.g. 'search' or 'play'"),
              "icons": ["type": "boolean", "description": "Name unlabeled icon buttons with the local vision model (slower the first time per app, cached after)"]], []),
        tool("find", "Locate one element by description when it is not in observe's list (accessibility + OCR by name; if no match, returns a screenshot with numbered boxes to pick from). Returns an element id.",
             ["query": str("e.g. 'the search box', 'the first video thumbnail'")], ["query"]),
        tool("ask", "Read the screen to answer a question (what is shown, which item is selected, what a list contains): returns the window's text and an image; you answer. Prefer observe when its text is enough.",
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
        tool("wait_for", "Wait until some text appears on screen (text), or until a described state holds (condition, judged on each screen change by a fast local model, e.g. 'the video is playing' or 'a dialog asking to save is open'). Only wait for text you are sure will appear verbatim; otherwise use condition or just observe.",
             ["text": str("Text to wait for"), "condition": str("A state to wait for, in words; quote exact text to require it"),
              "timeout": num("Seconds, default 5, max 30")], []),
        tool("drag", "Drag from one place to another (files, sliders, reordering, selecting text, moving windows). Each end is an element id, a description, or x,y.",
             ["from_id": int("Start element id"), "from_query": str("Start description"), "from_x": num("Start x"), "from_y": num("Start y"),
              "to_id": int("End element id"), "to_query": str("End description"), "to_x": num("End x"), "to_y": num("End y"),
              "seconds": num("Drag duration, default 0.6"), "modifiers": str("Keys held while dragging, e.g. 'option' (copy) or 'cmd'")], []),
        tool("hover", "Move the pointer over an element without clicking, to open hover menus or tooltips. Observe afterwards.",
             ["id": int("Element id"), "query": str("Description, if no id"), "x": num("Screen x"), "y": num("Screen y"),
              "seconds": num("How long to wait while hovering, default 0.8")], []),
        tool("handoff", "Pause and ask the user to do something only they can do: sign in, enter a 2FA code or password, approve an admin/Touch ID prompt, solve a captcha. Waits until they finish, then continue the task.",
             ["reason": str("Short instruction shown to the user, e.g. 'sign in to Slack' or 'enter the 2FA code'")], ["reason"]),
        tool("camera", "Take one photo with the Mac's camera, when the user asks you to look at something they hold up or show you (a note, a product, a gesture). Returns the image. Never use it unless asked.",
             ["question": str("Optional question for a quick local answer about the photo")], []),
        tool("annotate", "Draw on the user's screen without acting: circles, boxes, arrows and short labels. Use it when the user asks you to show, point out, or teach how to do something (\"show me where…\", \"how do I…\"): circle the next thing to click with a one-line instruction, then wait_for/observe until they've done it and annotate the next step. Replaces earlier annotations.",
             ["shapes": ["type": "array", "description": "Up to 12 shapes. Each: {\"kind\": circle|box|arrow|label, \"id\": element id (or \"x\",\"y\" screen points), \"text\": short instruction shown next to it}. arrow may give from_x/from_y.",
                         "items": ["type": "object", "properties": ["kind": str("circle (default), box, arrow, label"), "id": int("Element id"), "text": str("Label")]]],
              "seconds": num("How long to keep them on screen, default 30")], ["shapes"]),
        tool("clear_annotations", "Remove the annotations drawn by annotate.", [:], []),
        tool("menu", "Run a menu-bar command of an app by its name, through accessibility (no screenshot, no pointer): nearly every Mac app command (New Tab, Duplicate Tab, New Window, Find, Show Sidebar, Export…). Fuzzy; give the path to disambiguate. observe lists the app's commands the first time.",
             ["item": str("Menu item, e.g. 'Duplicate Tab' or 'File > New Window'"), "app": str("App name; default the frontmost app"),
              "risky_reason": str("Set if the command deletes, sends, quits or is otherwise hard to undo")], ["item"]),
        tool("learn", "Save a short how-to for an app (or a website) after you found a non-obvious way to do something, e.g. 'Profiles: click the avatar button at the top-right of the toolbar, then the profile name'. Shown in observe next time this app/site is in front. One line, no personal data. Or name an element for next time: id + name (e.g. id 61, name 'profile button').",
             ["note": str("One short line"), "app": str("App name; default the frontmost app"), "site": str("Website domain for browser notes, e.g. 'github.com'"),
              "id": int("Element id from the latest observe to remember"), "name": str("What to call that element, e.g. 'profile button'")], []),
        tool("steps", "Run several actions in one call, in order, then observe once. Use whenever you already know the next few actions (pressing a sequence of buttons, open → wait_for → type, cmd+l → type URL). Stops at the first failed or denied step. Element ids come from the latest observe; an observe inside the list refreshes them.",
             ["steps": ["type": "array", "description": "Actions, each an object with a 'tool' (click, type, key, scroll, open, wait_for, observe, drag, hover, menu) plus that tool's arguments, e.g. {\"tool\":\"click\",\"id\":7}. Add \"expect\" to say what should be true after a step (e.g. \"the compose window is open\", or exact text in quotes: \"'Message sent'\"); a fast local model checks it on the live screen and stops the batch there if it isn't, so you can safely send longer batches.",
                        "items": ["type": "object", "properties": ["tool": str("Tool name"), "expect": str("Optional: what should be true after this step")], "required": ["tool"]]],
              "observe_after": ["type": "boolean", "description": "Observe at the end (default true)"],
              "filter": str("Optional filter for that final observe")], ["steps"]),
    ]

    static func run(pipeline: Pipeline) async {
        let op = Operator(pipeline: pipeline)
        let recorder = ToolRecorder()
        let early = EarlyRunner.start(op: op)   // steps started while Claude is still writing them
        // Keep the overlay (and its Esc / pause-on-input watch) alive while this session lives.
        Task.detached { while true { Overlay.alive(); try? await Task.sleep(nanoseconds: 60_000_000_000) } }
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
                          "serverInfo": ["name": "sight", "version": "2.2.0"]]
            case "tools/list":
                result = ["tools": tools]
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let a = params["arguments"] as? [String: Any] ?? [:]
                let r: Operator.Result
                Timing.log("mcp_call", ["name": name])
                // Stop any early execution (waits for a step in progress) before touching the screen.
                let useId = (params["_meta"] as? [String: Any])?["claudecode/toolUseId"] as? String
                let claimed = await early?.claim(useId: useId, name: name)
                op.callStartMs = Signals.nowMs()
                TaskState.refresh()   // this request's mode / private app, from the agent session
                let frame = recorder.frameName(op)
                let started = Date()
                do {
                    // A batch that began early continues where it got to; nothing runs twice.
                    if let early, let claimed, let er = try await early.resume(claimed, args: a) { r = er }
                    else { r = try await call(name, a, op) }
                } catch { r = .init(text: "error: \(error)", isError: true) }
                early?.callEnded()
                Timing.log("mcp_done", ["name": name, "error": r.isError])
                recorder.record(tool: name, args: a, result: r, ms: Int(Date().timeIntervalSince(started) * 1000),
                                frame: frame, frameAfter: recorder.frameName(op))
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
        early?.close()
    }

    static func call(_ name: String, _ a: [String: Any], _ op: Operator) async throws -> Operator.Result {
        func s(_ k: String) -> String? { (a[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        func i(_ k: String) -> Int? { (a[k] as? Int) ?? (a[k] as? Double).map(Int.init) ?? (a[k] as? String).flatMap(Int.init) }
        func n(_ k: String) -> Double? { (a[k] as? Double) ?? (a[k] as? Int).map(Double.init) }
        // Dry-run / guide: acting tools draw instead of acting. Private mode: keyboard/open limits.
        if let r = try await Gate.check(name, a, op) { return r }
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
        case "wait_for":
            if let c = s("condition") { return try await op.waitUntil(c, timeout: n("timeout") ?? 5) }
            return try await op.waitFor(s("text") ?? "", timeout: n("timeout") ?? 5)
        case "drag":
            return try await op.drag(from: (i("from_id"), s("from_query"), n("from_x"), n("from_y")),
                                     to: (i("to_id"), s("to_query"), n("to_x"), n("to_y")),
                                     seconds: n("seconds") ?? 0.6, modifiers: s("modifiers"))
        case "hover":
            return try await op.hover(id: i("id"), query: s("query"), x: n("x"), y: n("y"), seconds: n("seconds") ?? 0.8)
        case "handoff": return try await op.handoff(s("reason") ?? "finish this step")
        case "camera": return try await op.camera(question: s("question"))
        case "annotate": return try await op.annotate(a["shapes"] as? [[String: Any]] ?? [], seconds: n("seconds") ?? 30)
        case "clear_annotations": Overlay.clearAnnotations(); return .init(text: "cleared")
        case "menu": return try await op.menu(app: s("app"), item: s("item") ?? "", reason: s("risky_reason"))
        case "learn": return try await op.learn(app: s("app"), site: s("site"), note: s("note"), id: i("id"), name: s("name"))
        case "steps":
            guard let list = a["steps"] as? [[String: Any]], !list.isEmpty else { throw SightError("steps: give a non-empty list") }
            return try await runSteps(list, from: 0, out: [], a, op)
        default: throw SightError("unknown tool \(name)")
        }
    }

    static let stepTools: Set<String> = ["click", "type", "key", "scroll", "open", "wait_for", "observe", "drag", "hover", "menu"]
    static let maxSteps = 25

    /// Runs one element of a `steps` batch (also used by Early for steps started while Claude is
    /// still writing the call). Appends its lines to `out`; returns the batch's final result when
    /// the batch must stop here (stop request, error, failed expect), nil to go on.
    static func runStep(_ k: Int, _ step: [String: Any], _ op: Operator, _ out: inout [String]) async throws -> Operator.Result? {
        let tool = step["tool"] as? String ?? ""
        if Signals.lastStopMs > op.callStartMs {
            out.append("STOPPED by the user (Esc) before step \(k + 1). Stop the task now.")
            return .init(text: out.joined(separator: "\n"), isError: true)
        }
        guard stepTools.contains(tool) else {
            out.append("\(k + 1). \(tool): not allowed in steps; stopped")
            return .init(text: out.joined(separator: "\n"), isError: true)
        }
        let r: Operator.Result
        Timing.log("step_run", ["k": k, "tool": tool])
        do { r = try await call(tool, step, op) } catch { r = .init(text: "error: \(error)", isError: true) }
        Timing.log("step_done", ["k": k, "tool": tool, "error": r.isError])
        out.append("\(k + 1). \(tool): \(tool == "observe" ? "done" : r.text)")
        if r.isError {
            out.append("stopped at step \(k + 1); later steps were not run.")
            out.append("\n" + ((try? await op.observe(filter: nil))?.text ?? ""))
            return .init(text: out.joined(separator: "\n"), isError: true)
        }
        // The local decision model checks the step's expected outcome on the live screen;
        // the batch only comes back to the planner early when something is off.
        if !TaskState.current.noActing, let expect = (step["expect"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) {
            var (ok, how) = try await op.check(expect)
            if ok == false, LiveScreen.shared.running {   // slow app: give it one more change
                if await LiveScreen.shared.nextChange(after: Date(), timeout: 1.5) {
                    _ = await LiveScreen.shared.settle(since: Date(), atLeast: 0, max: 2, fallback: 0)
                    (ok, how) = try await op.check(expect)
                }
            }
            if ok == false {
                out.append("   expected \"\(expect)\" but it isn't so (\(how)); stopped, later steps were not run.")
                out.append("\n" + (try await op.observe(filter: nil)).text)
                return .init(text: out.joined(separator: "\n"), isError: true)
            }
            out.append("   ✓ \(expect) (\(how))")
        }
        return nil
    }

    /// The rest of a `steps` batch from step `start` on (earlier lines already in `out`), then the final observe.
    static func runSteps(_ list: [[String: Any]], from start: Int, out: [String], _ a: [String: Any], _ op: Operator) async throws -> Operator.Result {
        var out = out
        for k in start..<min(list.count, maxSteps) {
            if let stop = try await runStep(k, list[k], op, &out) { return stop }
        }
        if list.count > maxSteps { out.append("only the first \(maxSteps) steps were run") }
        if a["observe_after"] as? Bool ?? true {
            // Each action already waited for the screen to settle; the fixed pause is only for no live stream.
            if !(LiveScreen.mode == "smart" && LiveScreen.shared.running) { try await Task.sleep(nanoseconds: 300_000_000) }
            let filter = (a["filter"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            out.append("\n" + (try await op.observe(filter: filter)).text)
        }
        return .init(text: out.joined(separator: "\n"))
    }

    private static func str(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
    private static func int(_ d: String) -> [String: Any] { ["type": "integer", "description": d] }
    private static func num(_ d: String) -> [String: Any] { ["type": "number", "description": d] }
    private static func tool(_ n: String, _ d: String, _ props: [String: Any], _ req: [String]) -> [String: Any] {
        ["name": n, "description": d, "inputSchema": ["type": "object", "properties": props, "required": req]]
    }
}
