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

    init(pipeline: Pipeline) { self.pipeline = pipeline }

    struct Result {
        var text: String
        var imagePNGBase64: String? = nil
        var isError = false
    }

    // MARK: look

    func observe(filter: String?, icons: Bool = false, maxElements: Int = 120, maxText: Int = 60) async throws -> Result {
        let s = try await pipeline.snapshot()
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
        if let filter, !filter.isEmpty {
            els = els.filter { Match.score(query: filter, name: $0.text, role: $0.role) > 0 }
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

        let focused = AX.focusedElement()
        var out = "app: \(s.frame.app) — window: \"\(s.frame.windowTitle ?? "")\" at (\(Int(f.x)),\(Int(f.y))) size \(Int(f.w))x\(Int(f.h))\n"
        if let fe = focused {
            let secure = fe.subrole == "AXSecureTextField"
            out += "focused: \(short(fe.role)) \"\(secure ? "(password field)" : String(fe.name.prefix(60)))\"\n"
        }
        if Self.authApps.contains(s.frame.app) || IsSecureEventInputEnabled() {
            out += "note: a password / system authentication prompt is active; only the user can complete it. Use handoff.\n"
        }
        out += "elements (\(shown.count) of \(els.count)\(filter.map { ", filter '\($0)'" } ?? "")) — id role \"name\" @center:\n"
        for (i, e) in shown.enumerated() {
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

    func ask(_ q: String) async throws -> Result {
        let c = try await pipeline.ask(q, in: try await pipeline.snapshot())
        return Result(text: "\(c.answer ?? "(no answer)")  [confidence \(String(format: "%.2f", c.confidence ?? 0))]")
    }

    func find(_ q: String) async throws -> Result {
        let c = try await pipeline.locate(q, in: try await pipeline.snapshot())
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
        lastElements[id] = Located(text: t.label, role: nil, box: t.box, source: t.source)
        return Result(text: "[\(id)] \"\(t.label.prefix(70))\" @(\(Int(t.x)),\(Int(t.y))) confidence \(String(format: "%.2f", t.confidence)) via \(t.source)")
    }

    func waitFor(_ text: String, timeout: Double) async throws -> Result {
        let deadline = Date().addingTimeInterval(min(timeout, 30))
        repeat {
            let s = try await pipeline.snapshot()
            let all = pipeline.context(s).elements + s.ocr
            if let hit = all.first(where: { $0.text.localizedCaseInsensitiveContains(text) }) {
                return Result(text: "found \"\(hit.text.prefix(70))\" @(\(Int(hit.box.midX)),\(Int(hit.box.midY))) in \(s.frame.app)")
            }
            try await Task.sleep(nanoseconds: 600_000_000)
        } while Date() < deadline
        return Result(text: "timed out after \(Int(timeout))s waiting for \"\(text)\"", isError: true)
    }

    // MARK: act

    /// target: element id from observe/find, or a description to locate, or explicit x,y.
    func click(id: Int?, query: String?, x: Double?, y: Double?, button: String, count: Int, reason: String?) async throws -> Result {
        let (pt, label) = try await resolve(id: id, query: query, x: x, y: y)
        if let why = reason.map({ "\($0)" }) ?? Risk.forClick(label: label, role: nil) {
            guard Risk.confirm(title: "Allow this step?", detail: "\(why)\nin \(frontApp())") else {
                return Result(text: "DENIED by the user: \(why). Do not retry; ask what to do instead or stop.", isError: true)
            }
        }
        Actions.click(x: pt.0, y: pt.1, button: button, count: count)
        try await Task.sleep(nanoseconds: 500_000_000)
        return Result(text: "clicked \(label.isEmpty ? "" : "\"\(label.prefix(60))\" ")at (\(Int(pt.0)),\(Int(pt.1)))")
    }

    func type(_ text: String, id: Int?, query: String?, submit: Bool, reason: String?) async throws -> Result {
        if id != nil || query != nil {
            let (pt, _) = try await resolve(id: id, query: query, x: nil, y: nil)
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
        Actions.type(text)
        var note = "typed \(text.count) characters"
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
            try Actions.key("return")
            note += " and pressed return"
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        return Result(text: note)
    }

    func key(_ combo: String, reason: String?) async throws -> Result {
        if let why = reason ?? Risk.forKey(combo, app: frontApp()) {
            guard Risk.confirm(title: "Allow key press?", detail: why) else {
                return Result(text: "DENIED by the user: \(why).", isError: true)
            }
        }
        try Actions.key(combo)
        try await Task.sleep(nanoseconds: 350_000_000)
        return Result(text: "pressed \(combo)")
    }

    func drag(from: (id: Int?, query: String?, x: Double?, y: Double?), to: (id: Int?, query: String?, x: Double?, y: Double?),
              seconds: Double, modifiers: String?) async throws -> Result {
        let (a, la) = try await resolve(id: from.id, query: from.query, x: from.x, y: from.y)
        let (b, lb) = try await resolve(id: to.id, query: to.query, x: to.x, y: to.y)
        Actions.drag(from: a, to: b, seconds: max(0.2, min(seconds, 3)), flags: Actions.flags(modifiers))
        try await Task.sleep(nanoseconds: 500_000_000)
        func name(_ l: String, _ p: (Double, Double)) -> String { l.isEmpty ? "(\(Int(p.0)),\(Int(p.1)))" : "\"\(l.prefix(50))\"" }
        return Result(text: "dragged \(name(la, a)) to \(name(lb, b))\(modifiers.map { " holding \($0)" } ?? "")")
    }

    func hover(id: Int?, query: String?, x: Double?, y: Double?, seconds: Double) async throws -> Result {
        let (p, label) = try await resolve(id: id, query: query, x: x, y: y)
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
        Actions.scroll(x: px!, y: py!, dx: dx, dy: dy)
        try await Task.sleep(nanoseconds: 400_000_000)
        return Result(text: "scrolled \(direction) \(n) at (\(Int(px!)),\(Int(py!)))")
    }

    func open(app: String?, url: String?) async throws -> Result {
        try Actions.open(app: app, url: url)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        return Result(text: "opened \([app, url].compactMap { $0 }.joined(separator: " ")); frontmost is now \(frontApp())")
    }

    // MARK: helpers

    private func resolve(id: Int?, query: String?, x: Double?, y: Double?) async throws -> ((Double, Double), String) {
        if let id {
            guard let e = lastElements[id] else { throw SightError("unknown element id \(id); call observe again") }
            return ((e.box.midX, e.box.midY), e.text)
        }
        if let x, let y { return ((x, y), "") }
        if let q = query, !q.isEmpty {
            let c = try await pipeline.locate(q, in: try await pipeline.snapshot())
            guard let t = c.target, t.confidence >= 0.5 else { throw SightError("could not find '\(q)' confidently; observe and pick an id") }
            return ((t.x, t.y), t.label)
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
