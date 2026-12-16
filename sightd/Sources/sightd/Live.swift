import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Live screen: a continuous low-resolution stream of the display with the front window,
/// reduced to a tiny luminance grid per frame. It answers "has the screen changed since t?"
/// and "wait until it settles", so actions wait exactly as long as the app needs instead of
/// fixed sleeps, and the next observe can be prepared while the planner thinks.
/// (Sight's counterpart to a live video feed; the planner never sees the frames.)
final class LiveScreen: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = LiveScreen()

    private let lock = NSLock()
    private var stream: SCStream?
    private var displayID: CGDirectDisplayID = 0
    private var displayBounds = CGRect.zero
    private var region: CGRect?             // global points; nil = whole display
    private var prev: [Float] = []
    private var lastBuffer: CVPixelBuffer?
    /// Per grid cell: when it last changed, and when its current run of changes began.
    private var cellLast: [Double] = [], cellRun: [Double] = []
    /// Recent frames that changed: which cells, and each cell's run start at that moment.
    private struct Change { let t: Double; let cells: [UInt16]; let runStart: [Double] }
    private var changes: [Change] = []
    /// Changes closer together than this continue a cell's run; a run longer than `animatedAfter`
    /// is continuous animation (a playing video, a spinner, a blinking caret).
    static let runGap = 0.6, animatedAfter = 1.0
    private var _lastChange = Date.distantPast
    private var _lastFrame = Date.distantPast
    private var starting = false
    private var privacyKey = ""             // private mode's app when the stream started
    private let queue = DispatchQueue(label: "sight.live")
    static let gridW = 40, gridH = 26

    var running: Bool { lock.lock(); defer { lock.unlock() }; return stream != nil && Date().timeIntervalSince(_lastFrame) < 2 }
    var lastChange: Date { lock.lock(); defer { lock.unlock() }; return _lastChange }
    var disabled: Bool { ProcessInfo.processInfo.environment["SIGHT_LIVE"] == "0" }

    /// Watch the area of this window (global points). Restarts the stream if it's on another display.
    func watch(_ window: CGRect?) {
        guard !disabled else { return }
        lock.lock()
        if Self.mode == "smart", window != region, let pb = lastBuffer {
            // New region: re-take the baseline from the last frame, so the switch itself doesn't
            // look like the screen changing (it used to, on the first action after an observe).
            let db = displayBounds
            queue.async { [self] in
                let grid = Self.signature(pb, region: window, display: db)
                lock.lock(); prev = grid; lock.unlock()
            }
        }
        region = window
        let needDisplay = window.flatMap { displayFor($0) } ?? CGMainDisplayID()
        let restart = stream == nil || needDisplay != displayID || (Privacy.app ?? "") != privacyKey
        let busy = starting
        if restart && !busy { privacyKey = Privacy.app ?? "" }
        lock.unlock()
        if restart && !busy { Task { await self.start(display: needDisplay) } }
    }

    private func displayFor(_ r: CGRect) -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8), n: UInt32 = 0
        CGGetActiveDisplayList(8, &ids, &n)
        return ids.prefix(Int(n)).max { a, b in
            let ia = CGDisplayBounds(a).intersection(r), ib = CGDisplayBounds(b).intersection(r)
            return (ia.isNull ? 0 : ia.width * ia.height) < (ib.isNull ? 0 : ib.width * ib.height)
        }
    }

    private func start(display: CGDirectDisplayID) async {
        lock.lock(); starting = true; let old = stream; stream = nil; lock.unlock()
        defer { lock.lock(); starting = false; lock.unlock() }
        if let old { try? await old.stopCapture() }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let d = content.displays.first(where: { $0.displayID == display }) ?? content.displays.first else { return }
            let cfg = SCStreamConfiguration()
            cfg.width = 480
            cfg.height = max(2, Int(480.0 * Double(d.height) / Double(max(1, d.width))))
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.showsCursor = false
            cfg.queueDepth = 3
            let filter = Privacy.filter(display: d, content: content) ?? SCContentFilter(display: d, excludingWindows: [])
            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            lock.lock(); stream = s; displayID = d.displayID; displayBounds = CGDisplayBounds(d.displayID); prev = []; lock.unlock()
        } catch {
            log("live: stream failed: \(error)")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock(); if self.stream === stream { self.stream = nil }; lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = sb.imageBuffer else { return }
        // Idle frames (nothing changed) are still delivered with status .idle; skip their pixels.
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = atts.first?[.status] as? Int, let st = SCFrameStatus(rawValue: raw), st != .complete {
            lock.lock(); _lastFrame = Date(); lock.unlock()
            return
        }
        lock.lock(); let reg = region; let db = displayBounds; lock.unlock()
        let grid = Self.signature(pb, region: reg, display: db)
        let now = Date()
        let t = now.timeIntervalSinceReferenceDate
        lock.lock()
        _lastFrame = now
        if prev.isEmpty || prev.count != grid.count || cellLast.count != grid.count {
            cellLast = [Double](repeating: 0, count: grid.count)
            cellRun = [Double](repeating: 0, count: grid.count)
        } else {
            var cells: [UInt16] = [], runs: [Double] = []
            for i in 0..<grid.count where abs(grid[i] - prev[i]) > 10 {
                // A cell that keeps changing (gaps under `runGap`) continues its run: that's animation.
                if t - cellLast[i] > Self.runGap { cellRun[i] = t }
                cellLast[i] = t
                cells.append(UInt16(i)); runs.append(cellRun[i])
            }
            if !cells.isEmpty {
                _lastChange = now
                changes.append(Change(t: t, cells: cells, runStart: runs))
                if changes.count > 600 { changes.removeFirst(changes.count - 450) }
            }
        }
        prev = grid
        lastBuffer = pb
        lock.unlock()
    }

    /// Average luminance of a gridW × gridH grid over the region (or the whole frame).
    static func signature(_ pb: CVPixelBuffer, region: CGRect?, display: CGRect) -> [Float] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let p = base.assumingMemoryBound(to: UInt8.self)
        var x0 = 0, y0 = 0, x1 = w, y1 = h
        if let r = region, display.width > 0 {
            let sx = Double(w) / display.width, sy = Double(h) / display.height
            let c = r.intersection(display)
            if !c.isNull, c.width > 20, c.height > 20 {
                x0 = max(0, Int((c.minX - display.minX) * sx)); x1 = min(w, Int((c.maxX - display.minX) * sx))
                y0 = max(0, Int((c.minY - display.minY) * sy)); y1 = min(h, Int((c.maxY - display.minY) * sy))
            }
        }
        var out = [Float](repeating: 0, count: gridW * gridH)
        let cw = max(1, (x1 - x0) / gridW), ch = max(1, (y1 - y0) / gridH)
        for gy in 0..<gridH {
            for gx in 0..<gridW {
                var sum = 0, n = 0
                // 3×3 samples per cell is enough to see real changes and ignore a blinking caret.
                for sy in 0..<3 {
                    let y = min(h - 1, y0 + gy * ch + (sy * 2 + 1) * ch / 6)
                    for sx in 0..<3 {
                        let x = min(w - 1, x0 + gx * cw + (sx * 2 + 1) * cw / 6)
                        let o = y * row + x * 4
                        sum += (Int(p[o]) + 2 * Int(p[o + 1]) + Int(p[o + 2])) / 4
                        n += 1
                    }
                }
                out[gy * gridW + gx] = Float(sum) / Float(max(1, n))
            }
        }
        return out
    }

    struct Settle {
        var changed: Bool; var waited: Double; var settled: Bool
        /// Why it ended: quiet, no-change, max, fallback (no live stream).
        var end = ""
    }

    /// SIGHT_SETTLE: smart (default: pixels + accessibility notifications + page-load state, an
    /// adaptive quiet window, animated regions ignored) or classic (pixels only, fixed windows).
    static let mode: String = (ProcessInfo.processInfo.environment["SIGHT_SETTLE"] ?? "smart").lowercased() == "classic" ? "classic" : "smart"

    struct Activity {
        var first: Double?, last: Double?
        var cells = 0, masked = 0
        /// Cells that were animating before t0 and have stopped since (a video paused).
        var stopped = 0
        var times: [Double] = []
    }

    /// Screen changes after t0 (reference-date seconds). Cells already animating continuously
    /// before t0 never count; with `maskNew`, neither do cells that began animating after t0 and
    /// have kept at it for over `animatedAfter` (a video that started, a spinner).
    func activity(since t0: Double, maskNew: Bool) -> Activity {
        lock.lock(); defer { lock.unlock() }
        var a = Activity()
        var seen = Set<UInt16>(), maskedSet = Set<UInt16>()
        var idx = changes.count
        while idx > 0, changes[idx - 1].t > t0 { idx -= 1 }
        for c in changes[idx...] {
            var live = false
            for (k, cell) in c.cells.enumerated() {
                let run = c.runStart[k]
                if c.t - run > Self.animatedAfter && (run < t0 || maskNew) { maskedSet.insert(cell); continue }
                live = true
                seen.insert(cell)
            }
            if live {
                if a.first == nil { a.first = c.t }
                a.last = c.t
                a.times.append(c.t)
            }
        }
        a.cells = seen.count
        a.masked = maskedSet.subtracting(seen).count
        // Animation that was running at t0 and has gone still for a while: that's a visible change too.
        let now = Date.timeIntervalSinceReferenceDate
        for i in 0..<cellLast.count where cellRun[i] < t0 - Self.animatedAfter && cellLast[i] > t0 - 0.35 && now - cellLast[i] > 0.35 {
            a.stopped += 1
        }
        return a
    }

    /// After an action at `since`: wait until the app has reacted and gone quiet.
    /// Waits at least `atLeast` (apps react after a beat), at most `max`; `quiet` is the longest
    /// still window needed (smart mode shortens it when it can tell the app is done).
    /// Without a live stream, falls back to a fixed `fallback` sleep.
    /// `pid`: the app acted on (default: the frontmost); `kind`: the action, for per-app learning.
    func settle(since: Date, atLeast: Double = 0.15, quiet: Double = 0.3, max: Double = 2.5, fallback: Double,
                pid: pid_t? = nil, kind: String = "") async -> Settle {
        let app = pid.flatMap { NSRunningApplication(processIdentifier: $0) } ?? NSWorkspace.shared.frontmostApplication
        let appName = app?.localizedName ?? "?"
        guard running else {
            try? await Task.sleep(nanoseconds: UInt64(fallback * 1e9))
            Timing.log("settle", ["kind": kind, "app": appName, "mode": "fallback", "waited_ms": Int(fallback * 1000), "end": "fallback"])
            return Settle(changed: true, waited: fallback, settled: false, end: "fallback")
        }
        if Self.mode == "classic" {
            let r = await classicSettle(since: since, atLeast: atLeast, quiet: quiet, max: max)
            let px = activity(since: since.timeIntervalSinceReferenceDate, maskNew: false)
            logSettle(r, t0: since.timeIntervalSinceReferenceDate, kind: kind, app: appName, px: px, ax: nil, q: quiet, extra: [:])
            return r
        }
        return await smartSettle(since: since, atLeast: atLeast, quiet: quiet, max: max, pid: app?.processIdentifier ?? 0, app: appName, kind: kind)
    }

    /// The original rule: pixels only, `quiet` seconds without a change; 0.6 s without any change = none.
    private func classicSettle(since: Date, atLeast: Double, quiet: Double, max: Double) async -> Settle {
        while true {
            let now = Date()
            let waited = now.timeIntervalSince(since)
            let last = lastChange
            let changed = last > since
            if waited >= max { return Settle(changed: changed, waited: waited, settled: false, end: "max") }
            if waited >= atLeast {
                // Nothing changed yet: give slow apps a little longer before calling it "no change".
                if changed ? now.timeIntervalSince(last) >= quiet : waited >= Swift.max(0.6, atLeast) {
                    return Settle(changed: changed, waited: waited, settled: true, end: changed ? "quiet" : "no-change")
                }
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    private func smartSettle(since: Date, atLeast: Double, quiet: Double, max: Double, pid: pid_t, app: String, kind: String) async -> Settle {
        let t0 = since.timeIntervalSinceReferenceDate
        AXWatch.shared.ensure(pid)
        let axOn = AXWatch.shared.subscribed(pid)
        let browser = AXWatch.isBrowser(pid)
        // A page load (URL opened, Return in the address bar): not done before the browser says
        // the page loaded; after that, script churn in the accessibility tree doesn't hold it up.
        let navigate = browser && kind == "navigate"
        let plan = SettleHistory.shared.plan(app: app, kind: kind, base: quiet)
        var sawLoading = false, loading: Bool? = nil, lastLoadCheck = 0.0, loadDone: Double?, loadChecks = true
        var q = quiet
        let gridCells = Double(Self.gridW * Self.gridH)
        while true {
            let now = Date.timeIntervalSinceReferenceDate
            let waited = now - t0
            let ax = AXWatch.shared.activity(pid: pid, since: t0)
            if browser, loadChecks, now - lastLoadCheck >= 0.1 {
                loading = AXWatch.shared.pageLoading(pid: pid)
                lastLoadCheck = Date.timeIntervalSinceReferenceDate
                if lastLoadCheck - now > 0.3 { loadChecks = false; loading = nil }   // the browser is slow to answer: stop asking
                if loading == true { sawLoading = true; loadDone = nil }
                else if sawLoading, loadDone == nil { loadDone = lastLoadCheck }
            }
            // Animation that began after the action is ignored only once the app itself is quiet
            // (no accessibility events for 0.5 s, no page loading) and it has run for a second.
            let loaded = [ax.loadComplete, loadDone].compactMap { $0 }.max()
            let axQuiet = ax.last.map { now - $0 >= 0.5 } ?? true
            let px = activity(since: t0, maskNew: (axQuiet || (navigate && loaded != nil)) && loading != true && waited > Self.animatedAfter)
            let first = [px.first, ax.first].compactMap { $0 }.min()
            let last = navigate && loaded != nil ? [px.last, loaded].compactMap { $0 }.max() : [px.last, ax.last, loadDone].compactMap { $0 }.max()
            let changed = first != nil || px.stopped > 0 || sawLoading
            func done(_ settled: Bool, _ end: String) -> Settle {
                let r = Settle(changed: changed, waited: Date.timeIntervalSinceReferenceDate - t0, settled: settled, end: end)
                let times = (px.times + ax.times).sorted()
                var gap = 0.0
                for i in times.indices.dropFirst() { gap = Swift.max(gap, times[i] - times[i - 1]) }
                SettleHistory.shared.record(app: app, kind: kind, explored: plan.explore, end: end,
                                            firstLatency: first.map { $0 - t0 }, maxGap: gap, big: Double(px.cells) / gridCells > 0.25)
                logSettle(r, t0: t0, kind: kind, app: app, px: px, ax: ax, q: q,
                          extra: ["browser": browser, "loading_seen": sawLoading, "load_complete_ms": ax.loadComplete.map { Int(($0 - t0) * 1000) } as Any, "explore": plan.explore, "ax_on": axOn,
                                  "load_done_ms": loadDone.map { Int(($0 - t0) * 1000) } as Any])
                return r
            }
            if waited >= max { return done(false, "max") }
            if waited >= atLeast {
                if !changed {
                    if waited >= Swift.max(plan.noChange, atLeast) { return done(true, "no-change") }
                } else if loading != true && !(navigate && loaded == nil) {
                    // Big changes (a new view, a new page) and small ones are learned apart.
                    q = plan.quiet(big: Double(px.cells) / gridCells > 0.25)
                    // A small, local change the app has confirmed through accessibility (a button
                    // press, a value): the app is done as soon as the pixels have caught up.
                    if !plan.explore, px.cells <= 12, ax.count > 0 { q = Swift.min(q, 0.12) }
                    if now - (last ?? t0) >= q { return done(true, "quiet") }
                    // Only a small region keeps changing (a carousel, a video preview, a spinner) well
                    // after the app reacted, and the app itself is quiet: that's ambient animation.
                    if waited >= 1.5, axQuiet || (navigate && loaded != nil), let f = first, now - f >= 1.0 {
                        let recent = activity(since: Swift.max(t0, now - 0.6), maskNew: true)
                        if recent.cells <= Int(gridCells * 0.05) { return done(true, "local-animation") }
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func logSettle(_ r: Settle, t0: Double, kind: String, app: String, px: Activity, ax: AXWatch.Activity?, q: Double, extra: [String: Any]) {
        guard Timing.on else { return }
        func ms(_ t: Double?) -> Any { t.map { Int(($0 - t0) * 1000) } ?? NSNull() }
        var f: [String: Any] = ["kind": kind, "app": app, "mode": Self.mode, "waited_ms": Int(r.waited * 1000), "end": r.end,
                                "changed": r.changed, "px_first_ms": ms(px.first), "px_last_ms": ms(px.last), "cells": px.cells,
                                "masked": px.masked, "stopped": px.stopped, "quiet_ms": Int(q * 1000)]
        if let ax { f["ax_first_ms"] = ms(ax.first); f["ax_last_ms"] = ms(ax.last); f["ax_n"] = ax.count; f["ax_names"] = ax.names.sorted() }
        for (k, v) in extra { f[k] = v }
        Timing.log("settle", f)
    }

    /// Waits up to `timeout` for the next screen change after `since`. true if one came.
    func nextChange(after since: Date, timeout: Double) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if lastChange > since { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return lastChange > since
    }

    /// Like `nextChange`, also woken by accessibility notifications from `pid` (text that appears
    /// in the AX tree before or without a visible frame change), polling every 25 ms.
    func nextChangeOrAX(after since: Date, pid: pid_t?, timeout: Double) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        let t0 = since.timeIntervalSinceReferenceDate
        while Date() < end {
            if lastChange > since { return true }
            if let pid, AXWatch.shared.activity(pid: pid, since: t0).count > 0 { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return lastChange > since
    }
}

/// What recent settles in each app looked like, so the quiet window fits the app: Calculator is
/// done within a frame, a web page has long pauses between bursts. Only "exploring" settles
/// (run with the full window) are trusted to measure the gaps; every sixth settle explores, so
/// an app that gets slower is noticed. Kept in ~/Library/Caches/sight/settle-history.json.
final class SettleHistory: @unchecked Sendable {
    static let shared = SettleHistory()
    struct Sample: Codable { var gap: Double; var first: Double?; var explored: Bool; var end: String; var big: Bool? }
    private var byKey: [String: [Sample]] = [:]
    private var counter: [String: Int] = [:]
    private let lock = NSLock()
    private let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/sight/settle-history.json")
    private var dirty = 0
    var disabled: Bool { ProcessInfo.processInfo.environment["SIGHT_SETTLE_LEARN"] == "0" }

    private init() {
        if let d = try? Data(contentsOf: url), let m = try? JSONDecoder().decode([String: [Sample]].self, from: d) { byKey = m }
    }

    struct Plan {
        var quietSmall: Double, quietBig: Double, noChange: Double, explore: Bool
        func quiet(big: Bool) -> Double { big ? quietBig : quietSmall }
    }

    func plan(app: String, kind: String, base: Double) -> Plan {
        let k = "\(app)|\(kind)"
        lock.lock(); defer { lock.unlock() }
        counter[k, default: 0] += 1
        let s = byKey[k] ?? []
        let explored = s.filter(\.explored)
        guard !disabled, explored.count >= 6, counter[k]! % 6 != 0 else { return Plan(quietSmall: base, quietBig: base, noChange: 0.6, explore: true) }
        // The longest pause seen inside a settle, with margin; never below two stream frames.
        // Big changes (a new view) and small ones (a value) are learned apart.
        func q(_ big: Bool) -> Double {
            let gaps = explored.filter { ($0.big ?? false) == big }.suffix(10).map(\.gap)
            guard gaps.count >= 3 else { return base }
            return Swift.min(base, Swift.max(0.12, (gaps.max() ?? base) * 1.5 + 0.05))
        }
        // How long the app takes to show anything at all, with margin, for "no visible change".
        let firsts = s.suffix(12).compactMap(\.first)
        let nc = firsts.count >= 4 ? Swift.min(0.6, Swift.max(0.35, (firsts.max() ?? 0.6) * 2 + 0.1)) : 0.6
        return Plan(quietSmall: q(false), quietBig: q(true), noChange: nc, explore: false)
    }

    func record(app: String, kind: String, explored: Bool, end: String, firstLatency: Double?, maxGap: Double, big: Bool) {
        guard end == "quiet" || end == "no-change" else { return }
        let k = "\(app)|\(kind)"
        lock.lock()
        var s = byKey[k] ?? []
        s.append(Sample(gap: maxGap, first: firstLatency, explored: explored && end == "quiet", end: end, big: big))
        if s.count > 30 { s.removeFirst(s.count - 30) }
        byKey[k] = s
        dirty += 1
        let save = dirty >= 5 ? byKey : nil
        if save != nil { dirty = 0 }
        lock.unlock()
        if let save, let d = try? JSONEncoder().encode(save) { try? d.write(to: url, options: .atomic) }
    }

    func flush() {
        lock.lock(); let m = byKey; dirty = 0; lock.unlock()
        if let d = try? JSONEncoder().encode(m) { try? d.write(to: url, options: .atomic) }
    }
}
