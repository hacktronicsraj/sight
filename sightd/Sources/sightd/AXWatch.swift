import AppKit
import ApplicationServices
import Foundation

/// Accessibility notifications from the app being acted on: a cheap, exact "something changed"
/// signal that complements the live screen (which is coarse and lags a frame or two).
/// One AXObserver per app, subscribed once and kept (at most `maxApps`), on a private run-loop
/// thread. Settle asks "what fired since t?"; browsers are also asked whether a page is loading.
final class AXWatch: @unchecked Sendable {
    static let shared = AXWatch()

    static let notifications: [String] = [
        kAXValueChangedNotification, kAXFocusedUIElementChangedNotification, kAXUIElementDestroyedNotification,
        kAXCreatedNotification, kAXTitleChangedNotification, kAXLayoutChangedNotification,
        kAXSelectedChildrenChangedNotification, kAXSelectedRowsChangedNotification, kAXSelectedTextChangedNotification,
        kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
        kAXRowCountChangedNotification, kAXMenuOpenedNotification, kAXMenuClosedNotification,
        kAXSheetCreatedNotification, "AXLoadComplete", "AXExpandedChanged",
    ]
    static let maxApps = 8

    struct Event { let t: Double; let pid: pid_t; let name: String; let key: Int }

    private let lock = NSLock()
    private var observers: [pid_t: (obs: AXObserver, used: Double)] = [:]
    private var pending: Set<pid_t> = []
    private var events: [Event] = []
    private var runLoop: CFRunLoop?
    private let ready = DispatchSemaphore(value: 0)
    var disabled: Bool { ProcessInfo.processInfo.environment["SIGHT_AXWATCH"] == "0" || !AX.trusted }

    private init() {
        let th = Thread { [weak self] in
            self?.runLoop = CFRunLoopGetCurrent()
            // Keep the run loop alive with no sources yet.
            let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 1e9, 1e9, 0, 0) { _ in }
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
            self?.ready.signal()
            CFRunLoopRun()
        }
        th.name = "sight.axwatch"
        th.qualityOfService = .userInitiated
        th.start()
        ready.wait()
    }

    static func now() -> Double { Date.timeIntervalSinceReferenceDate }

    /// Subscribe to `pid`'s notifications (once; asynchronous, returns at once).
    func ensure(_ pid: pid_t) {
        guard pid > 0, !disabled else { return }
        lock.lock()
        if observers[pid] != nil { observers[pid]!.used = Self.now(); lock.unlock(); return }
        if pending.contains(pid) { lock.unlock(); return }
        pending.insert(pid)
        lock.unlock()
        guard let rl = runLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [self] in subscribe(pid) }
        CFRunLoopWakeUp(rl)
    }

    func ensureFront() { if let p = NSWorkspace.shared.frontmostApplication?.processIdentifier { ensure(p) } }

    private func subscribe(_ pid: pid_t) {
        defer { lock.lock(); pending.remove(pid); lock.unlock() }
        var obs: AXObserver?
        let cb: AXObserverCallback = { _, el, note, refcon in
            guard let refcon else { return }
            let me = Unmanaged<AXWatch>.fromOpaque(refcon).takeUnretainedValue()
            var pid: pid_t = 0
            AXUIElementGetPid(el, &pid)
            me.record(Event(t: AXWatch.now(), pid: pid, name: note as String, key: Int(CFHash(el))))
        }
        guard AXObserverCreate(pid, cb, &obs) == .success, let obs else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let me = Unmanaged.passUnretained(self).toOpaque()
        var ok = 0
        for n in Self.notifications where AXObserverAddNotification(obs, app, n as CFString, me) == .success { ok += 1 }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
        lock.lock()
        observers[pid] = (obs, Self.now())
        // Forget the least recently used app past the cap, and apps that quit.
        var drop = observers.keys.filter { NSRunningApplication(processIdentifier: $0) == nil }
        if observers.count - drop.count > Self.maxApps,
           let old = observers.filter({ !drop.contains($0.key) }).min(by: { $0.value.used < $1.value.used })?.key { drop.append(old) }
        let gone = drop.compactMap { observers.removeValue(forKey: $0)?.obs }
        lock.unlock()
        for o in gone { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(o), .defaultMode) }
        log("axwatch: pid \(pid) subscribed to \(ok) notifications")
    }

    private func record(_ e: Event) {
        lock.lock(); defer { lock.unlock() }
        events.append(e)
        if events.count > 4000 { events.removeFirst(events.count - 3000) }
    }

    func subscribed(_ pid: pid_t) -> Bool { lock.lock(); defer { lock.unlock() }; return observers[pid] != nil }

    struct Activity {
        var first: Double?, last: Double?, count = 0, names: Set<String> = [], times: [Double] = []
        /// When a page finished loading (AXLoadComplete) after t0, if it did.
        var loadComplete: Double?
    }

    /// What fired in `pid` after `t0`, without sources that were already repeating before it
    /// (a playing video's time slider) or that keep repeating after it (more than 3 times):
    /// those are animation, not the app reacting.
    func activity(pid: pid_t, since t0: Double) -> Activity {
        lock.lock(); defer { lock.unlock() }
        var a = Activity()
        guard let start = events.lastIndex(where: { $0.t <= t0 - 2 }).map({ $0 + 1 }) ?? (events.isEmpty ? nil : 0) else { return a }
        var before = Set<Int>(), seen: [Int: Int] = [:]
        for e in events[start...] where e.pid == pid {
            let k = e.key &* 31 &+ e.name.hashValue
            if e.t <= t0 { before.insert(k); continue }
            if e.name == "AXLoadComplete" { a.loadComplete = e.t }
            if before.contains(k) { continue }
            seen[k, default: 0] += 1
            if seen[k]! > 3 { continue }
            a.count += 1
            if a.first == nil { a.first = e.t }
            a.last = e.t
            a.times.append(e.t)
            a.names.insert(e.name)
        }
        return a
    }

    // MARK: browsers

    static let browsers: Set<String> = ["com.google.Chrome", "com.google.Chrome.canary", "com.apple.Safari", "com.apple.SafariTechnologyPreview",
                                        "company.thebrowser.Browser", "com.brave.Browser", "com.microsoft.edgemac", "org.chromium.Chromium",
                                        "com.vivaldi.Vivaldi", "com.operasoftware.Opera"]

    static func isBrowser(_ pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map { browsers.contains($0) } ?? false
    }

    private var webAreas: [pid_t: (win: Int, el: AXUIElement)] = [:]

    /// Is the browser's front tab loading? Chrome and Safari expose AXLoaded, AXLoadingProgress and
    /// AXElementBusy on the page's web area (the old page keeps saying "loaded" until the new one
    /// commits, so this only sees the second half of a navigation). nil = no web area found.
    func pageLoading(pid: pid_t) -> Bool? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let win: AXUIElement = Self.attr(app, kAXFocusedWindowAttribute) else { return nil }
        let wk = Int(CFHash(win))
        lock.lock(); var web = webAreas[pid]; lock.unlock()
        var swapped = false
        if let w = web, w.win != wk || (Self.attr(w.el, kAXRoleAttribute) as String?) != "AXWebArea" { swapped = w.win == wk; web = nil }
        if web == nil {
            // A navigation swaps the web area; while it's swapped out there is none for a moment.
            guard let el = Self.findWebArea(win) else {
                lock.lock(); webAreas[pid] = nil; lock.unlock()
                return swapped ? true : nil
            }
            web = (wk, el)
            lock.lock(); webAreas[pid] = web; lock.unlock()
        }
        let w = web!.el
        AXUIElementSetMessagingTimeout(w, 0.2)
        if let p = (Self.attr(w, "AXLoadingProgress") as NSNumber?)?.doubleValue, p < 1 { return true }
        if let l = (Self.attr(w, "AXLoaded") as NSNumber?)?.boolValue, !l { return true }
        if let b = (Self.attr(w, "AXElementBusy") as NSNumber?)?.boolValue, b { return true }
        return false
    }

    /// The page's web area, breadth first, skipping browser UI pages (Chrome's omnibox popup is a
    /// chrome:// web area of its own).
    static func findWebArea(_ win: AXUIElement, budget: Double = 0.15) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(win, 0)], i = 0
        let end = Date().addingTimeInterval(budget)
        while i < queue.count, i < 600, Date() < end {
            let (el, d) = queue[i]; i += 1
            AXUIElementSetMessagingTimeout(el, 0.2)
            if (attr(el, kAXRoleAttribute) as String?) == "AXWebArea" {
                let url = (attr(el, kAXURLAttribute) as URL?)?.absoluteString ?? (attr(el, kAXURLAttribute) as String?) ?? ""
                if !url.hasPrefix("chrome://"), !url.hasPrefix("chrome-untrusted://") { return el }
                continue
            }
            if d < 14, let kids: [AXUIElement] = attr(el, kAXChildrenAttribute) { queue += kids.map { ($0, d + 1) } }
        }
        return nil
    }

    /// True when a browser's address bar has keyboard focus: Return there starts a page load.
    static func addressBarFocused() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication, let b = app.bundleIdentifier, browsers.contains(b) else { return false }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.2)
        guard let el: AXUIElement = attr(appEl, kAXFocusedUIElementAttribute) else { return false }
        AXUIElementSetMessagingTimeout(el, 0.2)
        let role: String = attr(el, kAXRoleAttribute) ?? ""
        return ["AXTextField", "AXComboBox"].contains(role) && !AX.inWebArea(el)
    }

    // MARK: quick text read

    /// The front window's text, read fast for wait_for: one batched AX call per element, breadth
    /// first, stopping at `budget` seconds or `maxNodes`. Each item: role, name (title, description
    /// or string value) and frame. `complete` is false when it stopped early.
    static func frontTexts(budget: Double = 0.15, maxNodes: Int = 2500) -> (items: [Located], complete: Bool) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return ([], true) }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.3)
        guard let win: AXUIElement = attr(appEl, kAXFocusedWindowAttribute) else { return ([], true) }
        let names = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                     kAXChildrenAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
        let end = Date().addingTimeInterval(budget)
        var queue: [AXUIElement] = [win], i = 0, out: [Located] = []
        while i < queue.count {
            if i >= maxNodes || (i % 16 == 0 && Date() > end) { return (out, false) }
            let el = queue[i]; i += 1
            var ref: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, names, [], &ref) == .success, let v = ref as? [AnyObject], v.count == 7 else { continue }
            func str(_ o: AnyObject) -> String? { (o as? String).flatMap { $0.isEmpty ? nil : $0 } }
            let role = str(v[0]) ?? ""
            if let name = str(v[1]) ?? str(v[2]) ?? str(v[3]) {
                var pos = CGPoint.zero, size = CGSize.zero
                if CFGetTypeID(v[5]) == AXValueGetTypeID() { AXValueGetValue(v[5] as! AXValue, .cgPoint, &pos) }
                if CFGetTypeID(v[6]) == AXValueGetTypeID() { AXValueGetValue(v[6] as! AXValue, .cgSize, &size) }
                out.append(Located(text: String(name.prefix(300)), role: role, box: Box(x: pos.x, y: pos.y, w: size.width, h: size.height), source: "ax"))
            }
            if let kids = v[4] as? [AXUIElement] { queue += kids }
        }
        return (out, true)
    }

    static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &ref) == .success, let ref else { return nil }
        if T.self == AXUIElement.self { return (CFGetTypeID(ref) == AXUIElementGetTypeID()) ? (ref as! T) : nil }
        return ref as? T
    }
}
