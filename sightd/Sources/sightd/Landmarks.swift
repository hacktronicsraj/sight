import AppKit
import ApplicationServices
import Foundation

/// Learned landmarks: signatures of elements the planner used (role, label, identifier, AX ancestry,
/// place in the window, what the planner called it). `find` and `click(query:)` check them first and
/// resolve straight against the live AX tree (no OCR, no screenshot). A landmark that stops matching
/// loses trust and is dropped; one that matches with a new label or place is updated.
enum Landmarks {
    static let maxPerScope = 60

    /// Roles that say nothing about where an element is (wrappers).
    static let wrapperRoles: Set<String> = ["AXGroup", "AXSplitGroup", "AXScrollArea", "AXLayoutArea", "AXUnknown", "AXCell"]

    /// Nearest meaningful ancestor roles (outermost first) + own role, and whether it sits in web content.
    static func ancestry(_ el: AXUIElement) -> (path: String, inWeb: Bool) {
        var roles: [String] = []
        var inWeb = false
        var cur: AXUIElement? = AX.attr(el, kAXParentAttribute)
        for _ in 0..<25 {
            guard let c = cur, let r: String = AX.attr(c, kAXRoleAttribute) else { break }
            if r == "AXWindow" || r == "AXApplication" { break }
            if r == "AXWebArea" { inWeb = true }
            if !wrapperRoles.contains(r), roles.count < 3 {
                let sub: String? = AX.attr(c, kAXSubroleAttribute)
                roles.append(sub.map { ["AXLandmarkNavigation", "AXLandmarkMain", "AXLandmarkSearch", "AXLandmarkBanner"].contains($0) ? $0 : r } ?? r)
            }
            cur = AX.attr(c, kAXParentAttribute)
        }
        let own: String = AX.attr(el, kAXRoleAttribute) ?? "?"
        return ((roles.reversed() + [own]).joined(separator: ">"), inWeb)
    }

    // MARK: browser site + tab strip

    /// The site shown in a browser window, from its address bar (host without www.), or nil.
    static func site(_ nodes: [AXNode], app: AppRef?) -> String? {
        guard let app, app.isBrowser else { return nil }
        let fields = nodes.filter { $0.role == "AXTextField" || $0.role == "AXComboBox" }
        let bar = fields.first { n in
            let l = (n.label ?? n.title ?? "").lowercased()
            return l.contains("address") || n.identifier == "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD"
        } ?? fields.first { ($0.value ?? "").range(of: #"^(https?://)?[\w-]+(\.[\w-]+)+(/|$)"#, options: .regularExpression) != nil }
        guard let v = bar?.value?.trimmingCharacters(in: .whitespaces), !v.isEmpty, !v.contains(" ") else { return nil }
        let withScheme = v.contains("://") ? v : "https://" + v
        guard var host = URL(string: withScheme)?.host?.lowercased(), host.contains(".") else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// Browser tabs (Chrome/Safari/Edge… tab strips are AXTabGroup > AXRadioButton "AXTabButton").
    static func isTab(_ n: AXNode) -> Bool {
        (n.role == "AXRadioButton" && n.subrole == "AXTabButton") || n.role == "AXTab"
    }

    /// The window's own tab strip: tab buttons outside web content (pages have tab widgets too,
    /// e.g. YouTube's topic chips).
    static func windowTabs(_ nodes: [AXNode]) -> [AXNode] {
        let web = nodes.filter { $0.role == "AXWebArea" }.map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        return nodes.filter { n in isTab(n) && !web.contains { $0.contains(CGPoint(x: n.x + n.w / 2, y: n.y + n.h / 2)) } }
    }

    static func isSelected(_ el: AXUIElement?) -> Bool {
        guard let el else { return false }
        if let v: NSNumber = AX.attr(el, kAXValueAttribute) { return v.intValue != 0 }
        return (AX.attr(el, kAXSelectedAttribute) as Bool?) ?? false
    }

    // MARK: record

    /// Records (or refreshes) the landmark for an element the planner just used successfully.
    static func record(_ el: AXUIElement, app: AppRef, label: String, alias: String?, site: String?) {
        guard Knowledge.enabled, let n = AX.node(el), let win = AX.window(of: el), let wb = frame(win) else { return }
        let (path, inWeb) = ancestry(el)
        let scope = inWeb ? (site ?? "") : ""
        let cx = n.x + n.w / 2, cy = n.y + n.h / 2
        let name = label.isEmpty ? n.name : label
        let aliasClean = alias.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
        // Messaging apps' conversation lists change constantly; their names aren't landmarks worth keeping.
        guard !(name.isEmpty && aliasClean == nil) else { return }
        Knowledge.update(app) { k in
            let now = Date().timeIntervalSince1970
            if let i = k.landmarks.firstIndex(where: { l in
                l.scope == scope && l.role == n.role && (
                    (l.identifier != nil && l.identifier == n.identifier) ||
                    (l.label == name && l.ancestry == path) ||
                    (aliasClean != nil && l.aliases.contains(where: { MenuMap.norm($0) == MenuMap.norm(aliasClean!) })))
            }) {
                k.landmarks[i].label = name; k.landmarks[i].identifier = n.identifier; k.landmarks[i].ancestry = path
                k.landmarks[i].dx = cx - wb.minX; k.landmarks[i].dy = cy - wb.minY; k.landmarks[i].dxr = wb.maxX - cx
                k.landmarks[i].w = n.w; k.landmarks[i].h = n.h
                k.landmarks[i].hits += 1; k.landmarks[i].misses = 0; k.landmarks[i].last = now
                if let a = aliasClean, !k.landmarks[i].aliases.contains(where: { MenuMap.norm($0) == MenuMap.norm(a) }) {
                    k.landmarks[i].aliases = Array((k.landmarks[i].aliases + [a]).suffix(5))
                }
                return
            }
            k.landmarks.append(Landmark(scope: scope, role: n.role, subrole: n.subrole, label: name, identifier: n.identifier,
                                        ancestry: path, dx: cx - wb.minX, dy: cy - wb.minY, dxr: wb.maxX - cx, w: n.w, h: n.h,
                                        aliases: aliasClean.map { [$0] } ?? [], hits: 1, misses: 0, last: now))
            let mine = k.landmarks.indices.filter { k.landmarks[$0].scope == scope }
            if mine.count > maxPerScope, let drop = mine.min(by: { worth(k.landmarks[$0]) < worth(k.landmarks[$1]) }) {
                k.landmarks.remove(at: drop)
            }
        }
    }

    /// Keep-worthiness: used often, used recently, named by the planner.
    static func worth(_ l: Landmark) -> Double {
        let days = (Date().timeIntervalSince1970 - l.last) / 86400
        return Double(l.hits) + (l.aliases.isEmpty ? 0 : 3) - Double(l.misses) * 2 - days / 7
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        var pos = CGPoint.zero, size = CGSize.zero
        guard let p: AXValue = AX.attr(el, kAXPositionAttribute), let s: AXValue = AX.attr(el, kAXSizeAttribute),
              AXValueGetValue(p, .cgPoint, &pos), AXValueGetValue(s, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }

    // MARK: resolve

    struct Hit {
        var node: AXNode
        var how: String      // "landmark 'profile button'" / "accessibility label"
    }

    /// The live element for `query` in the front window, from learned landmarks (aliases, labels) and
    /// then from the AX tree's own labels, without OCR or screenshots. nil = use the full pipeline.
    static func resolve(_ query: String, app: AppRef, nodes: [AXNode], site: String?) -> Hit? {
        guard let win = nodes.first(where: { $0.role == "AXWindow" }) else { return nil }
        let wb = CGRect(x: win.x, y: win.y, width: win.w, height: win.h)
        let live = nodes.filter { $0.role != "AXWindow" && wb.contains(CGPoint(x: $0.x + $0.w / 2, y: $0.y + $0.h / 2)) && $0.w >= 4 && $0.h >= 4 }

        if Knowledge.enabled, let hit = fromLandmarks(query, app: app, live: live, wb: wb, site: site) { return hit }

        // AX labels alone (what locate does first), but without capturing and OCRing the screen.
        let ranked = live.filter { Match.interactive.contains($0.role) || isTab($0) }
            .map { ($0, Match.score(query: query, name: $0.name, role: $0.role)) }
            .filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
        let exact = ranked.filter { Match.isExact(query: query, name: $0.0.name) }
        if exact.count == 1 { return Hit(node: exact[0].0, how: "accessibility label") }
        if exact.count > 1 {
            // Same name several times: only fine if they're the same element nested (button inside a row).
            let first = exact[0].0
            if exact.allSatisfy({ abs($0.0.x - first.x) < 30 && abs($0.0.y - first.y) < 30 }) { return Hit(node: first, how: "accessibility label") }
            return nil
        }
        if let top = ranked.first, top.1 >= 0.75, ranked.count == 1 || top.1 - ranked[1].1 >= 0.2 {
            return Hit(node: top.0, how: "accessibility label match \(String(format: "%.2f", top.1))")
        }
        return nil
    }

    private static func fromLandmarks(_ query: String, app: AppRef, live: [AXNode], wb: CGRect, site: String?) -> Hit? {
        let k = Knowledge.load(app)
        // Landmarks the query names: by alias (what the planner called it before) or by label.
        let named = k.landmarks.indices.compactMap { i -> (Int, Double, String)? in
            let l = k.landmarks[i]
            guard l.scope.isEmpty || l.scope == site else { return nil }
            let names = l.aliases.map { ($0, true) } + [(l.label, false)]
            let best = names.map { n -> (Double, String) in
                let s = Match.isExact(query: query, name: n.0) || MenuMap.norm(n.0) == MenuMap.norm(query) ? 1.0 : Match.score(query: query, name: n.0)
                return (n.1 ? s : s * 0.95, n.0)
            }.max { $0.0 < $1.0 }
            guard let best, best.0 >= 0.8 else { return nil }
            return (i, best.0 + (l.scope.isEmpty ? 0 : 0.02) + min(0.05, Double(l.hits) * 0.005), best.1)
        }.sorted { $0.1 > $1.1 }
        guard !named.isEmpty else { return nil }

        var missed: [Int] = []
        for (i, _, via) in named.prefix(3) {
            let l = k.landmarks[i]
            var best: (AXNode, Double)?
            for n in live where n.role == l.role {
                var s = 0.0
                if let id = l.identifier, id == n.identifier, !id.hasPrefix("_NS:") { s += 3 }
                if !l.label.isEmpty, n.name == l.label { s += 2 }
                let cx = n.x + n.w / 2, cy = n.y + n.h / 2
                let dist = min(abs(cx - wb.minX - l.dx), abs(wb.maxX - cx - l.dxr)) + abs(cy - wb.minY - l.dy)
                let near = max(0, 1 - dist / 80)
                s += 1.5 * near
                if s > 0.5, let el = n.element, ancestry(el).path == l.ancestry { s += 1 }
                if s >= 2, s > (best?.1 ?? 0) { best = (n, s) }
            }
            if let (n, _) = best {
                Knowledge.update(app) { k in
                    for m in missed where m < k.landmarks.count { k.landmarks[m].misses += 1 }
                    guard i < k.landmarks.count else { return }
                    k.landmarks[i].hits += 1; k.landmarks[i].misses = 0; k.landmarks[i].last = Date().timeIntervalSince1970
                    // Labels change (profile names, playlist names): keep the signature current.
                    if !n.name.isEmpty { k.landmarks[i].label = n.name }
                    let cx = n.x + n.w / 2, cy = n.y + n.h / 2
                    k.landmarks[i].dx = cx - wb.minX; k.landmarks[i].dy = cy - wb.minY; k.landmarks[i].dxr = wb.maxX - cx
                }
                return Hit(node: n, how: "learned landmark '\(via.prefix(40))'")
            }
            missed.append(i)
        }
        // Stopped matching: lose trust; drop after repeated misses.
        if !missed.isEmpty {
            Knowledge.update(app) { k in
                for i in missed.sorted(by: >) where i < k.landmarks.count {
                    k.landmarks[i].misses += 1
                    if k.landmarks[i].misses >= 3 && k.landmarks[i].misses > k.landmarks[i].hits / 2 { k.landmarks.remove(at: i) }
                }
            }
        }
        return nil
    }
}
