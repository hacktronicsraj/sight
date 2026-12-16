import AppKit
import Foundation

/// Measuring how long actions wait for the screen to settle.
///   sightd settle-probe [app] [seconds]   print AX notifications, page-loading state and live-screen
///                                         changes of an app as they happen (for tuning)
///   sightd settle-bench <tasks.json> [runs] run scripted tool calls in one warm process and print
///                                         per-step and per-task times (SIGHT_TIMING adds settle detail)
enum SettleBench {
    static func probe(app: String?, seconds: Double) async {
        let running = NSWorkspace.shared.runningApplications
        guard let a = app.flatMap({ n in running.first { $0.localizedName == n } }) ?? NSWorkspace.shared.frontmostApplication else {
            print("no such app"); return
        }
        let pid = a.processIdentifier
        AXWatch.shared.ensure(pid)
        LiveScreen.shared.watch(nil)
        let t0 = AXWatch.now()
        print("probing \(a.localizedName ?? "?") pid \(pid) for \(seconds)s; browser=\(AXWatch.isBrowser(pid))")
        var lastLoading: Bool?? = .none
        var lastAX = t0, lastPx = 0.0
        while AXWatch.now() - t0 < seconds {
            let ax = AXWatch.shared.activity(pid: pid, since: lastAX)
            if ax.count > 0 {
                print(String(format: "%6.0f ms  ax ×%d %@", (ax.last! - t0) * 1000, ax.count, ax.names.sorted().joined(separator: ",")))
                lastAX = ax.last!
            }
            let px = LiveScreen.shared.activity(since: lastPx, maskNew: ProcessInfo.processInfo.environment["PROBE_MASK"] == "1")
            if let l = px.last, l > lastPx {
                print(String(format: "%6.0f ms  px cells %d (masked %d)", (l - t0) * 1000, px.cells, px.masked))
                lastPx = l
            }
            if AXWatch.isBrowser(pid) {
                let l = AXWatch.shared.pageLoading(pid: pid)
                if lastLoading == nil || lastLoading! != l {
                    print(String(format: "%6.0f ms  loading=%@", (AXWatch.now() - t0) * 1000, l.map { "\($0)" } ?? "?"))
                    lastLoading = .some(l)
                }
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    /// tasks.json: [{"name": "...", "setup": [tool calls], "steps": [tool calls], "verify": {...}}]
    /// A tool call is {"tool": ..., args...}; "label": "7" on a click resolves to the id of the element
    /// with that exact name in the latest observe. verify: {"ax_text": "84"} (exact AX name/value in
    /// the front window, checked at once after the last step, no waiting).
    static func bench(file: String, runs: Int, pipeline: Pipeline) async throws {
        guard let data = FileManager.default.contents(atPath: file),
              let tasks = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw SightError("bad tasks file") }
        let op = Operator(pipeline: pipeline)
        setenv("SIGHT_AUTO_CONFIRM", "1", 0)
        _ = try await op.observe(filter: nil)
        for _ in 0..<40 where !LiveScreen.shared.running { try await Task.sleep(nanoseconds: 100_000_000) }
        print("live screen running: \(LiveScreen.shared.running); settle mode: \(LiveScreen.mode)")
        for task in tasks {
            let name = task["name"] as? String ?? "task"
            var totals: [Double] = [], oks = 0
            for r in 0..<runs {
                var lastObserve = ""
                func run(_ call: [String: Any]) async throws -> (String, Double, Bool) {
                    var a = call
                    let tool = a.removeValue(forKey: "tool") as? String ?? ""
                    if let label = a.removeValue(forKey: "label") as? String {
                        let alts = label.split(separator: "|").map(String.init)
                        if let id = alts.lazy.compactMap({ idFor($0, in: lastObserve) }).first { a["id"] = id } else { a["query"] = alts[0] }
                    }
                    if let want = a.removeValue(forKey: "if_title") as? String, !verify(["title": want]).0 { return ("skipped", 0, false) }
                    if let u = a["url"] as? String, u.hasPrefix("~/") { a["url"] = (u as NSString).expandingTildeInPath }
                    if tool == "sleep" { try await Task.sleep(nanoseconds: UInt64((a["s"] as? Double ?? 0.5) * 1e9)); return ("slept", 0, false) }
                    op.callStartMs = Signals.nowMs()
                    let t = Date()
                    Timing.log("bench_step", ["task": name, "tool": tool])
                    let res = try await MCP.call(tool, a, op)
                    let ms = Date().timeIntervalSince(t) * 1000
                    Timing.log("bench_step_done", ["task": name, "tool": tool, "ms_taken": Int(ms)])
                    if tool == "observe" || tool == "steps" { lastObserve = res.text }
                    return (res.text, ms, res.isError)
                }
                for c in task["setup"] as? [[String: Any]] ?? [] { _ = try await run(c) }
                Timing.log("bench_task", ["task": name, "run": r])
                let t0 = Date()
                var lines: [String] = []
                for c in task["steps"] as? [[String: Any]] ?? [] {
                    let (text, ms, err) = try await run(c)
                    lines.append(String(format: "   %5.0f ms %@ %@%@", ms, c["tool"] as? String ?? "", (c["label"] as? String).map { "\"\($0)\" " } ?? "",
                                        err ? "ERROR " + String(text.prefix(160)) : String(text.split(separator: "\n").first?.prefix(140) ?? "")))
                }
                let total = Date().timeIntervalSince(t0) * 1000
                var ok = true, how = ""
                if let v = task["verify"] as? [String: Any] {
                    (ok, how) = verify(v)
                    if !ok, ProcessInfo.processInfo.environment["BENCH_RECHECK"] != "0" {   // too early, or wrong?
                        try await Task.sleep(nanoseconds: 3_000_000_000)
                        let (later, h2) = verify(v)
                        how += later ? " — but OK 3 s later (returned too early)" : " — still failing 3 s later: \(h2)"
                    }
                }
                for c in task["teardown"] as? [[String: Any]] ?? [] { _ = try await run(c) }
                Timing.log("bench_task_done", ["task": name, "run": r, "ms_taken": Int(total), "ok": ok])
                totals.append(total); if ok { oks += 1 }
                print("\(name) run \(r + 1): \(Int(total)) ms \(ok ? "OK" : "FAIL") \(how)")
                if ProcessInfo.processInfo.environment["BENCH_VERBOSE"] == "1" { lines.forEach { print($0) } }
            }
            let s = totals.sorted()
            print(String(format: "== %@: median %.0f ms, p90 %.0f ms, ok %d/%d", name, s[s.count / 2], s[min(s.count - 1, Int(Double(s.count) * 0.9))], oks, runs))
        }
    }

    /// All checks in `v` must hold, read from the front window at once (no waiting).
    static func verify(_ v: [String: Any]) -> (Bool, String) {
        let nodes = v["ax_text"] != nil || v["ax_contains"] != nil ? AX.frontmostWindow(maxNodes: 6000).nodes : []
        func texts(_ n: AXNode) -> [String] { [n.title, n.label, n.value].compactMap { $0?.replacingOccurrences(of: "\u{200E}", with: "") } }
        var ok = true, how: [String] = []
        if let want = v["ax_text"] as? String {
            let hit = nodes.contains { texts($0).contains(want) }
            ok = ok && hit; how.append(hit ? "found \"\(want)\"" : "MISSING \"\(want)\"")
        }
        if let want = v["ax_contains"] as? String {
            let n = nodes.filter { texts($0).contains { $0.localizedCaseInsensitiveContains(want) } }.count
            let need = v["min"] as? Int ?? 1
            ok = ok && n >= need; how.append("\(n)× \"\(want)\" (need \(need))")
        }
        if let want = v["title"] as? String {
            let title = NSWorkspace.shared.frontmostApplication.flatMap { app -> String? in
                let el = AXUIElementCreateApplication(app.processIdentifier)
                guard let w: AXUIElement = AXWatch.attr(el, kAXFocusedWindowAttribute) else { return nil }
                return AXWatch.attr(w, kAXTitleAttribute)
            } ?? ""
            let hit = title.localizedCaseInsensitiveContains(want)
            ok = ok && hit; how.append("title \"\(title.prefix(40))\"")
        }
        return (ok, how.joined(separator: "; "))
    }

    /// Id of the element named exactly `label` in an observe listing (`[12] button "7" @(…)`).
    static func idFor(_ label: String, in observe: String) -> Int? {
        for line in observe.split(separator: "\n") {
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]"), let id = Int(line[line.index(after: line.startIndex)..<close]) else { continue }
            // "combobox:Search" = that role and name
            let parts = label.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2, line.contains("] \(parts[0]) \"\(parts[1])\"") { return id }
            if parts.count == 1, line.contains(" \"\(label)\" ") { return id }
        }
        return nil
    }
}
