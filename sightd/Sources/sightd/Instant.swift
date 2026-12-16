import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Instant commands: common one-liners ("next tab", "scroll down a bit", "open Calculator") run
/// directly, without the model, in tens of milliseconds. Conservative on purpose: the whole
/// utterance must match the grammar (after trimming punctuation and politeness), and the command
/// must make sense in the front app (e.g. play/pause only in a media app or on YouTube, close tab
/// only in a browser with more than one tab). Anything else goes to Claude unchanged.
/// SIGHT_INSTANT=0 turns it off.
enum Instant {
    static var enabled: Bool { ProcessInfo.processInfo.environment["SIGHT_INSTANT"] != "0" }

    enum Action: Equatable {
        case key(String)               // a key combo for the front app
        case scroll(up: Bool, lines: Int)
        case pageKey(String)           // pageup/pagedown/home/end (not into a single-line field)
        case closeTab
        case back(Bool)                // true = back, false = forward
        case playPause
        case zoom(String)              // cmd+= / cmd+- / cmd+0, browsers and Preview only
        case volume(up: Bool)
        case mute(Bool)
        case open(String)              // installed app, exact name
        case switchTo(String)          // running or installed app, exact name
        case reload(hard: Bool)        // browsers: cmd+r / cmd+shift+r
        case newWindow(privately: Bool) // browsers and Finder: cmd+n / cmd+shift+n
        case closeWindow               // browsers cmd+shift+w; Finder & simple utility apps cmd+w (never quit)
        case navigate(String, app: String?)  // a clear URL/domain in the current tab: cmd+l, type, Return
        case openURL(String, app: String?)   // a URL in a new tab (front browser, the named one, or the default)
        case find(String)              // cmd+f and type (browsers, Preview, TextEdit)
        case media(Int32)              // media key (play/pause 16, next 17, previous 18) when Spotify/Music runs
        case folder(String)            // a standard folder in Finder (~/Downloads …)
    }

    struct Command: Equatable {
        let name: String     // stable id, for tests and the recorder: "scroll-down", "open:Calculator"
        let action: Action
        let step: String     // shown as the step event: "Scrolling down"
        let done: String     // final text: "Scrolled down"
    }

    // MARK: parse

    private static let prefixes = ["please ", "can you ", "could you ", "would you ", "will you ", "hey sight ", "ok sight ",
                                   "sight ", "okay ", "ok ", "just ", "now ", "go ahead and ", "quickly ", "kindly "]
    private static let suffixes = [" please", " for me", " now", " thanks", " thank you", " quickly", " again"]

    static func normalize(_ text: String) -> String {
        var s = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "-", with: " ")
        s = String(s.map { ".,!?;:\"“”()".contains($0) ? " " : $0 })
        s = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var changed = true
        while changed {
            changed = false
            for p in prefixes where s.hasPrefix(p) { s.removeFirst(p.count); changed = true }
            for x in suffixes where s.hasSuffix(x) { s.removeLast(x.count); changed = true }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    private static func m(_ s: String, _ pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$"),
              let r = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<r.numberOfRanges).map { i in Range(r.range(at: i), in: s).map { String(s[$0]) } ?? "" }
    }

    /// Phrase → command, or nil (→ the model). `apps` resolves app names (exact, case-insensitive).
    static func parse(_ text: String, apps: (String) -> String? = { installedApp($0) }) -> Command? {
        if let c = parseWeb(text) { return c }
        let s = normalize(text)
        guard !s.isEmpty, s.count <= 60 else { return nil }
        let goTo = "(?:go to |switch to |move to |go back to |switch back to )?(?:the )?"

        if m(s, goTo + "next tab|tab right") != nil { return .init(name: "next-tab", action: .key("ctrl+tab"), step: "Pressing ⌃Tab", done: "Next tab") }
        if m(s, goTo + "(?:previous|prev) tab|tab left") != nil {
            return .init(name: "prev-tab", action: .key("ctrl+shift+tab"), step: "Pressing ⌃⇧Tab", done: "Previous tab")
        }
        if m(s, "(?:open |make |create )?(?:a )?new tab") != nil { return .init(name: "new-tab", action: .key("cmd+t"), step: "Pressing ⌘T", done: "Opened a new tab") }
        if m(s, "close (?:this |the |current |the current )?tab") != nil { return .init(name: "close-tab", action: .closeTab, step: "Pressing ⌘W", done: "Closed the tab") }
        if m(s, "(?:go )?back(?: a page| one page)?|(?:go to the )?previous page") != nil { return .init(name: "back", action: .back(true), step: "Pressing ⌘[", done: "Went back") }
        if m(s, "(?:go )?forward(?: a page| one page)?") != nil { return .init(name: "forward", action: .back(false), step: "Pressing ⌘]", done: "Went forward") }

        // Scrolling.
        let amount = "(?: (a bit|a little|a little bit|slightly|a tiny bit|a touch|a lot|a bunch|more|some more|a bit more|a little more|further))?"
        if let g = m(s, "scroll (down|up)(?: the page)? (two|2|three|3|four|4|five|5) times") {
            let up = g[1] == "up"
            let n = ["two": 2, "2": 2, "three": 3, "3": 3, "four": 4, "4": 4, "five": 5, "5": 5][g[2]] ?? 1
            return .init(name: up ? "scroll-up" : "scroll-down", action: .scroll(up: up, lines: 10 * n),
                         step: "Scrolling \(up ? "up" : "down") ×\(n)", done: "Scrolled \(up ? "up" : "down")")
        }
        if let g = m(s, "(?:scroll|go) (down|up)" + amount) ?? m(s, "scroll (down|up) the page" + amount) {
            let up = g[1] == "up"
            let a = g[2]
            let lines = a.contains("lot") || a.contains("bunch") ? 25 : (a.contains("bit") || a.contains("little") || a.contains("slightly") || a.contains("touch")) ? 4 : 10
            return .init(name: up ? "scroll-up" : "scroll-down", action: .scroll(up: up, lines: lines),
                         step: "Scrolling \(up ? "up" : "down")", done: "Scrolled \(up ? "up" : "down")")
        }
        if m(s, "(?:scroll|go|jump|skip) (?:all the way )?(?:up )?to (?:the )?top(?: of (?:the )?(?:page|document|list))?|scroll all the way up|(?:go to )?(?:the )?top of (?:the )?page") != nil {
            return .init(name: "scroll-top", action: .pageKey("home"), step: "Pressing Home", done: "Scrolled to the top")
        }
        if m(s, "(?:scroll|go|jump|skip) (?:all the way )?(?:down )?to (?:the )?(?:bottom|end)(?: of (?:the )?(?:page|document|list))?|scroll all the way down|(?:go to )?(?:the )?bottom of (?:the )?page") != nil {
            return .init(name: "scroll-bottom", action: .pageKey("end"), step: "Pressing End", done: "Scrolled to the bottom")
        }
        if let g = m(s, "(?:scroll |go )?(?:one |a )?page (down|up)") {
            let up = g[1] == "up"
            return .init(name: up ? "page-up" : "page-down", action: .pageKey(up ? "pageup" : "pagedown"),
                         step: "Pressing Page \(up ? "Up" : "Down")", done: "Paged \(up ? "up" : "down")")
        }

        // Media.
        if m(s, "(?:pause|play|resume|unpause|play pause|toggle play(?:back)?)(?: (?:it|this|the video|the song|the music|the track|playback|the podcast|music))?") != nil {
            return .init(name: "play-pause", action: .playPause, step: "Play/pause", done: s.hasPrefix("pause") ? "Paused" : "Play/pause toggled")
        }
        if let g = m(s, "(?:turn )?(?:the )?volume (up|down)(?: a bit| a little)?|turn (?:it|the volume|the sound|the audio) (up|down)(?: a bit| a little)?|(louder|quieter|softer)") {
            let up = g[1] == "up" || g[2] == "up" || g[3] == "louder"
            return .init(name: up ? "volume-up" : "volume-down", action: .volume(up: up), step: "Volume \(up ? "up" : "down")", done: "Volume \(up ? "up" : "down")")
        }
        if let g = m(s, "(mute|unmute)(?: (?:the )?(?:sound|audio|volume|mac|computer|it))?") {
            let on = g[1] == "mute"
            return .init(name: on ? "mute" : "unmute", action: .mute(on), step: on ? "Muting" : "Unmuting", done: on ? "Muted" : "Unmuted")
        }

        // Editing.
        if m(s, "undo(?: that| it| this| the last (?:change|thing|step))?") != nil { return .init(name: "undo", action: .key("cmd+z"), step: "Pressing ⌘Z", done: "Undone") }
        if m(s, "redo(?: that| it| this)?") != nil { return .init(name: "redo", action: .key("cmd+shift+z"), step: "Pressing ⌘⇧Z", done: "Redone") }
        if m(s, "copy(?: that| it| this| the selection| the selected text)?") != nil { return .init(name: "copy", action: .key("cmd+c"), step: "Pressing ⌘C", done: "Copied") }
        if m(s, "paste(?: it| that| this| here)?") != nil { return .init(name: "paste", action: .key("cmd+v"), step: "Pressing ⌘V", done: "Pasted") }

        // Windows.
        if m(s, "minimi[sz]e(?: (?:this|the|the current))?(?: window| it| app)?") != nil {
            return .init(name: "minimize", action: .key("cmd+m"), step: "Pressing ⌘M", done: "Minimized")
        }
        if m(s, "(?:make (?:it|this|the window|this window) |go |enter |toggle )?full ?screen(?: mode)?") != nil {
            return .init(name: "fullscreen", action: .key("ctrl+cmd+f"), step: "Pressing ⌃⌘F", done: "Toggled full screen")
        }
        if let g = m(s, "zoom (in|out)(?: a bit| a little| more)?") {
            let inn = g[1] == "in"
            return .init(name: inn ? "zoom-in" : "zoom-out", action: .zoom(inn ? "cmd+=" : "cmd+-"), step: "Zooming \(g[1])", done: "Zoomed \(g[1])")
        }
        if m(s, "reset (?:the )?zoom|actual size|zoom to (?:100|a hundred)(?: percent| %)?") != nil {
            return .init(name: "zoom-reset", action: .zoom("cmd+0"), step: "Pressing ⌘0", done: "Zoom reset")
        }

        // Browser pages and windows.
        if let g = m(s, "(hard )?(?:reload|refresh)(?: (?:the |this )?(?:page|tab|website|site))?") {
            let hard = !g[1].isEmpty
            return .init(name: hard ? "hard-reload" : "reload", action: .reload(hard: hard), step: hard ? "Pressing ⌘⇧R" : "Pressing ⌘R", done: "Reloaded")
        }
        if let g = m(s, "(?:open |make |create )?(?:a )?new (incognito |private )?window") {
            let priv = !g[1].isEmpty
            return .init(name: priv ? "new-private-window" : "new-window", action: .newWindow(privately: priv),
                         step: priv ? "Pressing ⌘⇧N" : "Pressing ⌘N", done: priv ? "Opened a private window" : "Opened a new window")
        }
        if m(s, "close (?:this |the |current |the current )?window") != nil {
            return .init(name: "close-window", action: .closeWindow, step: "Closing the window", done: "Closed the window")
        }
        // Find on the page: "find pricing", "find refund policy on this page", "search this page for X".
        if let g = m(s, "(?:find|search for|look for) (.+?) (?:on|in) (?:this|the) (?:page|document|pdf)|(?:search|find in) (?:this|the) (?:page|document) for (.+)|find on (?:the )?page (.+)|find (.+)") {
            let explicit = g[4].isEmpty
            let what = [g[1], g[2], g[3], g[4]].first { !$0.isEmpty } ?? ""
            let w = what.split(separator: " ")
            let stop: Set<String> = ["the", "a", "an", "my", "me", "out", "where", "how", "what", "which", "all", "some", "any", "and", "to",
                                     "for", "in", "on", "near", "from", "with", "about", "it", "this", "that", "files", "file", "folder"]
            let okLen = explicit ? w.count <= 6 : w.count <= 3
            if okLen, !w.isEmpty, explicit || !w.contains(where: { stop.contains(String($0)) }) {
                return .init(name: "find", action: .find(what), step: "Finding \"\(what)\" on the page", done: "Searching the page for \"\(what)\"")
            }
        }

        // Music (Spotify / Music, by media key: no focus change).
        if m(s, "(?:play|pause|resume|unpause) (?:the )?(?:spotify|music on spotify|spotify music)|spotify (?:play|pause|resume)") != nil {
            return .init(name: "media-playpause", action: .media(16), step: "Play/pause", done: "Play/pause toggled")
        }
        if m(s, "(?:play |go to |skip to )?(?:the )?next (?:song|track)(?: on spotify)?|skip (?:this |the )?(?:song|track)") != nil {
            return .init(name: "media-next", action: .media(17), step: "Next track", done: "Next track")
        }
        if m(s, "(?:play |go to |go back to )?(?:the )?(?:previous|prev|last) (?:song|track)(?: on spotify)?|go back a (?:song|track)") != nil {
            return .init(name: "media-previous", action: .media(18), step: "Previous track", done: "Previous track")
        }

        // Standard folders in Finder.
        if let g = m(s, "(?:in finder )?(?:open|show|go to|show me)(?: up)?(?: my| the)? (downloads|documents|desktop|applications|home|pictures|movies|music)(?: folder)?(?: in finder)?"),
           s.contains("folder") || s.contains("finder") || g[1] == "downloads" || g[1] == "documents" {
            let name = g[1].prefix(1).uppercased() + g[1].dropFirst()
            return .init(name: "folder:\(name)", action: .folder(g[1] == "home" ? "" : name), step: "Opening \(name) in Finder", done: "Opened \(name)")
        }

        // Apps (exact names only).
        if let g = m(s, "(?:open|launch|start)(?: up)? (?:the )?(.+?)(?: app)?"), let app = apps(g[1]) {
            return .init(name: "open:\(app)", action: .open(app), step: "Opening \(app)", done: "Opened \(app)")
        }
        if let g = m(s, "(?:switch|go|change|jump)(?: back| over)? to (?:the )?(.+?)(?: app)?"), let app = apps(g[1]) {
            return .init(name: "switch:\(app)", action: .switchTo(app), step: "Switching to \(app)", done: "Switched to \(app)")
        }
        return nil
    }

    /// Light normalization that keeps URLs intact (dots, slashes, dashes).
    static func normalizeKeepingURLs(_ text: String) -> String {
        var s = text.lowercased().replacingOccurrences(of: "’", with: "'")
        s = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        s = s.replacingOccurrences(of: " dot com", with: ".com").replacingOccurrences(of: " dot org", with: ".org")
            .replacingOccurrences(of: " dot net", with: ".net").replacingOccurrences(of: " dot io", with: ".io")
        let edge = CharacterSet(charactersIn: ".,!?;:\"“”() ")
        var changed = true
        while changed {
            changed = false
            let t = s.trimmingCharacters(in: edge)
            if t != s { s = t; changed = true }
            for p in prefixes where s.hasPrefix(p) { s.removeFirst(p.count); changed = true }
            for x in suffixes where s.hasSuffix(x) { s.removeLast(x.count); changed = true }
        }
        return s.replacingOccurrences(of: ", ", with: " ")
    }

    /// A clear URL or domain ("youtube.com", "github.com/apple", "https://example.org/x"); nil otherwise.
    static func cleanURL(_ u: String) -> String? {
        let tlds = "com|org|net|io|dev|ai|app|co|in|gov|edu|me|tv|uk|us|so|gg|xyz|info|news|tech|sh|fm|ly|to|be|de|fr|jp|ca|au|nl|es|it|ch|se|eu|cloud|site|page|blog"
        guard let g = m(u, "(https?://)?((?:[a-z0-9-]+\\.)+(?:" + tlds + "))(/[^\\s]*)?") else { return nil }
        return (g[1].isEmpty ? "https://" : g[1]) + g[2] + g[3]
    }

    private static func browserName(_ b: String) -> String? {
        switch b {
        case "chrome", "google chrome": return "Google Chrome"
        case "safari": return "Safari"
        case "arc": return "Arc"
        case "firefox": return "Firefox"
        case "brave", "brave browser": return "Brave Browser"
        case "edge", "microsoft edge": return "Microsoft Edge"
        default: return nil
        }
    }

    /// URLs and web searches, matched on text that keeps dots: "go to youtube.com", "open github.com in safari",
    /// "search lofi on youtube", "google best pizza", "open youtube and search for jazz".
    static func parseWeb(_ text: String) -> Command? {
        var s = normalizeKeepingURLs(text)
        guard !s.isEmpty, s.count <= 120 else { return nil }
        let inBrowser = "(?:google chrome|chrome|safari|arc|firefox|brave|edge)"
        var app: String?
        if let g = m(s, "in (" + inBrowser + ") (.+)") { app = browserName(g[1]); s = g[2] }
        if let g = m(s, "(.+) (?:in|on|using) (" + inBrowser + ")") { app = browserName(g[2]); s = g[1] }
        // Searches.
        func searchURL(_ engine: String, _ q: String) -> Command? {
            let q = q.trimmingCharacters(in: .whitespaces)
            let words = q.split(separator: " ")
            guard !words.isEmpty, words.count <= 10 else { return nil }
            // Compound requests ("cats and open the first one", "x then y") go to the model.
            if m(q, ".*\\b(?:then|and (?:open|click|play|tell|show|read|go|select|pick|watch|listen|download|send|copy|save|start|summari[sz]e))\\b.*") != nil { return nil }
            var allowed = CharacterSet.urlQueryAllowed; allowed.remove(charactersIn: "&+=?#")
            let enc = (q.addingPercentEncoding(withAllowedCharacters: allowed) ?? q).replacingOccurrences(of: "%20", with: "+")
            let url = engine == "youtube" ? "https://www.youtube.com/results?search_query=" + enc : "https://www.google.com/search?q=" + enc
            let site = engine == "youtube" ? "YouTube" : "Google"
            return .init(name: "search:\(engine)", action: .openURL(url, app: app), step: "Searching \(site) for \"\(q)\"",
                         done: "Searched \(site) for \"\(q)\"")
        }
        let eng = "(google|youtube)"
        if let g = m(s, "(?:search|look up|find)(?: for)? (.+?) on " + eng + "(?:\\.com)?") { return searchURL(g[2], g[1]) }
        if let g = m(s, "(?:search|look up)(?: on)? " + eng + "(?:\\.com)? for (.+)") { return searchURL(g[1], g[2]) }
        if let g = m(s, eng + "(?:\\.com)? search(?: for)? (.+)") { return searchURL(g[1], g[2]) }
        if let g = m(s, "(?:open|go to) " + eng + "(?:\\.com)? and search(?: for)? (.+)") { return searchURL(g[1], g[2]) }
        let products: Set<String> = ["chrome", "docs", "drive", "maps", "sheets", "calendar", "meet", "photos", "translate", "slides",
                                     "keep", "news", "earth", "classroom", "scholar", "analytics", "cloud", "home", "play", "pay",
                                     "lens", "gemini", "mail", "it", "that", "this", "account", "search", "flights", "forms", "sites"]
        if let g = m(s, "google (.+)"), let first = g[1].split(separator: " ").first, !products.contains(String(first)) {
            return searchURL("google", g[1])
        }
        // URLs: "go to X" navigates the current tab of the front browser; "open X" opens a new tab.
        if let g = m(s, "(?:go to|navigate to|take me to|visit|load|browse to|head to)(?: the)?(?: website| site| page)? (\\S+)"),
           let url = cleanURL(g[1]) {
            return .init(name: "go-to-url", action: .navigate(url, app: app), step: "Going to \(g[1])", done: "Went to \(g[1])")
        }
        if let g = m(s, "(?:open|launch|pull up|bring up)(?: up)?(?: the)?(?: website| site| page)? (\\S+)(?: in a new tab| in new tab)?|(?:open )?(?:a )?new tab (?:and |then )?(?:go to|open|load) (\\S+)"),
           let url = cleanURL(g[1].isEmpty ? g[2] : g[1]) {
            let shown = g[1].isEmpty ? g[2] : g[1]
            return .init(name: "open-url", action: .openURL(url, app: app), step: "Opening \(shown)", done: "Opened \(shown)")
        }
        return nil
    }

    // MARK: apps

    nonisolated(unsafe) private static var appCache: (at: Date, names: [String: String])?
    private static let appLock = NSLock()

    /// Installed app names (lowercased → real name), from the usual folders, cached for a minute.
    static func installedApps() -> [String: String] {
        appLock.lock(); defer { appLock.unlock() }
        if let c = appCache, Date().timeIntervalSince(c.at) < 60 { return c.names }
        var out: [String: String] = [:]
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                    "\(home)/Applications", "/System/Library/CoreServices/Applications"] {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".app") {
                let n = String(f.dropLast(4))
                if out[n.lowercased()] == nil { out[n.lowercased()] = n }
            }
        }
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular {
            if let n = a.localizedName, out[n.lowercased()] == nil { out[n.lowercased()] = n }
        }
        appCache = (Date(), out)
        return out
    }

    static func installedApp(_ name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !n.isEmpty, n.count <= 40 else { return nil }
        return installedApps()[n]
    }

    // MARK: run

    static let browsers: Set<String> = ["Safari", "Google Chrome", "Chrome", "Arc", "Firefox", "Microsoft Edge", "Brave Browser",
                                        "Vivaldi", "Opera", "Chromium", "Orion", "Zen", "Dia", "Safari Technology Preview"]
    static let mediaApps: Set<String> = ["Music", "Spotify", "TV", "Podcasts", "QuickTime Player", "IINA", "VLC"]
    static let historyApps: Set<String> = ["Finder", "System Settings", "App Store", "Tips", "Help Viewer"]
    /// Apps where cmd+w closes just the window and can't lose work.
    static let closeWindowApps: Set<String> = ["Finder", "System Settings", "Calculator", "Preview", "App Store", "Activity Monitor",
                                               "Dictionary", "Font Book", "Tips", "Help Viewer", "System Information"]

    enum Outcome { case done(String), stopped, error(String) }

    /// A command checked against the front app, ready to run.
    struct Prepared {
        let command: Command
        let combo: String?
        let front: NSRunningApplication?
    }

    /// Checks the command fits the front app. nil = doesn't fit: give it to the model.
    static func prepare(_ c: Command, privateApp: String? = nil) -> Prepared? {
        let front = NSWorkspace.shared.frontmostApplication
        let app = front?.localizedName ?? ""
        if let p = privateApp, !Privacy.matches(front, p) {
            // Private mode: only that app may be acted on (or brought forward); the model explains the rest.
            switch c.action {
            case .open(let a), .switchTo(let a): if !Privacy.matchesName(a, p) { return nil }
            default: return nil
            }
        }
        let focused = AX.focusedElement()
        let singleLine: Set<String> = ["AXTextField", "AXComboBox", "AXSearchField"]
        let typingInField = focused.map { singleLine.contains($0.role) || $0.subrole == "AXSearchField" || $0.subrole == "AXSecureTextField" } ?? false

        var combo: String?
        switch c.action {
        case .key(let k): combo = k
        case .pageKey(let k):
            if typingInField { return nil }
            combo = k
        case .closeTab:
            guard browsers.contains(app), tabCount() >= 2 else { return nil }
            combo = "cmd+w"
        case .back(let b):
            guard browsers.contains(app) || historyApps.contains(app) else { return nil }
            if typingInField { return nil }
            combo = b ? "cmd+[" : "cmd+]"
        case .playPause:
            if typingInField { return nil }
            if mediaApps.contains(app) { combo = "space" }
            else if browsers.contains(app), frontWindowTitle(front).localizedCaseInsensitiveContains("youtube") { combo = "k" }
            else { return nil }
        case .zoom(let k):
            guard browsers.contains(app) || app == "Preview" || app == "Maps" else { return nil }
            combo = k
        case .scroll:
            guard frontWindowBounds(front) != nil else { return nil }
        case .reload(let hard):
            guard browsers.contains(app) else { return nil }
            combo = hard ? "cmd+shift+r" : "cmd+r"
        case .newWindow(let priv):
            if priv {
                guard ["Google Chrome", "Chrome", "Safari", "Brave Browser", "Microsoft Edge", "Arc", "Vivaldi", "Chromium"].contains(app) else { return nil }
                combo = "cmd+shift+n"
            } else {
                guard browsers.contains(app) || app == "Finder" else { return nil }
                combo = "cmd+n"
            }
        case .closeWindow:
            if browsers.contains(app) { combo = "cmd+shift+w" }
            else if closeWindowApps.contains(app) { combo = "cmd+w" }
            else { return nil }
            guard frontWindowBounds(front) != nil else { return nil }
        case .navigate(_, let want):
            // Only into a browser that's in front (or the one named, if it is in front); else open a new tab.
            if browsers.contains(app), want == nil || want == app { combo = "cmd+l" }
        case .openURL: break
        case .find:
            guard browsers.contains(app) || ["Preview", "TextEdit"].contains(app) else { return nil }
            combo = "cmd+f"
        case .media:
            // Only when a music app runs (else the key may launch Music); never touches focus.
            guard NSWorkspace.shared.runningApplications.contains(where: { ["Spotify", "Music"].contains($0.localizedName ?? "") }) else { return nil }
        case .volume, .mute, .open, .switchTo, .folder: break
        }
        return Prepared(command: c, combo: combo, front: front)
    }

    /// Runs a prepared command with the usual checks. `since`: a stop requested after it cancels.
    static func execute(_ p: Prepared, since: UInt64) async -> Outcome {
        // Honour a stop; don't act while the user is mid-input (the Return or shortcut that
        // sent this command counts, so a short quiet gap is enough).
        if Signals.lastStopMs > since { return .stopped }
        if Signals.secondsSinceHuman < 0.3 {
            let deadline = Date().addingTimeInterval(10)
            while Signals.secondsSinceHuman < 0.3 {
                if Signals.lastStopMs > since { return .stopped }
                if Date() > deadline { return .error("You were using the Mac, so I didn't do it.") }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        let c = p.command
        do {
            switch c.action {
            case .scroll(let up, let lines):
                guard let b = frontWindowBounds(p.front) else { return .error("No window to scroll.") }
                Actions.scroll(x: b.midX, y: b.midY, dx: 0, dy: up ? -lines : lines)
            case .volume(let up):
                mediaKey(up ? 0 : 1)   // NX_KEYTYPE_SOUND_UP / _DOWN
            case .media(let k):
                mediaKey(k)
            case .folder(let name):
                let home = FileManager.default.homeDirectoryForCurrentUser
                let path = name == "Applications" ? "/Applications" : (name.isEmpty ? home : home.appendingPathComponent(name)).path
                try Actions.open(app: "Finder", url: path)
            case .navigate(let url, let app):
                if p.combo != nil {
                    try Actions.key("cmd+l"); usleep(80_000)
                    Actions.type(url.hasPrefix("https://") ? String(url.dropFirst(8)) : url)
                    try Actions.key("forwarddelete")   // drop an inline autocompletion
                    try Actions.key("return")
                } else {
                    try Actions.open(app: app ?? defaultBrowserIfRunningFront(p.front), url: url)
                }
            case .openURL(let url, let app):
                try Actions.open(app: app ?? defaultBrowserIfRunningFront(p.front), url: url)
            case .find(let what):
                try Actions.key("cmd+f"); usleep(150_000)
                try Actions.key("cmd+a")   // replace an earlier search
                Actions.type(what)
            case .mute(let on):
                try osascript("set volume output muted \(on)")
            case .open(let a), .switchTo(let a):
                if let r = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.lowercased() == a.lowercased() && $0.activationPolicy == .regular }) {
                    r.unhide()
                    r.activate(options: [.activateAllWindows])
                } else {
                    try Actions.open(app: a, url: nil)
                }
            default:
                if let combo = p.combo { try Actions.key(combo) }
            }
        } catch {
            return .error("\(error)")
        }
        return .done(c.done)
    }

    // MARK: helpers

    /// The front app if it's a browser (so a URL opens there, not in another default browser).
    static func defaultBrowserIfRunningFront(_ front: NSRunningApplication?) -> String? {
        guard let n = front?.localizedName, browsers.contains(n) else { return nil }
        return n
    }

    /// Front window frame (global points, top-left origin) of the front app, from the window server.
    static func frontWindowBounds(_ app: NSRunningApplication?) -> CGRect? {
        guard let pid = app?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
            if let d = w[kCGWindowBounds as String] as? [String: Any], let r = CGRect(dictionaryRepresentation: d as CFDictionary),
               r.width > 80, r.height > 80 { return r }
        }
        return nil
    }

    static func frontWindowTitle(_ app: NSRunningApplication?) -> String {
        guard let pid = app?.processIdentifier else { return "" }
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 0.3)
        var w: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXFocusedWindowAttribute as CFString, &w) == .success, let win = w else { return "" }
        var t: CFTypeRef?
        AXUIElementCopyAttributeValue(win as! AXUIElement, kAXTitleAttribute as CFString, &t)
        return (t as? String) ?? ""
    }

    /// Tabs in the front browser window (0 if they can't be counted: then close-tab goes to the model).
    static func tabCount() -> Int {
        let (_, nodes) = AX.frontmostWindow(maxNodes: 600, maxDepth: 12)
        // Chrome-style: AXTab / AXRadioButton children of an AXTabGroup; Safari: AXRadioButton with AXTabButton subrole.
        var n = nodes.filter { $0.subrole == "AXTabButton" || $0.role == "AXTab" }.count
        if n == 0 {
            if let i = nodes.firstIndex(where: { $0.role == "AXTabGroup" }) {
                let d = nodes[i].depth
                var k = i + 1
                while k < nodes.count, nodes[k].depth > d {
                    if nodes[k].depth == d + 1 && nodes[k].role == "AXRadioButton" { n += 1 }
                    k += 1
                }
            }
        }
        return n
    }

    /// Hardware media keys (volume), with the HUD. Marked as Sight's own input.
    static func mediaKey(_ key: Int32) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = Int((key << 16) | ((down ? 0xA : 0xB) << 8))
            guard let e = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                                             windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)?.cgEvent else { continue }
            e.setIntegerValueField(.eventSourceUserData, value: Signals.marker)
            e.post(tap: .cghidEventTap)
            usleep(10_000)
        }
    }

    static func osascript(_ script: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        try p.run(); p.waitUntilExit()
        if p.terminationStatus != 0 { throw SightError("osascript failed") }
    }

    // MARK: tests

    /// `sightd instant-test`: the grammar against known phrases (no actions are run).
    static func selfTest() -> Int32 {
        let apps: (String) -> String? = { ["calculator": "Calculator", "textedit": "TextEdit", "safari": "Safari",
                                           "system settings": "System Settings", "google chrome": "Google Chrome"][$0.lowercased()] }
        let cases: [(String, String?)] = [
            ("next tab", "next-tab"), ("Go to the next tab.", "next-tab"), ("please switch to the previous tab", "prev-tab"),
            ("previous tab", "prev-tab"), ("new tab", "new-tab"), ("Open a new tab, please.", "new-tab"),
            ("close this tab", "close-tab"), ("Close tab", "close-tab"), ("go back", "back"), ("Back.", "back"),
            ("go forward", "forward"), ("scroll down", "scroll-down"), ("Scroll down a bit.", "scroll-down"),
            ("can you scroll up a little", "scroll-up"), ("scroll to the top", "scroll-top"), ("go to the bottom of the page", "scroll-bottom"),
            ("scroll all the way down", "scroll-bottom"), ("scroll down three times", "scroll-down"), ("page down", "page-down"), ("Page up.", "page-up"),
            ("pause", "play-pause"), ("Pause the video.", "play-pause"), ("play", "play-pause"), ("resume", "play-pause"),
            ("volume up", "volume-up"), ("turn the volume down", "volume-down"), ("Louder.", "volume-up"), ("mute", "mute"),
            ("unmute", "unmute"), ("undo", "undo"), ("Undo that.", "undo"), ("copy", "copy"), ("paste it", "paste"),
            ("open calculator", "open:Calculator"), ("Open TextEdit.", "open:TextEdit"), ("launch Safari", "open:Safari"),
            ("switch to Safari", "switch:Safari"), ("go to system settings", "switch:System Settings"), ("minimize", "minimize"),
            ("minimize this window", "minimize"), ("full screen", "fullscreen"), ("make it full screen", "fullscreen"),
            ("zoom in", "zoom-in"), ("Zoom out.", "zoom-out"), ("can you zoom in please", "zoom-in"),
            // Negatives: these must reach the model.
            ("scroll down to the comments and reply", nil), ("scroll down until you see the pricing", nil),
            ("open chrome and search for cats", nil), ("open chrome", nil),
            ("close safari", nil), ("quit safari", nil), ("go back and click the second link", nil),
            ("pause for a second then play the next one", nil), ("play the next video", nil), ("play some jazz", nil),
            ("copy this link and paste it in notes", nil), ("next", nil), ("what's on the screen", nil),
            ("search for scroll down", nil), ("go to youtube", nil), ("open a new tab and go to gmail", nil),
            ("reload", "reload"), ("Refresh the page.", "reload"), ("hard refresh", "hard-reload"), ("new window", "new-window"),
            ("open a new incognito window", "new-private-window"), ("close the window", "close-window"), ("close this window", "close-window"),
            ("go to youtube.com", "go-to-url"), ("Go to github.com/apple.", "go-to-url"), ("take me to news.ycombinator.com", "go-to-url"),
            ("go to youtube dot com", "go-to-url"), ("open github.com", "open-url"), ("open youtube.com in safari", "open-url"),
            ("In Chrome open a new tab and go to github.com", "open-url"), ("open a new tab and go to https://example.org/x", "open-url"),
            ("search lofi hip hop on youtube", "search:youtube"), ("search youtube for 3blue1brown", "search:youtube"),
            ("In Google Chrome open youtube.com and search for lofi hip hop", "search:youtube"), ("google best pizza near me", "search:google"),
            ("search for weather in delhi on google", "search:google"), ("youtube search jazz piano", "search:youtube"),
            ("find pricing", "find"), ("find refund policy on this page", "find"), ("search this page for shipping", "find"),
            ("pause spotify", "media-playpause"), ("play spotify", "media-playpause"), ("next song", "media-next"), ("skip this song", "media-next"),
            ("previous track", "media-previous"), ("play the previous song", "media-previous"),
            ("In Finder open the Downloads folder", "folder:Downloads"), ("open my downloads folder", "folder:Downloads"), ("open downloads", "folder:Downloads"), ("show my desktop folder", "folder:Desktop"),
            // More negatives.
            ("close all windows", nil), ("close the app", nil), ("quit chrome", nil), ("reload the page and click login", nil),
            ("go to youtube.com and play the first video", nil), ("search youtube for cats and play the first one", nil),
            ("search google for flights then book the cheapest", nil), ("go to my profile", nil), ("go to settings", nil),
            ("go to the file readme.md", nil), ("find the cheapest flight to delhi", nil), ("find my iphone", nil),
            ("find a restaurant near me", nil), ("find out what this error means", nil), ("skip", nil), ("skip the ad", nil),
            ("google docs", nil), ("google chrome", nil), ("open google maps", nil), ("next", nil), ("open music", nil),
            ("open the music folder and play a song", nil), ("open github.com and sign in", nil), ("stop the music", nil),
            ("undo the last three changes in the document", nil), ("turn on dark mode", nil), ("zoom in on the chart", nil),
        ]
        var fails = 0
        let t0 = Date()
        for (phrase, want) in cases {
            let got = parse(phrase, apps: apps)?.name
            let ok = got == want
            if !ok { fails += 1 }
            print("\(ok ? "ok  " : "FAIL") \(phrase.padding(toLength: 44, withPad: " ", startingAt: 0)) → \(got ?? "model")\(ok ? "" : "  (want \(want ?? "model"))")")
        }
        let ms = Date().timeIntervalSince(t0) * 1000
        print("\(cases.count - fails)/\(cases.count) passed; parse \(String(format: "%.2f", ms / Double(cases.count))) ms per phrase")
        return fails == 0 ? 0 : 1
    }
}
