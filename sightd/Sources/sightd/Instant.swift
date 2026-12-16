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

        // Apps (exact names only).
        if let g = m(s, "(?:open|launch|start)(?: up)? (?:the )?(.+?)(?: app)?"), let app = apps(g[1]) {
            return .init(name: "open:\(app)", action: .open(app), step: "Opening \(app)", done: "Opened \(app)")
        }
        if let g = m(s, "(?:switch|go|change|jump)(?: back| over)? to (?:the )?(.+?)(?: app)?"), let app = apps(g[1]) {
            return .init(name: "switch:\(app)", action: .switchTo(app), step: "Switching to \(app)", done: "Switched to \(app)")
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
        case .volume, .mute, .open, .switchTo: break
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
            ("scroll all the way down", "scroll-bottom"), ("page down", "page-down"), ("Page up.", "page-up"),
            ("pause", "play-pause"), ("Pause the video.", "play-pause"), ("play", "play-pause"), ("resume", "play-pause"),
            ("volume up", "volume-up"), ("turn the volume down", "volume-down"), ("Louder.", "volume-up"), ("mute", "mute"),
            ("unmute", "unmute"), ("undo", "undo"), ("Undo that.", "undo"), ("copy", "copy"), ("paste it", "paste"),
            ("open calculator", "open:Calculator"), ("Open TextEdit.", "open:TextEdit"), ("launch Safari", "open:Safari"),
            ("switch to Safari", "switch:Safari"), ("go to system settings", "switch:System Settings"), ("minimize", "minimize"),
            ("minimize this window", "minimize"), ("full screen", "fullscreen"), ("make it full screen", "fullscreen"),
            ("zoom in", "zoom-in"), ("Zoom out.", "zoom-out"), ("can you zoom in please", "zoom-in"),
            // Negatives: these must reach the model.
            ("scroll down to the comments and reply", nil), ("scroll down until you see the pricing", nil),
            ("open chrome and search for cats", nil), ("open chrome", nil), ("open my downloads folder", nil),
            ("close the window", nil), ("close safari", nil), ("quit safari", nil), ("go back and click the second link", nil),
            ("pause for a second then play the next one", nil), ("play the next video", nil), ("play some jazz", nil),
            ("copy this link and paste it in notes", nil), ("next", nil), ("what's on the screen", nil),
            ("search for scroll down", nil), ("go to youtube", nil), ("open a new tab and go to gmail", nil),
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
