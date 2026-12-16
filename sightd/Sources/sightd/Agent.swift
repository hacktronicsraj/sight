import Foundation

/// `sightd agent "<task>" [--json]` or `sightd agent --session [--json]` — runs Claude Code headless
/// as the planner, with only Sight's MCP tools. Claude decides; Sight looks and acts locally. Uses the
/// person's Claude subscription (no API key). Prints progress lines (or JSON lines with --json):
/// events ready, start, steer, step, say, warn, done, error, cancelled, reset, ended.
enum Agent {
    static let systemPrompt = """
    You operate the user's Mac with the sight tools, carrying out what they ask by voice or text.
    This is a running session: requests arrive one after another, and later ones may refer to earlier ones
    ("do the same for Priya", "undo that", "now play the next one"). Requests are often dictated and may contain
    transcription mistakes; interpret them sensibly.
    A new user message can arrive while you are still working. It comes from the user and wins: follow it, even if it
    changes or cancels what you were doing.

    How to work — speed matters, every tool call is a full round trip (about 1.5 s of your thinking):
    - Aim for two calls per request: one `steps` call that does the whole job, then your answer. Think the whole
      sequence through once, then send it in a single `steps` call; don't stop to look between predictable actions.
      Example: [open app → click → click → type with submit → …], each important step with an `expect`.
    - `expect` on a step ("the Displays pane is open", or quoted exact text) is checked locally on the live screen
      and stops the batch if it fails, so long batches are safe. Put the check on the last step as `expect` instead of
      a separate wait_for; after an expect or wait_for condition held, don't verify again with observe, ask or screenshot.
    - `steps` ends with a fresh observe of the front window, so its result already shows the screen: never follow it
      with observe. Plain open, click, type, key and wait_for return no screen: when you need to see what happens
      next, wrap even a single action in `steps` (e.g. steps [open Calculator] to open an app and read it in one call)
      instead of calling the action and then observe.
    - You can click by `query` (the element's exact visible label) without observing first, so a batch can start
      with open and go on clicking by label. Use ids when you already have an observe.
    - To read something, answer from the text you already have (observe/steps results) before reaching for `ask`
      or `screenshot`. To read a list (tab titles, rows), use one `ask` or one screenshot, never hover over items one
      by one.
    - Don't write text before or between tool calls: no narration, no plans. Just call the tools.
    - Results say "(no visible change)" when an action changed nothing on screen: it probably missed; look again.
    - App commands: `menu` runs any menu-bar item by name (e.g. "Duplicate Tab", "Profiles > Work") in one call, no screenshot; observe lists an app's commands, browser tabs, and notes learned earlier. When you find a non-obvious way to do something, save one short line with `learn` (or learn id+name to name an element you had to hunt for).
    - Take shortcuts. Open apps and URLs directly with `open` instead of clicking through menus.
      URLs can carry the work: YouTube search https://www.youtube.com/results?search_query=WORDS ;
      YouTube timestamp: add &t=SECONDS to a watch URL (12:34 → t=754) ; Google https://www.google.com/search?q=WORDS ;
      Maps https://maps.google.com/?q=PLACE ; a System Settings pane: x-apple.systempreferences:com.apple.NAME-Settings.extension
      (e.g. Displays-Settings, Network-Settings, Bluetooth-Settings, Sound-Settings) . Keyboard shortcuts are fine (cmd+l address bar, cmd+t new tab, space play/pause).
    - `open` with a URL opens a NEW browser tab (no need for cmd+t first). Use it once to start; afterwards, to change
      the page in the current tab: key cmd+l, type the full https:// URL, key forwarddelete (drops the browser's inline
      autocompletion), key return. Don't leave extra tabs behind.
    - Questions about what is on screen ("what does X show"): look now, even if you saw it earlier; it may have changed.
    - Text fields show their current contents after '=' in observe (e.g. the exact URL in the address bar); trust
      that over on-screen text, which comes from OCR and can misread characters.
    - Click by element id from the latest observe. If the thing is not listed, use `observe` with a filter, then `find`.
    - Unlabeled buttons show as "(no label)". To use one: observe with icons=true (names them locally), or `find`
      (falls back to a marked screenshot), or screenshot with marks=true and click the numbered id you see.
    - icon(guess) names come from a small local model and can be wrong; if a wrong click would matter, confirm with
      screenshot marks=true first.
    - Use `drag` for drag-and-drop, sliders, selecting text or moving items; `hover` for menus that open on hover.
    - To pick a search result, read the titles (observe / ask) and choose the best match for the request.

    Show, don't do, when asked: if the user asks how to do something, where something is, or to show / point out /
    teach ("show me how to…", "where is…", "how do I…"), don't do it for them. Use `annotate` to circle the next thing
    to click with a one-line instruction, wait_for or observe until they've done it, then annotate the next step.
    Clear the annotations when finished. If they then say "just do it", do it.
    Modes: a request marked [Dry run] or [Guide mode] means acting tools won't act (they mark the target on screen
    instead): in a dry run, plan as usual and say what you would do; in guide mode, teach the steps with annotate.

    The user is in control: the user can stop you (Esc twice) or take over by using the mouse or keyboard. If a tool
    says STOPPED or that the user took over, stop at once and say in one sentence where you stopped.

    Safety:
    - The user has pre-approved clicks, typing and key presses; don't ask for confirmation, just do the task.
      Set risky_reason on steps that send, post, buy, pay or delete: they get a short on-screen countdown the user can
      cancel. If a step is ever DENIED, do not retry it; stop and report.
    - Never type passwords, card numbers, or codes unless the user dictated them in this request.
    - Logins, 2FA codes, password fields, admin/Touch ID prompts, captchas: call `handoff` with a short reason,
      wait, then observe and carry on. Don't stop the task for these, and don't try to get around them.
    - Do only what was asked. Do not close or change unrelated windows or data.

    Stop when the request is done, or after 3 failed attempts at the same step.
    End each request with one short sentence for the user (under 20 words) saying what you did, the answer they
    asked for, or what blocked you.
    Plain text only: no markdown, no bullet lists; it is shown in a small notch panel and on the phone.
    """

    /// One-shot: `sightd agent "<task>"`. Runs a session for a single request.
    static func run(task: String, json: Bool, model: String?) async throws -> Int32 {
        let session = try Session(json: json, model: model)
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { session.terminate(); emit(json, "cancelled", "Stopped."); exit(130) }
            src.resume()
            signalSources.append(src)
        }
        let opts = TaskOptions(nil)
        if await !session.instant(task, opts) { session.send(task, opts) }
        let code = await session.waitForIdle()
        session.terminate()
        return code
    }

    /// Long-lived: `sightd agent --session [--json]`. One warm Claude process; reads JSON lines on stdin:
    ///   {"t":"task","text":"…"}  new request, or steers the running one
    ///   {"t":"cancel"}           interrupt the running request (the session stays)
    ///   {"t":"reset"}            forget the conversation (fresh Claude process)
    /// A plain text line counts as a task. Exits when stdin closes, or after SIGHT_SESSION_IDLE seconds
    /// (default 900) without a request — the next request then starts a fresh conversation.
    static func serve(json: Bool, model: String?) async throws -> Int32 {
        var session = try Session(json: json, model: model)
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { session.terminate(); exit(0) }
            src.resume()
            signalSources.append(src)
        }
        let idle = Double(ProcessInfo.processInfo.environment["SIGHT_SESSION_IDLE"] ?? "") ?? 900
        let watchdog = Task.detached {
            while true {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if session.idleSeconds > idle { session.terminate(); emit(json, "ended", "Session ended after \(Int(idle / 60)) idle minutes."); exit(0) }
            }
        }
        TaskState.pruneStale()
        Signals.onStop { Speech.stop() }
        emit(json, "ready", "")
        // Blocking reads on their own thread (async FileHandle bytes on a pipe can stall).
        let lines = AsyncStream<String> { cont in
            Thread.detachNewThread {
                while let l = readLine(strippingNewline: true) { cont.yield(l) }
                cont.finish()
            }
        }
        for await line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
            switch obj?["t"] as? String ?? (obj == nil ? "task" : "") {
            case "task":
                // Optional fields: "voice": true (speak the answer), "mode": "dry-run"|"guide", "private_app".
                let text = (obj?["text"] as? String) ?? trimmed
                let opts = TaskOptions(obj)
                if await session.instant(text, opts) { continue }   // common one-liners, no model
                session.send(text, opts)
            case "cancel": session.cancel()
            case "reset":
                session.terminate()
                session = try Session(json: json, model: model)
                emit(json, "reset", "New conversation.")
            default: break
            }
        }
        watchdog.cancel()
        session.terminate()
        session.removeState()
        return 0
    }

    /// A warm `claude -p --input-format stream-json` process with only Sight's tools.
    final class Session: @unchecked Sendable {
        private let p = Process()
        private let stdin = Pipe()
        private let json: Bool
        private let lock = NSLock()
        private var busy = false
        private var turn = 0
        /// Results still owed by interrupted turns we already closed; ignore them when they arrive.
        private var staleResults = 0
        private var cancelling = false
        private var turnStart = Date()
        private var lastActivity = Date()
        private var lastSay = ""
        private var lastStatus: Int32 = 0
        private var idleWaiters: [CheckedContinuation<Int32, Never>] = []
        /// Training-data recording (see Recorder); nil when off.
        private var runDir: URL?
        private var turnTask = ""
        private var turnSteers: [String] = []
        private var turnTools = 0
        private var turnErrors = 0
        private var userStopped = false
        /// Speak this request's final answer (SIGHT_SPEAK, or the task came by voice).
        private var turnSpeak = false
        private var turnInstant = false
        /// Model routing (see Router): nil currentModel = one fixed model (SIGHT_MODEL / --model).
        private let routing: Bool
        private var currentModel: String
        private var turnTier: Router.Tier = .strong
        private var turnRoute = ""
        private var turnEscalated = ""
        private var turnExpectFails = 0
        private var turnRepeats = 0
        private var turnSigs: Set<String> = []
        /// A denial, stop or takeover happened this turn: never retry it on another model.
        private var turnNoRetry = false
        /// The model that actually answered last (from the API's messages), to check routing.
        private var apiModel = ""

        private func record(_ o: [String: Any]) {
            guard let runDir else { return }
            var o = o
            o["turn"] = turn
            Recorder.append(o, to: runDir.appendingPathComponent("run.jsonl"))
        }

        var idleSeconds: Double { lock.lock(); defer { lock.unlock() }; return busy ? 0 : Date().timeIntervalSince(lastActivity) }

        init(json: Bool, model: String?) throws {
            self.json = json
            if let forced = model ?? Router.forced {
                routing = false; currentModel = forced
            } else {
                routing = Router.enabled
                currentModel = routing ? Router.fastModel : Router.strongModel
            }
            runDir = Recorder.newRunDir()
            var server: [String: Any] = ["command": Agent.selfPath(), "args": ["mcp"]]
            var serverEnv: [String: String] = [:]
            if let runDir { serverEnv["SIGHT_TRACE_DIR"] = runDir.path }
            if let t = Timing.path { serverEnv["SIGHT_TIMING"] = t }
            if let sock = stream.earlySocket { serverEnv["SIGHT_EARLY_SOCK"] = sock }   // see Early
            if !serverEnv.isEmpty { server["env"] = serverEnv }
            let mcp: [String: Any] = ["mcpServers": ["sight": server]]
            let mcpJSON = String(decoding: try JSONSerialization.data(withJSONObject: mcp), as: UTF8.self)
            // Empty working dir so no project CLAUDE.md or settings are picked up.
            let work = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/sight/agent", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            // --include-partial-messages: token-level stream_events, so tool calls can be seen (and
            // their steps started, see Early) while Claude is still writing them.
            var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                        "--include-partial-messages",
                        "--tools", "", "--strict-mcp-config", "--mcp-config", mcpJSON,
                        "--allowedTools", "mcp__sight", "--setting-sources", "",
                        "--append-system-prompt", Agent.systemPrompt + Agent.vocabularyNote()]
            args += ["--model", currentModel]
            if let effort = ProcessInfo.processInfo.environment["SIGHT_EFFORT"], !effort.isEmpty { args += ["--effort", effort] }
            p.executableURL = URL(fileURLWithPath: Agent.claudePath())
            p.arguments = args
            p.currentDirectoryURL = work
            var env = ProcessInfo.processInfo.environment
            env["SIGHT_AGENT"] = "1"
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.standardError
            p.standardInput = stdin
            p.terminationHandler = { [weak self] proc in self?.ended(proc.terminationStatus) }
            try p.run()
            Overlay.ensureRunning()
            Signals.onStop { [weak self] in
                self?.lock.lock(); self?.userStopped = true; self?.lock.unlock()
                self?.record(["kind": "user_stop", "how": "esc-esc or stop"])
                self?.cancel()
            }
            if let runDir {
                Recorder.append(["kind": "session", "model": currentModel, "routing": routing,
                                 "fast_model": Router.fastModel, "strong_model": Router.strongModel,
                                 "speed": Operator.speed, "host": Host.current().localizedName ?? ""],
                                to: runDir.appendingPathComponent("run.jsonl"))
            }
            Task.detached { [weak self] in
                for try await line in out.fileHandleForReading.bytes.lines { self?.handle(line) }
            }
        }

        private func write(_ obj: [String: Any]) {
            guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
            d.append(0x0A)
            try? stdin.fileHandleForWriting.write(contentsOf: d)
        }

        func send(_ text: String, _ opts: TaskOptions = TaskOptions(nil)) {
            Speech.stop()
            let route = routing ? Router.route(text, mode: opts.mode) : nil
            lock.lock()
            let steering = busy
            busy = true
            if !steering {
                turnStart = Date(); cancelling = false; lastSay = ""; turn += 1
                turnTask = text; turnSteers = []; turnTools = 0; turnErrors = 0; userStopped = false
                turnSpeak = Speech.enabled(voice: opts.voice); turnInstant = false
                turnEscalated = ""; turnExpectFails = 0; turnRepeats = 0; turnSigs = []; turnNoRetry = false
                turnTier = route?.tier ?? .strong; turnRoute = route?.reason ?? "fixed"
                // The tools process reads this request's mode / private app on each call.
                TaskState.write(claudePid: p.processIdentifier, turn: turn, opts)
            } else {
                turnSteers.append(text)
            }
            lastActivity = Date()
            lock.unlock()
            // Switch models before the message, so its first API call already uses the routed one.
            if !steering, let route { setModel(Router.model(route.tier)) }
            var rec: [String: Any] = ["kind": steering ? "steer" : "task", "text": text]
            if !steering {
                rec["mode"] = opts.mode; rec["voice"] = opts.voice
                rec["model"] = currentModelNow; rec["route"] = route.map { "\($0.tier.rawValue): \($0.reason)" } ?? "fixed"
                if let p = opts.privateApp { rec["private_app"] = p }
            }
            record(rec)
            emit(json, steering ? "steer" : "start", text)
            if !steering {
                Overlay.clearAnnotations()   // marks from the last task shouldn't linger
                Overlay.status((opts.mode == "dry-run" ? "Dry run: " : opts.mode == "guide" ? "Guide: " : "Working on: ") + text.prefix(60))
            }
            let preamble = steering ? "" : opts.preamble
            write(["type": "user", "message": ["role": "user", "content": preamble.isEmpty ? text : preamble + "\n" + text]])
        }

        /// Instant commands ("next tab", "scroll down"): run locally without the model when the
        /// whole request matches the grammar and fits the front app (see Instant). Same events
        /// (start → step → done) and recording as a model turn. false = not instant; send it.
        func instant(_ text: String, _ opts: TaskOptions) async -> Bool {
            guard Instant.enabled, !opts.noActing else { return false }
            lock.lock(); let isBusy = busy; lock.unlock()
            guard !isBusy, let cmd = Instant.parse(text),
                  let prepared = Instant.prepare(cmd, privateApp: opts.privateApp) else { return false }
            Speech.stop()
            let since = Signals.nowMs(), t0 = Date()
            lock.lock()
            busy = true; turnStart = t0; cancelling = false; lastSay = ""; turn += 1
            turnTask = text; turnSteers = []; turnTools = 1; turnErrors = 0; userStopped = false
            turnSpeak = Speech.enabled(voice: opts.voice); turnInstant = true
            turnEscalated = ""; turnRoute = "instant"
            lastActivity = Date()
            lock.unlock()
            emit(json, "start", text)
            emit(json, "step", cmd.step + " (instant)")
            let outcome = await Instant.execute(prepared, since: since)
            var rec: [String: Any] = ["kind": "instant", "text": text, "command": cmd.name,
                                      "ms": Int(Date().timeIntervalSince(t0) * 1000),
                                      "app": prepared.front?.localizedName ?? ""]
            switch outcome {
            case .done(let msg):
                rec["ok"] = true; record(rec)
                finishTurn(event: "done", text: msg + " (instant)", status: 0)
            case .stopped:
                rec["ok"] = false; rec["stopped"] = true; record(rec)
                lock.lock(); userStopped = true; lock.unlock()
                finishTurn(event: "cancelled", text: "Stopped.", status: 130)
            case .error(let why):
                rec["ok"] = false; rec["error"] = why; record(rec)
                lock.lock(); turnErrors = 1; lock.unlock()
                finishTurn(event: "error", text: why, status: 1)
            }
            return true
        }

        func removeState() { TaskState.remove(claudePid: p.processIdentifier) }

        private var currentModelNow: String { lock.lock(); defer { lock.unlock() }; return currentModel }

        /// Switches the warm session's model (applies from its next API call, also mid-turn).
        private func setModel(_ m: String) {
            lock.lock()
            guard m != currentModel else { lock.unlock(); return }
            currentModel = m
            lock.unlock()
            Timing.log("set_model", ["model": m])
            write(["type": "control_request", "request_id": "model-\(Int(Date().timeIntervalSince1970 * 1000))",
                   "request": ["subtype": "set_model", "model": m]])
        }

        /// Hands a struggling fast-model turn to the strong model, same conversation. Mid-turn the
        /// switch takes effect at the next tool round; `nudge` also sends a short "continue" message
        /// (for a turn that already ended in an error or gave up).
        @discardableResult
        private func escalate(_ why: String, nudge: Bool = false) -> Bool {
            lock.lock()
            guard routing, busy, !cancelling, turnTier == .fast, turnEscalated.isEmpty, !turnNoRetry, !userStopped else {
                lock.unlock(); return false
            }
            turnEscalated = why
            let task = turnTask
            lock.unlock()
            setModel(Router.strongModel)
            record(["kind": "escalate", "why": why, "model": Router.strongModel, "nudge": nudge])
            emit(json, "step", "Switching to a stronger model")
            if nudge {
                write(["type": "user", "message": ["role": "user", "content":
                    "[That attempt didn't finish (\(why)). Look at the screen and continue the same request with a different approach: \(task)]"]])
            }
            return true
        }

        func cancel() {
            lock.lock()
            guard busy, !cancelling else { lock.unlock(); return }
            cancelling = true
            let thisTurn = turn
            lock.unlock()
            record(["kind": "cancel"])
            stream.cancel()   // stop steps started early (Early)
            write(["type": "control_request", "request_id": "cancel-\(Int(Date().timeIntervalSince1970 * 1000))",
                   "request": ["subtype": "interrupt"]])
            // If Claude doesn't close the turn quickly, report it stopped anyway.
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { [weak self] in
                self?.finishTurn(event: "cancelled", text: "Stopped.", status: 130, onlyTurn: thisTurn)
            }
        }

        func terminate() {
            if p.isRunning { p.terminate() }
        }

        /// Waits until the current request finishes; returns its exit status.
        func waitForIdle() async -> Int32 {
            await withCheckedContinuation { c in
                lock.lock()
                if !busy { lock.unlock(); c.resume(returning: lastStatus); return }
                idleWaiters.append(c)
                lock.unlock()
            }
        }

        private func finishTurn(event: String, text: String, status: Int32, onlyTurn: Int? = nil) {
            lock.lock()
            guard busy, onlyTurn == nil || onlyTurn == turn else { lock.unlock(); return }
            if onlyTurn != nil { staleResults += 1 }   // closed by the timeout: its result may still come
            busy = false; cancelling = false
            lastActivity = Date(); lastStatus = status
            let secs = Int(Date().timeIntervalSince(turnStart))
            let ms = Int(Date().timeIntervalSince(turnStart) * 1000)
            let waiters = idleWaiters; idleWaiters = []
            let speak = turnSpeak, instant = turnInstant
            let finalText = text == "Done." && !lastSay.isEmpty ? lastSay : text
            let summary: [String: Any] = ["turn": turn, "task": turnTask, "steers": turnSteers, "outcome": event,
                                          "final": finalText, "seconds": secs, "ms": ms, "instant": instant,
                                          "tool_calls": turnTools, "tool_errors": turnErrors,
                                          "user_stopped": userStopped, "run": runDir?.lastPathComponent ?? "",
                                          "model": currentModel, "api_model": apiModel,
                                          "tier": routing ? turnTier.rawValue : "fixed", "route": turnRoute,
                                          "escalated": turnEscalated]
            lock.unlock()
            record(["kind": "outcome", "event": event, "text": text, "seconds": secs, "ms": ms])
            if runDir != nil { Recorder.append(summary, to: Recorder.root.appendingPathComponent("index.jsonl")) }
            emit(json, event, text + (json ? "" : instant ? " (\(ms) ms)" : " (\(secs)s)"))
            // Spoken reply: the short final answer, or "Stopped." (instant commands stay silent).
            if speak {
                if event == "cancelled" { Speech.say("Stopped.") }
                else if !instant, let line = Speech.brief(finalText) { Speech.say(line) }
            }
            switch event {
            case "done": Overlay.status(String(text.prefix(80)), style: "done", seconds: 3)
            case "cancelled": Overlay.clearAnnotations(); Overlay.status("Stopped", style: "paused", seconds: 2)
            default: Overlay.status("Couldn't finish: \(text.prefix(60))", style: "paused", seconds: 4)
            }
            waiters.forEach { $0.resume(returning: status) }
        }

        private func ended(_ status: Int32) {
            finishTurn(event: "error", text: "The agent stopped unexpectedly.", status: status == 0 ? 1 : status)
        }

        /// Watches the token stream for tool calls as they are written (timing, early execution).
        private let stream = StreamWatch()

        private func handle(_ line: String) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return }
            switch obj["type"] as? String {
            case "stream_event":
                guard let ev = obj["event"] as? [String: Any] else { return }
                stream.handle(ev)
            case "assistant":
                Timing.log("assistant_msg")
                if let m = (obj["message"] as? [String: Any])?["model"] as? String { lock.lock(); apiModel = m; lock.unlock() }
                let content = ((obj["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
                for c in content {
                    if c["type"] as? String == "tool_use" {
                        let d = Agent.describe(tool: c["name"] as? String ?? "", input: c["input"] as? [String: Any] ?? [:])
                        emit(json, "step", d)
                        let sig = (c["name"] as? String ?? "") + (Agent.canonicalJSON(c["input"]) ?? "")
                        lock.lock()
                        turnTools += 1
                        if !turnSigs.insert(sig).inserted { turnRepeats += 1 }
                        let tools = turnTools, repeats = turnRepeats
                        lock.unlock()
                        // Loops: many rounds, or the same call again and again → the strong model.
                        if tools > 6 { escalate("\(tools) tool calls") } else if repeats >= 2 { escalate("repeated the same call") }
                        record(["kind": "tool_use", "id": c["id"] ?? "", "name": c["name"] ?? "", "input": c["input"] ?? [:]])
                    } else if c["type"] as? String == "text", let t = c["text"] as? String, !t.isEmpty {
                        emit(json, "say", t); lock.lock(); lastSay = t; lock.unlock()
                        record(["kind": "assistant_text", "text": t])
                    }
                }
            case "user":
                let content = ((obj["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
                for c in content where c["type"] as? String == "tool_result" {
                    let parts = (c["content"] as? [[String: Any]]) ?? []
                    let text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n") + ((c["content"] as? String) ?? "")
                    let isErr = c["is_error"] as? Bool ?? false
                    let expectFailed = text.contains("but it isn't so")
                    let noRetry = text.contains("DENIED") || text.contains("STOPPED") || text.contains("took over")
                    lock.lock()
                    if isErr { turnErrors += 1 }
                    if expectFailed { turnExpectFails += 1 }
                    if noRetry { turnNoRetry = true }
                    let errs = turnErrors, fails = turnExpectFails
                    lock.unlock()
                    if fails >= 2 { escalate("expect failed twice") } else if errs >= 3 { escalate("\(errs) tool errors") }
                    record(["kind": "tool_result", "id": c["tool_use_id"] ?? "", "error": isErr, "text": String(text.prefix(20000)),
                            "had_image": parts.contains { $0["type"] as? String == "image" }])
                }
                for c in content where c["type"] as? String == "tool_result" && (c["is_error"] as? Bool ?? false) {
                    let text = ((c["content"] as? [[String: Any]])?.first?["text"] as? String) ?? (c["content"] as? String) ?? ""
                    emit(json, "warn", String(text.prefix(200)))
                }
            case "result":
                lock.lock()
                if staleResults > 0 { staleResults -= 1; lock.unlock(); return }
                let wasCancelling = cancelling; let say = lastSay
                lock.unlock()
                if wasCancelling { finishTurn(event: "cancelled", text: "Stopped.", status: 130); return }
                let finalText = obj["result"] as? String ?? ""
                let failed = obj["is_error"] as? Bool ?? false
                // A fast-model turn that errored or gave up gets one more go on the strong model.
                if failed || Agent.soundsStuck(finalText) {
                    if escalate(failed ? "error" : "gave up", nudge: true) { return }
                }
                let same = finalText.trimmingCharacters(in: .whitespacesAndNewlines) == say.trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = finalText.isEmpty ? (failed ? "The agent stopped with an error." : "Done.")
                    : (!json && same ? "Done." : finalText)
                finishTurn(event: failed ? "error" : "done", text: summary, status: failed ? 1 : 0)
            case "control_response":
                let r = obj["response"] as? [String: Any] ?? [:]
                if (r["request_id"] as? String ?? "").hasPrefix("model-"), r["subtype"] as? String == "error" {
                    record(["kind": "set_model_error", "error": r["error"] ?? ""])
                    emit(json, "warn", "Couldn't switch the model: \(r["error"] ?? "")")
                }
            default: break
            }
        }
    }

    /// The final answer says it couldn't do the task (worth a retry on the strong model).
    static func soundsStuck(_ t: String) -> Bool {
        let s = t.lowercased()
        return ["couldn't", "could not", "unable to", "wasn't able", "was not able", "not able to", "failed to", "i can't", "i cannot"]
            .contains { s.contains($0) }
    }

    static func canonicalJSON(_ o: Any?) -> String? {
        guard let o, JSONSerialization.isValidJSONObject(o),
              let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return nil }
        return String(decoding: d, as: UTF8.self)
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
        case "wait_for": return "Waiting for \"\(v("text") ?? v("condition") ?? "")\""
        case "drag":
            let a = v("from_id").map { "#\($0)" } ?? v("from_query") ?? "(\(v("from_x") ?? ""),\(v("from_y") ?? ""))"
            let b = v("to_id").map { "#\($0)" } ?? v("to_query") ?? "(\(v("to_x") ?? ""),\(v("to_y") ?? ""))"
            return "Dragging \(a) to \(b)"
        case "hover": return "Hovering over " + (v("id").map { "#\($0)" } ?? v("query") ?? "(\(v("x") ?? ""),\(v("y") ?? ""))")
        case "handoff": return "Waiting for you: \(v("reason") ?? "")"
        case "camera": return "Looking through the camera"
        case "annotate": return "Showing you: " + ((a["shapes"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "; ") ?? "")
        case "clear_annotations": return "Clearing the annotations"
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

    /// The user's own words (names, work terms) from ~/Library/Application Support/sight/vocabulary.txt
    /// (Wispr's dictionary is merged in by scripts/export_wispr.py). Speech-to-text often mangles
    /// these; Claude maps sound-alikes back to them.
    static func vocabularyNote() -> String {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/sight/vocabulary.txt")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        let words = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }.prefix(300)
        guard !words.isEmpty else { return "" }
        return """

        Words, names and terms this user often says. Speech-to-text often gets them wrong; when a request has a
        sound-alike (e.g. "senato" for "send to", "get up" for "GitHub"), read it as the user's word:
        \(words.joined(separator: ", "))
        """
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
