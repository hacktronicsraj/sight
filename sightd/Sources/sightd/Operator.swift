import AppKit
import Carbon.HIToolbox
import Foundation

/// Agent-facing tools: look at the screen, act on it, with a risk gate.
/// Output is compact text (not JSON) to keep the planner's token use low. Elements get
/// numeric ids that stay valid until the next `observe`, so the planner can say "click 12".
final class Operator {
    let pipeline: Pipeline
    private var lastElements: [Int: Located] = [:]
    private var lastApp = ""
    private var lastFrame: Frame?
    /// Stable ids: the same element (role, name, place) keeps its number across observes
    /// within one app, so a filtered observe never renumbers what the planner already saw.
    private var idRegistry: [String: Int] = [:]
    private var nextID = 1
    private var registryApp = ""

    private func stableID(_ e: Located, app: String) -> Int {
        if app != registryApp { registryApp = app; idRegistry = [:]; nextID = 1 }
        let key = "\(e.role ?? "")|\(e.text.prefix(60))|\(Int(e.box.midX / 12))|\(Int(e.box.midY / 12))"
        if let id = idRegistry[key] { return id }
        defer { nextID += 1 }
        idRegistry[key] = nextID
        return nextID
    }
    /// Icon labels from the vision model, by element id (cleared on each observe).
    private var iconNames: [Int: String] = [:]

    // Learned app knowledge (AppMap.swift, Landmarks.swift): what was already shown this task,
    // and a find that fell back to a screenshot (the next click names that element).
    private var menuShown = Set<String>()
    private var notesShown = Set<String>()
    private var knowledgeTurn = -1
    private var pendingAlias: (query: String, bundle: String, at: Date)?
    private var lastSite: String?

    init(pipeline: Pipeline) { self.pipeline = pipeline }

    /// Label of an element from the latest observe (Early uses it to skip risky clicks).
    func label(forID id: Int) -> String? { lastElements[id]?.text }

    struct Result {
        var text: String
        var imagePNGBase64: String? = nil
        var isError = false
    }

    // MARK: look

    func observe(filter: String?, icons: Bool = false, maxElements: Int = 120, maxText: Int = 60) async throws -> Result {
        let s = try await freshSnapshot()
        let wb = s.frame.bounds
        LiveScreen.shared.watch(CGRect(x: wb.x, y: wb.y, width: wb.w, height: wb.h))
        let ctx = pipeline.context(s)
        lastApp = s.frame.app
        lastFrame = s.frame
        iconNames = [:]
        let f = s.frame.bounds
        var els = ctx.elements.filter { e in
            let interactive = e.role.map { Match.interactive.contains($0) } ?? false
            return interactive && f.contains(e.box.midX, e.box.midY) && e.box.w >= 4 && e.box.h >= 4
        }
        els.sort { ($0.box.y.rounded(), $0.box.x) < ($1.box.y.rounded(), $1.box.x) }
        // Window traffic lights that apps leave unlabeled: top-left, small, left to right.
        let lights = els.indices.filter { i in
            let b = els[i].box
            return els[i].text.isEmpty && b.w <= 20 && b.h <= 20 && b.midX - f.x < 90 && b.midY - f.y < 60
        }.sorted { els[$0].box.x < els[$1].box.x }
        if lights.count >= 2 {
            for (k, i) in lights.prefix(3).enumerated() { els[i].text = ["close window", "minimize window", "full screen"][k] }
        }
        // Unnamed icon buttons: label them with the local vision model when asked
        // (explicitly, or by find's fallback).
        if icons {
            let unnamed = els.enumerated().filter { $0.element.text.isEmpty }.map { (id: $0.offset, box: $0.element.box) }
            if !unnamed.isEmpty {
                let names = await Icons.label(unnamed, frame: s.frame, app: s.frame.app, vlm: pipeline.vlm)
                for (i, n) in names { els[i].text = n; els[i].source = "icon" }
            }
        }
        // Browser tab strip: listed compactly on its own line (titles come straight from AX).
        let tabBoxes = Set(Landmarks.windowTabs(s.ax).map { "\(Int($0.x))|\(Int($0.y))|\(Int($0.w))" })
        func isTab(_ e: Located) -> Bool { (e.role == "AXRadioButton" || e.role == "AXTab") && tabBoxes.contains("\(Int(e.box.x))|\(Int(e.box.y))|\(Int(e.box.w))") }
        if let filter, !filter.isEmpty {
            let wantsTabs = Set(Match.tokens(filter)).isSubset(of: ["tab", "tabs", "strip", "browser"])
            els = els.filter { Match.score(query: filter, name: $0.text, role: $0.role) > 0 || (wantsTabs && isTab($0)) }
        }
        // Drop exact duplicates (same name + role + place).
        var seen = Set<String>()
        els = els.filter { seen.insert("\($0.text)|\($0.role ?? "")|\(Int($0.box.midX / 4))|\(Int($0.box.midY / 4))").inserted }
        let shown = Array(els.prefix(maxElements))
        let appChanged = s.frame.app != registryApp
        let ids = shown.map { stableID($0, app: s.frame.app) }
        // A full observe replaces the set; a filtered one adds to it (earlier ids stay usable).
        if filter == nil || appChanged { lastElements = [:] }
        for (id, e) in zip(ids, shown) { lastElements[id] = e }

        let focused = Privacy.allowsFrontApp ? AX.focusedElement() : nil
        var out = "app: \(s.frame.app) — window: \"\(s.frame.windowTitle ?? "")\" at (\(Int(f.x)),\(Int(f.y))) size \(Int(f.w))x\(Int(f.h))\n"
        if let fe = focused {
            let secure = fe.subrole == "AXSecureTextField"
            out += "focused: \(short(fe.role)) \"\(secure ? "(password field)" : String(fe.name.prefix(60)))\"\n"
        }
        if Self.authApps.contains(s.frame.app) || IsSecureEventInputEnabled() {
            out += "note: a password / system authentication prompt is active; only the user can complete it. Use handoff.\n"
        }
        out += knowledgeHeader(s, filter: filter)
        let tabIdx = shown.indices.filter { isTab(shown[$0]) }
        if !tabIdx.isEmpty {
            let sel = Dictionary(Landmarks.windowTabs(s.ax).map { ("\(Int($0.x))|\(Int($0.y))", Landmarks.isSelected($0.element)) }, uniquingKeysWith: { $0 || $1 })
            let list = tabIdx.prefix(40).map { i -> String in
                let e = shown[i], cur = sel["\(Int(e.box.x))|\(Int(e.box.y))"] == true
                return "[\(ids[i])]\(cur ? "*" : "") \"\(e.text.prefix(60))\""
            }
            out += "tabs (\(tabIdx.count), left to right; * = current; click an id to switch): " + list.joined(separator: " · ") + "\n"
        }
        out += "elements (\(shown.count - tabIdx.count) of \(els.count - tabIdx.count)\(filter.map { ", filter '\($0)'" } ?? "")) — id role \"name\" @center:\n"
        let tabSet = Set(tabIdx)
        for (i, e) in shown.enumerated() where !tabSet.contains(i) {
            let id = ids[i]
            let name = e.text.isEmpty ? "(no label)" : e.source == "icon" ? "icon(guess):\"\(e.text.prefix(40))\"" : "\"\(e.text.prefix(70))\""
            let val = e.value.map { " = \"\($0.prefix(120))\"" } ?? ""
            out += "[\(id)] \(short(e.role)) \(name)\(val) @(\(Int(e.box.midX)),\(Int(e.box.midY)))\n"
        }
        let unlabeled = shown.filter { $0.text.isEmpty }.count
        if unlabeled > 0 {
            out += "(\(unlabeled) element(s) have no label: observe with icons=true to name them locally, or screenshot with marks=true to see them)\n"
        }
        if filter == nil {
            // OCR text not already covered by element names.
            let names = Set(shown.map { $0.text.lowercased() })
            let lines = s.ocr.filter { !names.contains($0.text.lowercased()) && $0.text.count > 1 }
                .sorted { ($0.box.y.rounded(), $0.box.x) < ($1.box.y.rounded(), $1.box.x) }
            out += "text on screen (\(min(maxText, lines.count)) of \(lines.count)) @left,top:\n"
            for l in lines.prefix(maxText) { out += "  @(\(Int(l.box.x)),\(Int(l.box.y))) \(l.text.prefix(100))\n" }
        }
        return Result(text: out)
    }

    func screenshot(maxSide: Int = 1280, marks: Bool = false) async throws -> Result {
        let s = try await pipeline.snapshot()
        var source = s.frame.image
        if marks, !lastElements.isEmpty {
            let f = s.frame.bounds
            let visible = lastElements.filter { f.contains($0.value.box.midX, $0.value.box.midY) }
            if let m = Icons.marked(s.frame, visible.map { (id: $0.key, box: $0.value.box) }) { source = m }
        }
        let (img, scale) = Imaging.fit(source, maxSide: maxSide)
        let path = try Imaging.write(img, name: "shot-\(UUID().uuidString.prefix(8)).png")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let f = s.frame.bounds
        let ptPerPx = 1 / (scale * s.frame.scale)
        return Result(text: "screenshot of \(s.frame.app) window. Image pixel (px,py) → screen point (\(Int(f.x)) + px*\(String(format: "%.3f", ptPerPx)), \(Int(f.y)) + py*\(String(format: "%.3f", ptPerPx))). \(marks ? "Pink numbered boxes are element ids from the last observe: click by id." : "Prefer element ids from observe for clicking.")",
                      imagePNGBase64: data.base64EncodedString())
    }

    /// A still from the camera, as an image for the planner (and a local answer if asked).
    func camera(question: String?) async throws -> Result {
        let img = try await Camera.still()
        let (small, _) = Imaging.fit(img, maxSide: 1024)
        let path = try Imaging.write(small, name: "camera-\(UUID().uuidString.prefix(8)).png")
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        var text = "camera photo attached (the user facing the Mac; it is mirrored like a selfie view)."
        if let q = question, !q.isEmpty, let a = await pipeline.apple.answerFromImage(question: q, image: path, ocr: "") {
            text += " Local model on '\(q)': \(a)"
        }
        return Result(text: text, imagePNGBase64: data.base64EncodedString())
    }

    /// The local vision model takes 7-40 s per question; the planner reads text and images itself
    /// in ~1-2 s. So by default `ask` returns the screen's text plus an image and the planner answers.
    /// SIGHT_LOCAL_VLM=1 brings back the local model.
    static let localVLM = ProcessInfo.processInfo.environment["SIGHT_LOCAL_VLM"] == "1"

    func ask(_ q: String) async throws -> Result {
        if Operator.localVLM {
            let c = try await pipeline.ask(q, in: try await pipeline.snapshot())
            return Result(text: "\(c.answer ?? "(no answer)")  [confidence \(String(format: "%.2f", c.confidence ?? 0))]")
        }
        let text = screenText(try await pipeline.snapshot())
        var shot = try await screenshot(maxSide: 1280)
        shot.text = "Answer \"\(q.prefix(200))\" yourself from the window's text below and the image.\n" + text
        return shot
    }

    func find(_ q: String) async throws -> Result {
        // Fast path: learned landmarks and AX labels on the live tree (no capture, no OCR).
        if let (hit, app) = quickResolve(q), let el = hit.node.element {
            let n = hit.node
            let id = max(nextID, (lastElements.keys.max() ?? 0) + 1); nextID = id + 1
            let label = n.name
            lastElements[id] = Located(text: label, role: n.role, box: Box(x: n.x, y: n.y, w: n.w, h: n.h), source: "ax", axElement: el)
            lastApp = app.name
            return Result(text: "[\(id)] \(short(n.role)) \"\(label.prefix(70))\" @(\(Int(n.x + n.w / 2)),\(Int(n.y + n.h / 2))) via \(hit.how) (live accessibility tree)")
        }
        let c = try await pipeline.locate(q, in: try await pipeline.snapshot(), useVLM: Operator.localVLM)
        if c.target == nil || (c.target?.confidence ?? 0) < 0.6, !Operator.localVLM {
            // Not found by label: a marked screenshot lets the planner pick it (fast; no local model).
            // The element the planner clicks next gets this query as a learned name.
            if let app = AppRef.front() { pendingAlias = (q, app.bundle, Date()) }
            _ = try await observe(filter: nil)
            var shot = try await screenshot(marks: true)
            shot.text = "No element matches '\(q)' by name. Pick the right numbered box in this image and click its id, or click by x,y.\n" + shot.text
            return shot
        }
        if c.target == nil || (c.target?.confidence ?? 0) < 0.6 {
            // Unsure: name the unlabeled icons locally and try matching those.
            let o = try await observe(filter: q, icons: true)
            if let best = lastElements.max(by: { Match.score(query: q, name: $0.value.text, role: $0.value.role) < Match.score(query: q, name: $1.value.text, role: $1.value.role) }),
               Match.score(query: q, name: best.value.text, role: best.value.role) >= 0.6 {
                return Result(text: "[\(best.key)] \"\(best.value.text.prefix(70))\" @(\(Int(best.value.box.midX)),\(Int(best.value.box.midY))) via \(best.value.source)")
            }
            // Still unsure: hand the planner a marked screenshot to pick from.
            _ = try await observe(filter: nil)
            var shot = try await screenshot(marks: true)
            shot.text = "Not sure where '\(q)' is (local match \(String(format: "%.2f", c.target?.confidence ?? 0))). Pick the right numbered box in this image and click its id.\n" + shot.text
            _ = o
            return shot
        }
        guard let t = c.target else { return Result(text: "not found: \(q)") }
        let id = max(nextID, (lastElements.keys.max() ?? 0) + 1); nextID = id + 1
        lastElements[id] = Located(text: t.label, role: nil, box: t.box, source: t.source, axElement: t.source == "ax" ? t.axElement : nil)
        return Result(text: "[\(id)] \"\(t.label.prefix(70))\" @(\(Int(t.x)),\(Int(t.y))) confidence \(String(format: "%.2f", t.confidence)) via \(t.source)")
    }

    func waitFor(_ text: String, timeout: Double) async throws -> Result {
        let deadline = Date().addingTimeInterval(min(timeout, 30))
        let smart = LiveScreen.mode == "smart" && !text.isEmpty
        if smart { AXWatch.shared.ensureFront() }
        var lastFull = Date.distantPast
        repeat {
            let seen = Date()
            // Cheap first: the front window's accessibility text, on every change (no capture, no OCR).
            if smart, LiveScreen.shared.running, Privacy.allowsFrontApp, let hit = Self.waitHit(text, in: AXWatch.frontTexts().items) {
                Timing.log("wait_for", ["how": "ax", "ms_taken": Int(Date().timeIntervalSince(deadline.addingTimeInterval(-min(timeout, 30))) * 1000)])
                startPrefetch()
                return Result(text: "found \"\(hit.text.prefix(70))\" @(\(Int(hit.box.midX)),\(Int(hit.box.midY))) in \(frontApp())")
            }
            // Then the full read (accessibility + OCR), at most once a second in smart mode.
            if !smart || !LiveScreen.shared.running || Date().timeIntervalSince(lastFull) >= 1.0 {
                lastFull = Date()
                let s = try await freshSnapshot()
                let all = pipeline.context(s).elements + s.ocr
                if let hit = smart ? Self.waitHit(text, in: all) : all.first(where: { $0.text.localizedCaseInsensitiveContains(text) }) {
                    Timing.log("wait_for", ["how": "snapshot", "ms_taken": Int(Date().timeIntervalSince(deadline.addingTimeInterval(-min(timeout, 30))) * 1000)])
                    return Result(text: "found \"\(hit.text.prefix(70))\" @(\(Int(hit.box.midX)),\(Int(hit.box.midY))) in \(s.frame.app)")
                }
            }
            try checkStopped()
            // Re-check as soon as the screen or the app's accessibility tree changes (or every 0.6 s without a live stream).
            if LiveScreen.shared.running {
                let left = deadline.timeIntervalSinceNow
                if smart { _ = await LiveScreen.shared.nextChangeOrAX(after: seen, pid: NSWorkspace.shared.frontmostApplication?.processIdentifier, timeout: max(0.05, min(0.5, left))) }
                else { _ = await LiveScreen.shared.nextChange(after: seen, timeout: 1.5) }
            } else { try await Task.sleep(nanoseconds: 600_000_000) }
        } while Date() < deadline
        return Result(text: "timed out after \(Int(timeout))s waiting for \"\(text)\"", isError: true)
    }

    /// A wait_for match that means the text is really shown: not text in an editable field (the
    /// address bar holds the URL just typed), nor on-screen text inside one, nor a page or window
    /// title that is still only the URL (a page that hasn't loaded yet).
    static func waitHit(_ text: String, in items: [Located]) -> Located? {
        let editable: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"]
        let fields = items.filter { $0.source == "ax" && editable.contains($0.role ?? "") }.map(\.box)
        return items.first { e in
            guard e.text.localizedCaseInsensitiveContains(text) else { return false }
            if e.source == "ax", editable.contains(e.role ?? "") { return false }
            if e.source != "ax", fields.contains(where: { $0.contains(e.box.midX, e.box.midY) }) { return false }
            if ["AXWebArea", "AXWindow"].contains(e.role ?? ""), Self.looksLikeURL(e.text) { return false }
            return true
        }
    }

    static func looksLikeURL(_ s: String) -> Bool {
        let t = s.split(separator: " ").first.map(String.init) ?? s
        return t.contains("://") || t.range(of: #"^[\w-]+(\.[\w-]+)+(/\S*)?$"#, options: .regularExpression) != nil
    }

    // MARK: live screen

    /// The last screen image the planner was given (for the recorder).
    private(set) var lastImage: CGImage?
    private(set) var lastImageAt = Date.distantPast

    private var prefetch: Task<Pipeline.Snapshot, Error>?
    private var prefetchStarted = Date.distantPast

    /// Prepare the next observe while the planner thinks (only with a live stream to tell
    /// whether it's still current).
    private func startPrefetch() {
        guard LiveScreen.shared.running, prefetch == nil else { return }
        prefetchStarted = Date()
        let p = pipeline
        prefetch = Task { try await p.snapshot() }
    }

    /// The prefetched snapshot if the screen hasn't changed since it was taken; else a new one.
    private func freshSnapshot() async throws -> Pipeline.Snapshot {
        var snap: Pipeline.Snapshot?
        if let t = prefetch {
            prefetch = nil
            if let s = try? await t.value, LiveScreen.shared.running, LiveScreen.shared.lastChange < prefetchStarted { snap = s }
        }
        let s: Pipeline.Snapshot
        if let snap { s = snap } else { s = try await pipeline.snapshot() }
        lastImage = s.frame.image
        lastImageAt = Date()
        return s
    }

    /// Wait for the app to react (screen settles), then prefetch. Returns a note for the planner.
    private func settled(_ t0: Date, atLeast: Double = 0.15, quiet: Double = 0.3, max: Double = 2.5, fallback: Double, kind: String = "") async -> String {
        await settleState(t0, atLeast: atLeast, quiet: quiet, max: max, fallback: fallback, kind: kind).note
    }

    /// Settle after a background (AX) action. The live screen is coarse (a 40×26 grid of the
    /// display), and an AX press shows no pressed-button flash, so a small change (one digit) can
    /// go unseen; the window's accessibility fingerprint is checked too. `before` = digest taken
    /// just before the action.
    private func settleAX(_ t0: Date, window: AXUIElement?, before: Int?, max: Double = 2.5, fallback: Double, kind: String = "press") async -> (note: String, noChange: Bool) {
        var pid: pid_t = 0
        if let window { AXUIElementGetPid(window, &pid) }
        let p: pid_t? = pid > 0 ? pid : nil
        guard LiveScreen.shared.running, let window, let before else {
            return await settleState(t0, max: max, fallback: fallback, pid: p, kind: kind)
        }
        while Date().timeIntervalSince(t0) < 0.6 {
            if LiveScreen.shared.lastChange > t0 { return await settleState(t0, max: max, fallback: fallback, pid: p, kind: kind) }
            if AX.digest(window) != before {
                // The tree changed. The frame may still be on its way (the stream lags ~0.1 s): if it
                // shows up, settle on the screen as usual; if not, the change was too small to see.
                if await LiveScreen.shared.nextChange(after: t0, timeout: 0.15) {
                    return await settleState(t0, max: max, fallback: fallback, pid: p, kind: kind)
                }
                Timing.log("settle", ["kind": kind, "app": AX.appName(window) ?? "?", "mode": "ax-digest", "end": "ax-digest",
                                      "waited_ms": Int(Date().timeIntervalSince(t0) * 1000), "changed": true])
                startPrefetch()
                return ("", false)
            }
            try? await Task.sleep(nanoseconds: LiveScreen.mode == "smart" ? 30_000_000 : 60_000_000)
        }
        return await settleState(t0, max: max, fallback: fallback, pid: p, kind: kind)
    }

    /// Like `settled`, and also whether the live screen saw no change at all (false without a stream).
    private func settleState(_ t0: Date, atLeast: Double = 0.15, quiet: Double = 0.3, max: Double = 2.5, fallback: Double,
                             pid: pid_t? = nil, kind: String = "") async -> (note: String, noChange: Bool) {
        let st = await LiveScreen.shared.settle(since: t0, atLeast: atLeast, quiet: quiet, max: max, fallback: fallback, pid: pid, kind: kind)
        startPrefetch()
        guard LiveScreen.shared.running else { return ("", false) }
        if !st.changed { return (" (no visible change)", true) }
        return (st.settled ? "" : " (screen still changing after \(String(format: "%.1f", st.waited))s)", false)
    }

    /// Screen as compact text for the local decision model.
    func screenText(_ s: Pipeline.Snapshot) -> String {
        let ctx = pipeline.context(s)
        var out = "app: \(s.frame.app); window: \(s.frame.windowTitle ?? "")\n"
        if let f = AX.focusedElement(), f.subrole != "AXSecureTextField" {
            out += "focused: \(short(f.role)) \"\(f.name.prefix(60))\"" + (f.value.map { " = \"\($0.prefix(120))\"" } ?? "") + "\n"
        }
        for e in ctx.elements.prefix(150) where !e.text.isEmpty || e.value != nil {
            out += "\(short(e.role)) \"\(e.text.prefix(60))\"" + (e.value.map { " = \"\($0.prefix(100))\"" } ?? "") + "\n"
        }
        out += "text:\n" + s.ocr.prefix(150).map { String($0.text.prefix(100)) }.joined(separator: "\n")
        return String(out.prefix(9000))
    }

    /// The local decision model: does the screen now show `condition`? Exact quoted text is checked
    /// directly; anything else goes to the on-device Apple model. nil = can't tell (no model).
    func check(_ condition: String) async throws -> (holds: Bool?, how: String) {
        let s = try await freshSnapshot()
        let quoted = Self.quoted(condition)
        if !quoted.isEmpty {
            let hay = (pipeline.context(s).elements.flatMap { [$0.text, $0.value ?? ""] } + s.ocr.map(\.text) + [s.frame.windowTitle ?? ""])
                .joined(separator: "\n").lowercased()
            let missing = quoted.filter { !hay.contains($0.lowercased()) }
            return (missing.isEmpty, missing.isEmpty ? "text found" : "not on screen: \(missing.map { "\"\($0)\"" }.joined(separator: ", "))")
        }
        let apple = pipeline.apple, text = screenText(s)
        if let r = await withDeadline(3, { await apple.holds(condition: condition, screen: text) }) { return (r, "local model") }
        // Apple's model unavailable, refused the page text, or too slow: ask the local vision model about the image.
        let vlm = pipeline.vlm, img = s.overviewPath
        if let r = await withDeadline(6, { try? await vlm.describe(image: img, question: "Answer only yes or no. Does this screen show: \(condition)?", maxTokens: 4) }) {
            let a = r.text.lowercased()
            if a.hasPrefix("yes") { return (true, "local vision model") }
            if a.hasPrefix("no") { return (false, "local vision model") }
        }
        return (nil, "unverified (local models unavailable)")
    }

    static func quoted(_ s: String) -> [String] {
        var out: [String] = []
        for pair in [("\"", "\""), ("'", "'"), ("“", "”"), ("‘", "’")] {
            var rest = Substring(s)
            while let a = rest.range(of: pair.0) {
                let after = rest[a.upperBound...]
                guard let b = after.range(of: pair.1) else { break }
                let q = after[..<b.lowerBound].trimmingCharacters(in: .whitespaces)
                if !q.isEmpty { out.append(q) }
                rest = after[b.upperBound...]
            }
            if !out.isEmpty { break }
        }
        return out
    }

    /// wait_for with a described condition, judged by the local decision model on each screen change.
    func waitUntil(_ condition: String, timeout: Double) async throws -> Result {
        let deadline = Date().addingTimeInterval(min(timeout, 30))
        repeat {
            let seen = Date()
            let (ok, how) = try await check(condition)
            if ok == true { return Result(text: "condition holds (\(how)): \(condition)") }
            if ok == nil { return Result(text: "can't verify '\(condition)' locally (\(how)); observe instead", isError: true) }
            try checkStopped()
            if LiveScreen.shared.running { _ = await LiveScreen.shared.nextChange(after: seen, timeout: max(0.1, min(2, deadline.timeIntervalSinceNow))) }
            else { try await Task.sleep(nanoseconds: 800_000_000) }
        } while Date() < deadline
        return Result(text: "timed out after \(Int(timeout))s; condition not met: \(condition)", isError: true)
    }

    // MARK: act

    /// Set by the MCP server when a tool call starts; a stop request after it aborts the call.
    var callStartMs: UInt64 = Signals.nowMs()

    func checkStopped() throws {
        if Signals.lastStopMs > callStartMs {
            Overlay.status("Stopped", style: "paused", seconds: 2)
            throw SightError("STOPPED by the user (Esc). Stop the task now, do nothing else, and say briefly where you stopped.")
        }
    }

    /// Before every action: honour a stop, wait while the user is using the mouse or keyboard
    /// (they take over just by touching it), then show on screen what is about to happen.
    /// `pointerLane: false` (background lane): the ring still shows, but there is no glide or
    /// pause, since the pointer doesn't move.
    func beforeAction(_ what: String, at p: (Double, Double)? = nil, label: String = "", pointerLane: Bool = true) async throws {
        try checkStopped()
        if Signals.secondsSinceHuman < 1.0 {
            Overlay.status("Paused: you're using the Mac. I'll carry on when you stop.", style: "paused")
            let deadline = Date().addingTimeInterval(45)
            while Signals.secondsSinceHuman < 1.5 {
                try checkStopped()
                if Date() > deadline {
                    Overlay.status("Over to you", style: "paused", seconds: 3)
                    throw SightError("The user took over the mouse/keyboard and is still using it. Stop now and tell them briefly what is left to do.")
                }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        Overlay.status(what)
        guard let p else { return }
        Overlay.point(p.0, p.1, label: String(label.prefix(40)))
        guard pointerLane else { return }
        switch Self.speed {
        case "fast": break
        case "deliberate":
            Actions.glide(to: p, seconds: 0.35)
            try await Task.sleep(nanoseconds: 350_000_000)
        default: try await Task.sleep(nanoseconds: 140_000_000)   // balanced: the ring lands first
        }
    }

    /// SIGHT_SPEED: fast (no pause before acting), balanced (default), deliberate (visible pointer glide).
    static let speed = ProcessInfo.processInfo.environment["SIGHT_SPEED"] ?? "balanced"

    /// SIGHT_LANE: auto (default: act through Accessibility when the target is an AX element, so the
    /// pointer and keyboard stay with the user; pointer fallback), pointer (always the real pointer
    /// and keys), ax (Accessibility only: an error instead of falling back).
    static let lane: String = {
        let v = (ProcessInfo.processInfo.environment["SIGHT_LANE"] ?? "auto").lowercased()
        return ["auto", "pointer", "ax"].contains(v) ? v : "auto"
    }()

    /// target: element id from observe/find, or a description to locate, or explicit x,y.
    /// A successful click on an accessibility element is remembered as a landmark of the app/site.
    func click(id: Int?, query: String?, x: Double?, y: Double?, button: String, count: Int, reason: String?) async throws -> Result {
        let (pt0, label, el) = try await resolveAX(id: id, query: query, x: x, y: y)
        let alias = query ?? pendingAlias.flatMap { p in
            Date().timeIntervalSince(p.at) < 180 && p.bundle == AppRef.front()?.bundle && id != nil ? p.query : nil
        }
        pendingAlias = nil
        let r = try await clickResolved(pt0, label, el, button: button, count: count, reason: reason)
        if !r.isError, let el, let app = AppRef.front(), Privacy.allowsFrontApp, !Risk.messagingApps.contains(app.name) {
            Landmarks.record(el, app: app, label: label, alias: alias, site: lastSite)
        }
        return r
    }

    private func clickResolved(_ pt0: (Double, Double), _ label: String, _ el: AXUIElement?, button: String, count: Int, reason: String?) async throws -> Result {
        // The risk gate comes first, whichever lane runs the click.
        let risky = reason.map({ "\($0)" }) ?? Risk.forClick(label: label, role: nil)
        if let why = risky {
            guard Risk.confirm(title: "Allow this step?", detail: "\(why)\nin \(el.flatMap(AX.appName) ?? frontApp())") else {
                return Result(text: "DENIED by the user: \(why). Do not retry; ask what to do instead or stop.", isError: true)
            }
        }
        let pt = el.flatMap(AX.center) ?? pt0   // where it is now (it may have moved since observe)
        let name = label.isEmpty ? "" : "\"\(label.prefix(60))\" "
        var lead = ""
        if Self.lane != "pointer" {
            // Background lane: only a plain left click on an AX element.
            var why: String? = el == nil ? "not an accessibility element" : button != "left" ? "\(button)-click" : count != 1 ? "\(count)-click" : nil
            if why == nil, let el {
                try await beforeAction("Pressing " + (label.isEmpty ? "" : "\"\(label.prefix(50))\""), at: pt, label: label, pointerLane: false)
                let tw = Date()
                let win = AX.window(of: el), before = win.map { AX.digest($0) }
                let t0 = Date()
                let pressed = AX.press(el)
                log("ax lane: digest \(Int(t0.timeIntervalSince(tw) * 1000)) ms, press \(Int(Date().timeIntervalSince(t0) * 1000)) ms, human idle \(String(format: "%.1f", Signals.secondsSinceHuman)) s")
                switch pressed {
                case .done(let a), .timedOut(let a):
                    let (note, noChange) = await settleAX(t0, window: win, before: before, fallback: 0.5)
                    let done = "pressed \(name)via accessibility (\(a), pointer not moved)"
                    if !noChange { return Result(text: done + note) }
                    // Nothing visible happened. Try the real pointer once, unless that could do a risky thing twice.
                    if Self.lane == "ax" { return Result(text: done + note) }
                    if risky != nil { return Result(text: done + note + "; not retried with the pointer because the step is risky") }
                    lead = done + " but nothing changed; retried with the pointer: "
                case .unsupported(let w): why = w
                case .failed(let a, let code): why = "\(a) failed (\(code))"
                }
            }
            if let why {
                if Self.lane == "ax" {
                    return Result(text: "SIGHT_LANE=ax: can't click \(name)through accessibility (\(why)); nothing was clicked.", isError: true)
                }
                if el != nil { lead = "accessibility not usable (\(why)); " }
            }
        }
        try await beforeAction("Clicking " + (label.isEmpty ? "" : "\"\(label.prefix(50))\""), at: pt, label: label)
        let t0 = Date()
        Actions.click(x: pt.0, y: pt.1, button: button, count: count)
        let note = await settled(t0, fallback: 0.5, kind: "click")
        return Result(text: lead + "clicked \(name)at (\(Int(pt.0)),\(Int(pt.1)))" + note)
    }

    func type(_ text: String, id: Int?, query: String?, submit: Bool, reason: String?) async throws -> Result {
        var target: ((Double, Double), String, AXUIElement?)?
        if id != nil || query != nil { target = try await resolveAX(id: id, query: query, x: nil, y: nil) }
        var lead = ""
        if Self.lane != "pointer" {
            // Background lane: set the field's value. Without a target that's only done in ax mode
            // (the focused field); in auto mode, typing into whatever has focus stays on the keyboard.
            let el: AXUIElement? = target.map { $0.2 } ?? (Self.lane == "ax" ? AX.focusedElement()?.element : nil)
            if let el, AX.canSetText(el) {
                if let r = try await typeViaAX(text, into: el, label: target?.1 ?? "", at: target?.0, submit: submit, reason: reason) { return r }
                lead = "accessibility didn't take the text; typed with the keyboard instead: "
            } else if Self.lane == "ax" {
                return Result(text: "SIGHT_LANE=ax: can't type into \(target.map { "\"\($0.1.prefix(40))\"" } ?? "the focused element") through accessibility (not a settable native text field); nothing was typed.", isError: true)
            }
        }
        if let t = target {
            let (pt0, label, el) = t
            let pt = el.flatMap(AX.center) ?? pt0
            try await beforeAction("Clicking into \"\(label.prefix(40))\"", at: pt, label: label)
            Actions.click(x: pt.0, y: pt.1)
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        let focused = AX.focusedElement()
        if focused?.subrole == "AXSecureTextField" || IsSecureEventInputEnabled() {
            return Result(text: "This is a password/secure field (macOS blocks synthetic typing here and Sight never types secrets). Call handoff with a short reason so the user can fill it in, then continue.", isError: true)
        }
        if let why = reason ?? Risk.forType(focused: focused) {
            guard Risk.confirm(title: "Allow typing?", detail: "\(why)\nin \(frontApp())") else {
                return Result(text: "DENIED by the user: \(why).", isError: true)
            }
        }
        try await beforeAction("Typing \"\(text.prefix(40))\(text.count > 40 ? "…" : "")\"")
        Actions.type(text)
        var note = lead + "typed \(text.count) characters"
        // Read the field back so a dropped or reordered key is visible to the planner.
        try await Task.sleep(nanoseconds: 150_000_000)
        if let f = AX.focusedElement(), f.subrole != "AXSecureTextField", let v = f.value {
            let squash = { (s: String) in s.lowercased().filter { !$0.isWhitespace } }
            if !squash(v).contains(squash(text)) || !v.contains(text) {
                note += "; field now reads \"\(v.suffix(160))\" (check it; fix with cmd+a and type again if wrong)"
            }
        }
        if submit {
            if let why = Risk.forKey("return", app: frontApp()) {
                guard Risk.confirm(title: "Send?", detail: "\(why)\nText: \(text.prefix(300))") else {
                    return Result(text: "typed, but sending was DENIED by the user. The text is still in the field.", isError: true)
                }
            }
            let nav = LiveScreen.mode == "smart" && AXWatch.addressBarFocused()   // Return in the address bar loads a page: wait for it
            let t0 = Date()
            try Actions.key("return")
            note += " and pressed return" + (await settled(t0, max: nav ? 6 : 4, fallback: 0.4, kind: nav ? "navigate" : "return"))
        } else {
            startPrefetch()
        }
        return Result(text: note)
    }

    /// Background typing: focus the field inside its app and append to its value, no key events.
    /// nil = the app didn't take it (or the screen didn't change) and the caller should use the
    /// keyboard; the field is restored first. Same password and risk gates as the keyboard path.
    private func typeViaAX(_ text: String, into el: AXUIElement, label: String, at p: (Double, Double)?,
                           submit: Bool, reason: String?) async throws -> Result? {
        let node = AX.node(el)
        if node?.subrole == "AXSecureTextField" || IsSecureEventInputEnabled() {
            return Result(text: "This is a password/secure field (macOS blocks synthetic typing here and Sight never types secrets). Call handoff with a short reason so the user can fill it in, then continue.", isError: true)
        }
        let app = AX.appName(el) ?? frontApp()
        if let why = reason ?? Risk.forType(focused: node) {
            guard Risk.confirm(title: "Allow typing?", detail: "\(why)\nin \(app)") else {
                return Result(text: "DENIED by the user: \(why).", isError: true)
            }
        }
        let name = label.isEmpty ? "the field" : "\"\(label.prefix(50))\""
        try await beforeAction("Typing \"\(text.prefix(40))\(text.count > 40 ? "…" : "")\"", at: AX.center(el) ?? p, label: label, pointerLane: false)
        let old = node?.value ?? ""
        let win = AX.window(of: el), before = win.map { AX.digest($0) }
        let t0 = Date()
        guard let v = AX.setText(el, append: text) else {
            if Self.lane == "ax" { return Result(text: "SIGHT_LANE=ax: \(app) refused setting the value of \(name); nothing was typed.", isError: true) }
            return nil
        }
        let (settleNote, noChange) = await settleAX(t0, window: win, before: before, max: 1.5, fallback: 0.2, kind: "set-text")
        if noChange, Self.lane == "auto" {
            AX.setText(el, replace: old)
            return nil
        }
        var note = "typed \(text.count) characters into \(name) via accessibility (set its value, keyboard and pointer not used)" + settleNote
        if !v.hasSuffix(text) { note += "; field now reads \"\(v.suffix(160))\" (check it)" }
        if submit {
            if let why = Risk.forKey("return", app: app) {
                guard Risk.confirm(title: "Send?", detail: "\(why)\nText: \(text.prefix(300))") else {
                    return Result(text: "typed, but sending was DENIED by the user. The text is still in the field.", isError: true)
                }
            }
            let t1 = Date()
            if AX.confirm(el) {
                note += " and confirmed it (AXConfirm, like Return)" + (await settled(t1, max: 4, fallback: 0.4, kind: "return"))
            } else if Self.lane == "ax" {
                return Result(text: note + "; but the field has no confirm action, so Return was NOT pressed (SIGHT_LANE=ax).", isError: true)
            } else {
                // Return has to go to the field's app as a key press.
                if app != frontApp(), let c = AX.center(el) ?? p {
                    try await beforeAction("Clicking into \(name)", at: c, label: label)
                    Actions.click(x: c.0, y: c.1)
                    try await Task.sleep(nanoseconds: 300_000_000)
                }
                try await beforeAction("Pressing return")
                let t2 = Date()
                try Actions.key("return")
                note += " and pressed return" + (await settled(t2, max: 4, fallback: 0.4, kind: "return"))
            }
        } else {
            startPrefetch()
        }
        return Result(text: note)
    }

    func key(_ combo: String, reason: String?) async throws -> Result {
        if let why = reason ?? Risk.forKey(combo, app: frontApp()) {
            guard Risk.confirm(title: "Allow key press?", detail: why) else {
                return Result(text: "DENIED by the user: \(why).", isError: true)
            }
        }
        try await beforeAction("Pressing \(combo)")
        let t0 = Date()
        try Actions.key(combo)
        let note = await settled(t0, fallback: 0.35, kind: "key")
        return Result(text: "pressed \(combo)" + note)
    }

    func drag(from: (id: Int?, query: String?, x: Double?, y: Double?), to: (id: Int?, query: String?, x: Double?, y: Double?),
              seconds: Double, modifiers: String?) async throws -> Result {
        let (a, la) = try await resolve(id: from.id, query: from.query, x: from.x, y: from.y)
        let (b, lb) = try await resolve(id: to.id, query: to.query, x: to.x, y: to.y)
        try await beforeAction("Dragging", at: a, label: la)
        Overlay.point(b.0, b.1, label: lb)
        Actions.drag(from: a, to: b, seconds: max(0.2, min(seconds, 3)), flags: Actions.flags(modifiers))
        _ = await settled(Date(), fallback: 0.5, kind: "drag")
        func name(_ l: String, _ p: (Double, Double)) -> String { l.isEmpty ? "(\(Int(p.0)),\(Int(p.1)))" : "\"\(l.prefix(50))\"" }
        return Result(text: "dragged \(name(la, a)) to \(name(lb, b))\(modifiers.map { " holding \($0)" } ?? "")")
    }

    func hover(id: Int?, query: String?, x: Double?, y: Double?, seconds: Double) async throws -> Result {
        let (p, label) = try await resolve(id: id, query: query, x: x, y: y)
        try await beforeAction("Hovering", at: p, label: label)
        Actions.move(x: p.0, y: p.1)
        try await Task.sleep(nanoseconds: UInt64(max(0.3, min(seconds, 5)) * 1_000_000_000))
        return Result(text: "hovering over \(label.isEmpty ? "(\(Int(p.0)),\(Int(p.1)))" : "\"\(label.prefix(60))\"") — observe to see what appeared")
    }

    func handoff(_ reason: String) async throws -> Result {
        let ok = Risk.handoff(reason)
        try await Task.sleep(nanoseconds: 600_000_000)
        return ok ? Result(text: "The user finished it (\(reason)). Observe and continue the task.")
                  : Result(text: "The user stopped the task at: \(reason). Stop and report.", isError: true)
    }

    func scroll(id: Int?, x: Double?, y: Double?, direction: String, amount: Int) async throws -> Result {
        var px = x, py = y
        if let id, let e = lastElements[id] { px = e.box.midX; py = e.box.midY }
        if px == nil || py == nil {
            let b = try await pipeline.snapshot(useAX: true).frame.bounds
            px = b.midX; py = b.midY
        }
        let n = max(1, min(amount, 50))
        let (dx, dy): (Int, Int) = switch direction.lowercased() {
        case "up": (0, -n); case "left": (-n, 0); case "right": (n, 0); default: (0, n)
        }
        try await beforeAction("Scrolling \(direction)")
        let t0 = Date()
        Actions.scroll(x: px!, y: py!, dx: dx, dy: dy)
        let note = await settled(t0, fallback: 0.4, kind: "scroll")
        return Result(text: "scrolled \(direction) \(n) at (\(Int(px!)),\(Int(py!)))" + note)
    }

    func open(app: String?, url: String?) async throws -> Result {
        try await beforeAction("Opening " + [app, url.map { String($0.prefix(60)) }].compactMap { $0 }.joined(separator: " "))
        LiveScreen.shared.watch(nil)   // the new window can be anywhere on the display
        let t0 = Date()
        try Actions.open(app: app, url: url)
        // A web URL in a browser is a page load: settle waits for the browser to say it loaded.
        let web = url.map { $0.hasPrefix("http://") || $0.hasPrefix("https://") || $0.hasPrefix("www.") } ?? false
        let nav = LiveScreen.mode == "smart" && web && NSWorkspace.shared.frontmostApplication.map { AXWatch.isBrowser($0.processIdentifier) } == true
        _ = await settled(t0, atLeast: 0.5, quiet: 0.5, max: nav ? 6 : 5, fallback: 1.2, kind: nav ? "navigate" : "open")
        return Result(text: "opened \([app, url].compactMap { $0 }.joined(separator: " ")); frontmost is now \(frontApp())")
    }

    /// "Show me how": draw circles/boxes/arrows/labels on screen instead of acting.
    /// Each shape names an element id (or x,y) plus optional text.
    func annotate(_ shapes: [[String: Any]], seconds: Double) async throws -> Result {
        var out: [[String: Any]] = [], notes: [String] = []
        for sh in shapes.prefix(12) {
            var o = sh
            let id = (sh["id"] as? Int) ?? (sh["id"] as? Double).map(Int.init)
            if let id {
                guard let e = lastElements[id] else { notes.append("unknown id \(id)"); continue }
                o["x"] = e.box.midX; o["y"] = e.box.midY
                if o["w"] == nil { o["w"] = e.box.w }
                if o["h"] == nil { o["h"] = e.box.h }
                if o["r"] == nil { o["r"] = max(18, min(60, max(e.box.w, e.box.h) / 2 + 8)) }
            }
            guard o["x"] != nil, o["y"] != nil else { notes.append("shape without id or x,y skipped"); continue }
            out.append(o)
        }
        guard !out.isEmpty else { return Result(text: "nothing drawn: " + notes.joined(separator: "; "), isError: true) }
        Overlay.annotate(out, seconds: seconds)
        return Result(text: "showing \(out.count) annotation(s) for \(Int(seconds))s" + (notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"))
    }

    // MARK: learned app knowledge

    /// Landmarks + AX labels on the live front window: ~50-150 ms, no capture or OCR.
    /// nil = not sure; the caller falls back to the full pipeline.
    private func quickResolve(_ q: String) -> (Landmarks.Hit, AppRef)? {
        guard AX.trusted, Privacy.allowsFrontApp, let app = AppRef.front() else { return nil }
        let t0 = Date()
        let (_, nodes) = AX.frontmostWindow()
        let site = Landmarks.site(nodes, app: app)
        lastSite = site
        let hit = Landmarks.resolve(q, app: app, nodes: nodes, site: site)
        log("quickResolve '\(q)': \(hit?.how ?? "no") in \(Int(Date().timeIntervalSince(t0) * 1000)) ms (\(nodes.count) nodes)")
        return hit.map { ($0, app) }
    }

    /// Lines for observe's header: the site, the app's menu commands (once per app per task) and
    /// the notes learned for the app / site (once per task, and again when the app or site changes).
    private func knowledgeHeader(_ s: Pipeline.Snapshot, filter: String?) -> String {
        guard Knowledge.enabled, Privacy.allowsFrontApp, let app = AppRef.front(), app.name == s.frame.app else { return "" }
        if TaskState.turn != knowledgeTurn { knowledgeTurn = TaskState.turn; menuShown = []; notesShown = [] }
        var out = ""
        let site = Landmarks.site(s.ax, app: app)
        lastSite = site
        if let site { out += "site: \(site)\n" }
        if !menuShown.contains(app.bundle) {
            menuShown.insert(app.bundle)
            let items = MenuMap.entries(app)
            let sum = MenuMap.summary(items)
            if !sum.isEmpty { out += "menu commands (some of \(items.count); run any menu-bar item by name with the menu tool): \(sum)\n" }
        }
        for scope in [""] + (site.map { [$0] } ?? []) {
            let key = app.bundle + "|" + scope
            guard !notesShown.contains(key) else { continue }
            notesShown.insert(key)
            let notes = Notes.list(app, scope: scope)
            guard !notes.isEmpty else { continue }
            out += "notes for \(scope.isEmpty ? app.name : scope) (learned earlier; verify on screen):\n" + notes.map { "  - \($0)\n" }.joined()
            Notes.markUsed(app, scope: scope)
        }
        return out
    }

    /// Runs a menu-bar command through accessibility (no screenshots, no pointer).
    func menu(app appName: String?, item: String, reason: String? = nil) async throws -> Result {
        guard AX.trusted else { throw SightError("accessibility permission missing") }
        guard let app = appName.flatMap(AppRef.named) ?? (appName == nil ? AppRef.front() : nil) else {
            return Result(text: "app '\(appName ?? "")' is not running; open it first", isError: true)
        }
        if let p = Privacy.app, !Privacy.matches(app.running, p) {
            return Result(text: "private mode: refused — only \(p) may be acted on.", isError: true)
        }
        var items = MenuMap.entries(app)
        var ranked = MenuMap.match(item, in: items)
        var live: AXUIElement?
        // Not in the cached map, or not where the map says: crawl again (menus change at runtime).
        if ranked.first.map({ MenuMap.liveItem(app.pid, path: $0.entry.path) == nil }) ?? true {
            items = MenuMap.entries(app, refresh: true)
            ranked = MenuMap.match(item, in: items)
        }
        guard let top = ranked.first else {
            let near = items.filter { Match.score(query: item, name: $0.title) > 0.3 }.prefix(6).map(\.display)
            return Result(text: "no menu item matches '\(item)' in \(app.name)." + (near.isEmpty ? "" : " Closest: " + near.joined(separator: "; ")), isError: true)
        }
        // Ambiguous: several different items score the same (e.g. "Close" → Close Window / Close Tab).
        let ties = ranked.filter { $0.score >= top.score - 0.04 && $0.entry.path != top.entry.path && ($0.entry.enabled || !top.entry.enabled) }
        if !ties.isEmpty, MenuMap.norm(top.entry.title) != MenuMap.norm(item.components(separatedBy: ">").last ?? item) {
            return Result(text: "'\(item)' matches several menu items in \(app.name): " + ([top] + ties).prefix(6).map { $0.entry.display }.joined(separator: "; ") + ". Say which (e.g. \"\(top.entry.path.joined(separator: " > "))\").", isError: true)
        }
        let path = top.entry.path, shown = top.entry.display
        live = MenuMap.liveItem(app.pid, path: path)
        guard let el = live else { return Result(text: "menu item \(shown) is not in \(app.name)'s menu bar right now", isError: true) }
        guard MenuMap.isEnabled(el) else {
            return Result(text: "menu item \(shown) is disabled right now in \(app.name) (it needs a different selection or window)", isError: true)
        }
        let leaf = item.components(separatedBy: CharacterSet(charactersIn: ">→›")).last?.trimmingCharacters(in: .whitespaces) ?? item
        let exact = MenuMap.norm(top.entry.title) == MenuMap.norm(leaf)
        let risky = reason ?? Risk.forMenu(path)
        // A fuzzy match must never run a risky command ("Close Tab" ≠ "Close Other Tabs").
        if let why = risky, !exact {
            return Result(text: "'\(item)' is closest to \(shown), which is risky (\(why)); not run. If that is really what you want, call menu with its exact name.", isError: true)
        }
        if TaskState.current.noActing {
            return Result(text: "dry-run: would choose \(shown) in \(app.name)'s menu bar")
        }
        if let why = risky {
            guard Risk.confirm(title: "Allow this menu command?", detail: "\(why)\nin \(app.name)") else {
                return Result(text: "DENIED by the user: \(why). Do not retry; ask what to do instead or stop.", isError: true)
            }
        }
        try await beforeAction("Menu: \(path.joined(separator: " > "))", pointerLane: false)
        let t0 = Date()
        let pressed = AX.press(el)
        switch pressed {
        case .done, .timedOut:
            let note = await settled(t0, fallback: 0.4)
            return Result(text: "chose \(shown) in \(app.name) via accessibility" + (exact ? "" : " (closest match to '\(item)')") + note + (app.name != frontApp() ? " (\(app.name) is not in front)" : ""))
        case .unsupported(let w):
            return Result(text: "couldn't press \(shown): \(w)" + (top.entry.shortcut.map { "; try key \($0)" } ?? ""), isError: true)
        case .failed(_, let code):
            return Result(text: "\(app.name) refused \(shown) (AX error \(code))" + (top.entry.shortcut.map { "; try key \($0)" } ?? ""), isError: true)
        }
    }

    /// Saves a how-to note for an app (and site), or names an element from the last observe as a landmark.
    func learn(app appName: String?, site: String?, note: String?, id: Int?, name: String?) async throws -> Result {
        guard let app = appName.flatMap(AppRef.named) ?? AppRef.front() else {
            return Result(text: "app '\(appName ?? "")' is not running; notes are kept per running app", isError: true)
        }
        if Risk.messagingApps.contains(app.name), id != nil {
            return Result(text: "not learning elements in messaging apps (private)", isError: true)
        }
        var said: [String] = []
        let scope = site.map { s -> String in
            var h = s.lowercased().trimmingCharacters(in: .whitespaces)
            if let u = URL(string: h.contains("://") ? h : "https://" + h), let host = u.host { h = host }
            return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
        } ?? ""
        if let note, !note.isEmpty {
            said.append("note for \(scope.isEmpty ? app.name : scope): " + Notes.add(app, scope: scope, text: note))
        }
        if let id, let name, !name.isEmpty {
            guard let e = lastElements[id], let el = e.axElement else { return Result(text: "unknown id \(id) (or not an accessibility element); observe again", isError: true) }
            Landmarks.record(el, app: app, label: e.text, alias: name, site: lastSite)
            said.append("landmark '\(name)' → \"\(e.text.prefix(50))\"")
        }
        guard !said.isEmpty else { return Result(text: "give a note (or an id and a name)", isError: true) }
        return Result(text: said.joined(separator: "; "))
    }

    // MARK: helpers

    /// Gate for dry-run/guide (draw instead of act) and private mode: where an action would land.
    func previewTarget(id: Int?, query: String?, x: Double?, y: Double?) async throws -> ((Double, Double), String) {
        try await resolve(id: id, query: query, x: x, y: y)
    }
    func elementCenter(_ id: Int) -> (Double, Double)? { lastElements[id].map { ($0.box.midX, $0.box.midY) } }

    private func resolve(id: Int?, query: String?, x: Double?, y: Double?) async throws -> ((Double, Double), String) {
        let (p, label, _) = try await resolveAX(id: id, query: query, x: x, y: y)
        return (p, label)
    }

    /// Like `resolve`, plus the live AX element when the target came straight from the AX tree
    /// (an observe id, or a query matched by accessibility label). Raw x,y and targets found by
    /// OCR or the vision model have none, so they always use the pointer.
    /// Private mode: only points inside that app's windows are allowed.
    private func resolveAX(id: Int?, query: String?, x: Double?, y: Double?) async throws -> ((Double, Double), String, AXUIElement?) {
        let r = try await resolveAXTarget(id: id, query: query, x: x, y: y)
        try Privacy.check(r.0.0, r.0.1)
        return r
    }

    private func resolveAXTarget(id: Int?, query: String?, x: Double?, y: Double?) async throws -> ((Double, Double), String, AXUIElement?) {
        if let id {
            guard let e = lastElements[id] else { throw SightError("unknown element id \(id); call observe again") }
            return ((e.box.midX, e.box.midY), e.text, e.source == "ax" ? e.axElement : nil)
        }
        if let x, let y { return ((x, y), "", nil) }
        if let q = query, !q.isEmpty {
            if let (hit, _) = quickResolve(q), let el = hit.node.element {
                let n = hit.node
                return ((n.x + n.w / 2, n.y + n.h / 2), n.name, el)
            }
            // Name match only (AX + OCR): the local vision model is slow and guesses a nearby
            // control when the named one doesn't exist. SIGHT_LOCAL_VLM=1 brings it back.
            let c = try await pipeline.locate(q, in: try await pipeline.snapshot(), useVLM: Operator.localVLM)
            guard let t = c.target, t.confidence >= (Operator.localVLM ? 0.5 : 0.6) else { throw SightError("could not find '\(q)' confidently; observe and pick an id, or use find") }
            return ((t.x, t.y), t.label, t.source == "ax" ? t.axElement : nil)
        }
        throw SightError("give an element id, a query, or x and y")
    }

    static let authApps: Set<String> = ["SecurityAgent", "coreautha", "UserNotificationCenter", "LocalAuthenticationRemoteService", "Passwords"]

    private func frontApp() -> String { NSWorkspace.shared.frontmostApplication?.localizedName ?? lastApp }

    private func short(_ role: String?) -> String {
        guard let r = role else { return "text" }
        return r.hasPrefix("AX") ? String(r.dropFirst(2)).lowercased() : r
    }
}
