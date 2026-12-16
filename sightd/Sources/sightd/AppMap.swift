import AppKit
import ApplicationServices
import Foundation

/// Per-app knowledge, learned locally and reused across runs, so finding and doing things in the
/// user's usual apps doesn't start from screenshots every time:
///   - the app's menu bar (every command, its enabled state and shortcut), keyed by app version
///   - landmarks: stable signatures of elements the planner used (see Landmarks.swift)
///   - notes: short how-tos the planner saved with the `learn` tool
/// Stored as ~/Library/Application Support/sight/apps/<bundle-id>.json (private, never in git).
/// Knowledge is a fast path and a hint: everything is resolved against the live AX tree before acting.

/// An app Sight can read: running process + identity.
struct AppRef {
    let running: NSRunningApplication
    var pid: pid_t { running.processIdentifier }
    var name: String { running.localizedName ?? bundle }
    var bundle: String { running.bundleIdentifier ?? (running.localizedName ?? "unknown") }
    var version: String {
        guard let url = running.bundleURL, let info = Bundle(url: url)?.infoDictionary else { return "?" }
        let short = info["CFBundleShortVersionString"] as? String ?? ""
        let build = info["CFBundleVersion"] as? String ?? ""
        return short == build || build.isEmpty ? short : "\(short) (\(build))"
    }

    static func front() -> AppRef? { NSWorkspace.shared.frontmostApplication.map(AppRef.init) }

    /// A running app by name or bundle id ("chrome", "Google Chrome", "com.google.Chrome").
    static func named(_ q: String) -> AppRef? {
        let l = q.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if let a = apps.first(where: { $0.bundleIdentifier?.lowercased() == l || $0.localizedName?.lowercased() == l }) { return AppRef(running: a) }
        if let a = apps.first(where: { ($0.localizedName?.lowercased() ?? "").contains(l) }) { return AppRef(running: a) }
        return nil
    }

    static let browsers: Set<String> = ["com.google.Chrome", "com.google.Chrome.beta", "com.apple.Safari", "company.thebrowser.Browser",
                                        "com.microsoft.edgemac", "com.brave.Browser", "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera"]
    var isBrowser: Bool { Self.browsers.contains(bundle) }
}

// MARK: - store

struct MenuEntry: Codable {
    var path: [String]
    var enabled: Bool
    var shortcut: String?
    var title: String { path.last ?? "" }
    var display: String { path.joined(separator: " > ") + (shortcut.map { " (\($0))" } ?? "") }
}

struct Landmark: Codable {
    var scope: String            // "" = whole app; a site ("github.com") for elements inside a web page
    var role: String
    var subrole: String?
    var label: String            // the element's name when last seen
    var identifier: String?
    var ancestry: String         // nearest non-group ancestor roles, outermost first: "AXToolbar>AXButton"
    var dx: Double, dy: Double   // center offset from the window's top-left (points)
    var dxr: Double              // center offset from the window's right edge (points; for right-aligned toolbars)
    var w: Double, h: Double
    var aliases: [String]        // what the planner called it ("profile button", "gym playlist")
    var hits: Int
    var misses: Int
    var last: Double             // unix seconds
}

struct Note: Codable {
    var scope: String            // "" = whole app; a site for browsers
    var text: String
    var added: Double
    var uses: Int
}

struct AppKnowledge: Codable {
    var bundle: String
    var app: String
    var version: String = ""
    var menuVersion: String?     // app version the menu map was crawled for
    var menuCrawled: Double?
    var menu: [MenuEntry] = []
    var landmarks: [Landmark] = []
    var notes: [Note] = []
}

enum Knowledge {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("sight/apps", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// Off with SIGHT_APPMAP=0 (no reading or writing of learned knowledge).
    static let enabled = ProcessInfo.processInfo.environment["SIGHT_APPMAP"] != "0"

    nonisolated(unsafe) private static var cache: [String: (k: AppKnowledge, mtime: Date)] = [:]
    private static let lock = NSLock()

    static func file(_ bundle: String) -> URL {
        dir.appendingPathComponent(bundle.replacingOccurrences(of: "/", with: "_") + ".json")
    }

    /// The app's knowledge (re-read when another Sight process changed the file).
    static func load(_ app: AppRef) -> AppKnowledge {
        lock.lock(); defer { lock.unlock() }
        let f = file(app.bundle)
        let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        if let c = cache[app.bundle], c.mtime == mtime { return c.k }
        var k = (try? Data(contentsOf: f)).flatMap { try? JSONDecoder().decode(AppKnowledge.self, from: $0) }
            ?? AppKnowledge(bundle: app.bundle, app: app.name)
        k.app = app.name
        cache[app.bundle] = (k, mtime)
        return k
    }

    static func save(_ k: AppKnowledge) {
        guard enabled else { return }
        lock.lock(); defer { lock.unlock() }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let d = try? enc.encode(k) else { return }
        let f = file(k.bundle)
        try? d.write(to: f, options: .atomic)
        let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        cache[k.bundle] = (k, mtime)
    }

    /// Load, change, save.
    static func update(_ app: AppRef, _ change: (inout AppKnowledge) -> Void) {
        var k = load(app)
        change(&k)
        save(k)
    }
}

// MARK: - menu map

enum MenuMap {
    /// Bump when the crawl or its format changes: cached maps are crawled again.
    static let schema = 2

    /// The app's menu commands: cached for this app version, crawled through AX otherwise.
    static func entries(_ app: AppRef, refresh: Bool = false) -> [MenuEntry] {
        let k = Knowledge.load(app)
        let v = app.version + " #\(schema)"
        if !refresh, Knowledge.enabled, k.menuVersion == v, !k.menu.isEmpty { return k.menu }
        let t0 = Date()
        let items = crawl(app.pid)
        log("menu crawl \(app.name): \(items.count) items in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        guard !items.isEmpty else { return k.menu }
        Knowledge.update(app) { k in
            k.menu = items; k.menuVersion = v; k.version = app.version; k.menuCrawled = Date().timeIntervalSince1970
        }
        return items
    }

    // AX attribute batch read for menu items.
    private static let attrNames = [kAXRoleAttribute, kAXTitleAttribute, kAXEnabledAttribute, kAXMenuItemCmdCharAttribute,
                                    kAXMenuItemCmdModifiersAttribute, kAXMenuItemCmdVirtualKeyAttribute, kAXChildrenAttribute] as CFArray

    private struct Raw { var role = "", title = "", enabled = true, char: String?, mods = 0, vkey: Int?, kids: [AXUIElement] = [] }

    private static func read(_ el: AXUIElement) -> Raw? {
        var ref: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, attrNames, [], &ref) == .success,
              let v = ref as? [AnyObject], v.count == 7 else { return nil }
        func ok(_ o: AnyObject) -> Bool { CFGetTypeID(o) != AXValueGetTypeID() }   // missing attributes come back as AXValue errors
        var r = Raw()
        r.role = ok(v[0]) ? (v[0] as? String ?? "") : ""
        r.title = ok(v[1]) ? (v[1] as? String ?? "") : ""
        r.enabled = ok(v[2]) ? ((v[2] as? Bool) ?? true) : true
        r.char = ok(v[3]) ? (v[3] as? String).flatMap { $0.isEmpty ? nil : $0 } : nil
        r.mods = ok(v[4]) ? ((v[4] as? Int) ?? 0) : 0
        r.vkey = ok(v[5]) ? (v[5] as? Int) : nil
        r.kids = ok(v[6]) ? ((v[6] as? [AXUIElement]) ?? []) : []
        return r
    }

    static func menuBar(_ pid: pid_t) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.8)
        return AX.attr(appEl, kAXMenuBarAttribute)
    }

    /// Top-level menus (minus the Apple menu) and their items, up to 3 levels deep.
    static func crawl(_ pid: pid_t, maxItems: Int = 1500) -> [MenuEntry] {
        guard let bar = menuBar(pid) else { return [] }
        let tops: [AXUIElement] = AX.attr(bar, kAXChildrenAttribute) ?? []
        var out: [MenuEntry] = []
        func walk(_ menu: AXUIElement, _ prefix: [String], _ depth: Int) {
            let items: [AXUIElement] = AX.attr(menu, kAXChildrenAttribute) ?? []
            for it in items.prefix(80) {
                guard out.count < maxItems, let r = read(it) else { continue }
                let title = r.title.trimmingCharacters(in: .whitespaces)
                guard !title.isEmpty else { continue }   // separators, custom views
                let path = prefix + [title]
                let sub = r.kids.first   // AXMenu of a submenu
                if let sub, depth < 3 {
                    out.append(MenuEntry(path: path, enabled: r.enabled, shortcut: nil))
                    walk(sub, path, depth + 1)
                } else {
                    out.append(MenuEntry(path: path, enabled: r.enabled, shortcut: shortcut(r)))
                }
            }
        }
        for (i, top) in tops.enumerated() where i > 0 {   // 0 = the Apple menu (system commands)
            guard let r = read(top), !r.title.isEmpty, let menu = r.kids.first else { continue }
            walk(menu, [r.title], 1)
        }
        return out
    }

    private static func shortcut(_ r: Raw) -> String? {
        var key: String?
        let fn: [UInt32: String] = [0xF700: "↑", 0xF701: "↓", 0xF702: "←", 0xF703: "→", 0xF728: "⌦", 0xF729: "Home", 0xF72B: "End",
                                    0xF72C: "PgUp", 0xF72D: "PgDn", 0x08: "⌫", 0x7F: "⌫", 0x09: "⇥", 0x0D: "↩", 0x03: "↩", 0x1B: "⎋"]
        if let c = r.char, let u = c.unicodeScalars.first?.value {
            if let f = fn[u] { key = f }
            else if (0xF704...0xF70F).contains(u) { key = "F\(u - 0xF703)" }
            else if u >= 0x20, u < 0xE000 || u > 0xF8FF { key = c == " " ? "Space" : c.uppercased() }
        }
        if key == nil, let vk = r.vkey {
            key = [0x24: "↩", 0x30: "⇥", 0x31: "Space", 0x33: "⌫", 0x35: "⎋", 0x75: "⌦", 0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑",
                   0x73: "Home", 0x77: "End", 0x74: "PgUp", 0x79: "PgDn", 0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4",
                   0x60: "F5", 0x61: "F6", 0x62: "F7", 0x64: "F8", 0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12"][vk]
        }
        guard let key else { return nil }
        var m = ""
        if r.mods & 4 != 0 { m += "⌃" }
        if r.mods & 2 != 0 { m += "⌥" }
        if r.mods & 1 != 0 { m += "⇧" }
        if r.mods & 8 == 0 { m += "⌘" }
        return m + key
    }

    static func norm(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Ranked menu entries for "Duplicate Tab" or "File > New Window" (fuzzy). Submenu headers are skipped.
    static func match(_ query: String, in items: [MenuEntry]) -> [(entry: MenuEntry, score: Double)] {
        let parts = query.components(separatedBy: CharacterSet(charactersIn: ">→›"))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let leaf = parts.last else { return [] }
        let parents = parts.dropLast()
        let headers = Set(items.filter { e in items.contains { $0.path.count > e.path.count && Array($0.path.prefix(e.path.count)) == e.path } }.map { $0.path })
        var out: [(MenuEntry, Double)] = []
        for e in items where !headers.contains(e.path) {
            let t = norm(e.title), l = norm(leaf)
            var s = t == l ? 1.2 : Match.score(query: leaf, name: e.title)
            if s < 0.5 { continue }
            for p in parents {   // every given parent must match some menu on the path
                let best = e.path.dropLast().map { norm($0) == norm(p) ? 1.0 : Match.score(query: p, name: $0) }.max() ?? 0
                if best < 0.6 { s = 0; break }
                s += 0.05 * best
            }
            if s < 0.5 { continue }
            if e.enabled { s += 0.05 }
            s -= 0.02 * Double(e.path.count - 2)
            out.append((e, s))
        }
        return out.sorted { $0.1 > $1.1 }
    }

    /// The live menu item for a path (menu bar → menus → item); nil if it isn't there now.
    static func liveItem(_ pid: pid_t, path: [String]) -> AXUIElement? {
        guard let bar = menuBar(pid), !path.isEmpty else { return nil }
        var container: AXUIElement = bar
        for (i, name) in path.enumerated() {
            var kids: [AXUIElement] = AX.attr(container, kAXChildrenAttribute) ?? []
            if i > 0, kids.count == 1, let only = kids.first, (AX.attr(only, kAXRoleAttribute) as String?) == "AXMenu" {
                kids = AX.attr(only, kAXChildrenAttribute) ?? []
            }
            guard let hit = kids.first(where: { norm(AX.attr($0, kAXTitleAttribute) ?? "") == norm(name) }) else { return nil }
            if i == path.count - 1 { return hit }
            // Step into its menu.
            let sub: [AXUIElement] = AX.attr(hit, kAXChildrenAttribute) ?? []
            guard let m = sub.first else { return nil }
            container = m
        }
        return nil
    }

    static func isEnabled(_ el: AXUIElement) -> Bool { (AX.attr(el, kAXEnabledAttribute) as Bool?) ?? true }

    /// Commands every Mac app has; the planner knows them (and their shortcuts) already.
    static let universal: Set<String> = ["undo", "redo", "cut", "copy", "paste", "select all", "delete", "minimize", "zoom",
                                         "bring all to front", "enter full screen", "exit full screen", "close window", "print",
                                         "page setup", "start dictation", "emoji & symbols", "autofill", "services", "quit",
                                         "hide others", "show all", "fill", "center", "centre", "move & resize", "full screen tile", "writing tools",
                                         "spelling and grammar", "substitutions", "transformations", "speech", "minimise", "minimise all", "zoom all"]

    /// Compact list of an app's commands for the planner (capped). The app menu (About, Settings,
    /// Hide, Quit) and the universal Edit/Window commands are left out.
    static func summary(_ items: [MenuEntry], maxChars: Int = 650) -> String {
        var byMenu: [(String, [MenuEntry])] = []
        let appMenu = items.first?.path.first
        let headers = Set(items.filter { $0.path.count == 3 }.map { $0.path[1] })
        for e in items where e.path.count == 2 && e.path[0] != appMenu && e.enabled && !headers.contains(e.title) {
            let t = norm(e.title)
            if universal.contains(t) || t.hasPrefix("hide ") || t.hasPrefix("quit ") { continue }
            if let i = byMenu.firstIndex(where: { $0.0 == e.path[0] }) {
                if !byMenu[i].1.contains(where: { norm($0.title) == t }) { byMenu[i].1.append(e) }
            } else { byMenu.append((e.path[0], [e])) }
        }
        var out = ""
        for (menu, es) in byMenu where !["Help", "History", "Bookmarks", "Window"].contains(menu) {
            // Shortcut-bearing commands first: they're the app's main verbs.
            let pick = (es.filter { $0.shortcut != nil } + es.filter { $0.shortcut == nil }).prefix(7)
            guard !pick.isEmpty else { continue }
            let line = "\(menu): " + pick.map { $0.title + ($0.shortcut.map { " \($0)" } ?? "") }.joined(separator: ", ")
            if out.count + line.count + 2 > maxChars { continue }
            out += (out.isEmpty ? "" : "; ") + line
        }
        return out
    }
}

/// Risky menu commands go through the same countdown/confirm as risky clicks.
extension Risk {
    static let menuWords = ["quit", "close all", "close other", "log out", "sign out", "shut down", "restart", "force quit",
                            "revert", "reset", "clear", "empty", "delete", "move to trash", "erase", "send", "discard",
                            "remove", "uninstall", "archive", "post", "publish", "pay", "buy", "purchase"]

    static func forMenu(_ path: [String]) -> String? {
        let t = MenuMap.norm(path.last ?? "")
        if let w = menuWords.first(where: { w in t == w || t.hasPrefix(w + " ") || t.contains(" " + w + " ") || t.hasSuffix(" " + w) }) {
            return "menu \(path.joined(separator: " > ")) (\(w))"
        }
        return forClick(label: path.last ?? "", role: nil).map { "menu \(path.joined(separator: " > ")): \($0)" }
    }
}

// MARK: - notes

enum Notes {
    static let maxPerScope = 15

    static func tokens(_ s: String) -> Set<String> { Set(Match.tokens(s).filter { $0.count > 2 }) }

    /// Adds a note, replacing a near-duplicate (the newer wording wins). Returns what happened.
    static func add(_ app: AppRef, scope: String, text raw: String) -> String {
        let text = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ").prefix(220))
        guard text.count >= 8 else { return "note too short" }
        var outcome = "saved"
        Knowledge.update(app) { k in
            let nt = tokens(text)
            if let i = k.notes.firstIndex(where: { n in
                guard n.scope == scope else { return false }
                let ot = tokens(n.text)
                let j = Double(nt.intersection(ot).count) / Double(max(1, nt.union(ot).count))
                return j >= 0.6 || MenuMap.norm(n.text) == MenuMap.norm(text)
            }) {
                k.notes[i].text = text; k.notes[i].added = Date().timeIntervalSince1970
                outcome = "updated an existing note"
                return
            }
            k.notes.append(Note(scope: scope, text: text, added: Date().timeIntervalSince1970, uses: 0))
            let mine = k.notes.indices.filter { k.notes[$0].scope == scope }
            if mine.count > maxPerScope {
                // Drop the least used, oldest.
                if let drop = mine.min(by: { (k.notes[$0].uses, k.notes[$0].added) < (k.notes[$1].uses, k.notes[$1].added) }) {
                    k.notes.remove(at: drop)
                    outcome = "saved (dropped the least used note to stay under \(maxPerScope))"
                }
            }
        }
        return outcome
    }

    static func list(_ app: AppRef, scope: String) -> [String] {
        Knowledge.load(app).notes.filter { $0.scope == scope }.map(\.text)
    }

    static func markUsed(_ app: AppRef, scope: String) {
        Knowledge.update(app) { k in for i in k.notes.indices where k.notes[i].scope == scope { k.notes[i].uses += 1 } }
    }
}
