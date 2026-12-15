import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Low-level input: mouse, keyboard, scrolling, opening apps/URLs.
/// Coordinates are global screen points, top-left origin (same space as AX and `locate`).
enum Actions {
    static func click(x: Double, y: Double, button: String = "left", count: Int = 1) {
        let p = CGPoint(x: x, y: y)
        let (down, up, btn): (CGEventType, CGEventType, CGMouseButton) = button == "right"
            ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: btn))
        usleep(40_000)
        for i in 1...max(1, count) {
            let d = CGEvent(mouseEventSource: nil, mouseType: down, mouseCursorPosition: p, mouseButton: btn)
            let u = CGEvent(mouseEventSource: nil, mouseType: up, mouseCursorPosition: p, mouseButton: btn)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            post(d); usleep(30_000); post(u); usleep(60_000)
        }
    }

    /// Presses at `from`, moves in small steps to `to`, releases. `flags` holds modifiers
    /// during the drag (e.g. Option to copy in Finder).
    static func drag(from: (Double, Double), to: (Double, Double), seconds: Double = 0.6, flags: CGEventFlags = []) {
        let a = CGPoint(x: from.0, y: from.1), b = CGPoint(x: to.0, y: to.1)
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: a, mouseButton: .left))
        usleep(80_000)
        let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: a, mouseButton: .left)
        down?.flags = flags; post(down)
        usleep(150_000)   // many apps need a pause before a press becomes a drag
        let steps = max(8, Int(seconds * 60))
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let e = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2   // ease in-out
            let p = CGPoint(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e)
            let ev = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)
            ev?.flags = flags; post(ev)
            usleep(useconds_t(seconds / Double(steps) * 1_000_000))
        }
        usleep(120_000)   // let drop targets highlight before release
        let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: b, mouseButton: .left)
        up?.flags = flags; post(up)
    }

    /// Moves the pointer visibly from where it is to `p` (SIGHT_SPEED=deliberate).
    static func glide(to p: (Double, Double), seconds: Double) {
        let a = CGEvent(source: nil)?.location ?? CGPoint(x: p.0, y: p.1)
        let steps = max(6, Int(seconds * 60))
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let e = 1 - pow(1 - t, 3)
            post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                         mouseCursorPosition: CGPoint(x: a.x + (p.0 - a.x) * e, y: a.y + (p.1 - a.y) * e), mouseButton: .left))
            usleep(useconds_t(seconds / Double(steps) * 1_000_000))
        }
    }

    /// Moves the pointer without clicking (hover menus, tooltips).
    static func move(x: Double, y: Double) {
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left))
    }

    static func flags(_ mods: String?) -> CGEventFlags {
        var f: CGEventFlags = []
        for part in (mods ?? "").lowercased().split(whereSeparator: { $0 == "+" || $0 == "," || $0 == " " }) {
            switch part {
            case "cmd", "command": f.insert(.maskCommand)
            case "shift": f.insert(.maskShift)
            case "alt", "option", "opt": f.insert(.maskAlternate)
            case "ctrl", "control": f.insert(.maskControl)
            default: break
            }
        }
        return f
    }

    /// Types text. Characters the current keyboard layout can produce are sent as real
    /// key presses (with Shift/Option as needed), because some apps (SwiftUI fields,
    /// Calculator) ignore synthetic unicode-string events. Anything else falls back to a
    /// unicode-string event, which most text fields accept.
    static func type(_ text: String) {
        let map = layoutMap()
        for ch in text {
            if ch == "\n" { try? key("return"); usleep(12_000); continue }
            if ch == "\t" { try? key("tab"); usleep(12_000); continue }
            if let (code, flags) = map[ch] {
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
                    e?.flags = flags
                    post(e)
                    if down { usleep(3_000) }   // a held key, not a zero-length tap: Electron drops/reorders those
                }
            } else {
                let utf16 = Array(String(ch).utf16)
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                    e?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                    post(e)
                }
            }
            usleep(12_000)
        }
    }

    /// Character → (key code, modifiers) for the current keyboard layout, built once with
    /// UCKeyTranslate over all key codes with no modifier, Shift, Option and Shift+Option.
    nonisolated(unsafe) private static var cachedLayout: (id: String, map: [Character: (CGKeyCode, CGEventFlags)])?
    private static func layoutMap() -> [Character: (CGKeyCode, CGEventFlags)] {
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let idPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID),
              let dataPtr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
        let id = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
        if let c = cachedLayout, c.id == id { return c.map }
        let data = Unmanaged<CFData>.fromOpaque(dataPtr).takeUnretainedValue() as Data
        var map: [Character: (CGKeyCode, CGEventFlags)] = [:]
        // Plainest combination wins: try no modifier first.
        let mods: [(UInt32, CGEventFlags)] = [(0, []), (UInt32(shiftKey >> 8), .maskShift),
                                              (UInt32(optionKey >> 8), .maskAlternate),
                                              (UInt32((shiftKey | optionKey) >> 8), [.maskShift, .maskAlternate])]
        data.withUnsafeBytes { raw in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for (carbonMod, flags) in mods {
                for code in 0..<128 {
                    // Skip the keypad and function keys; their characters duplicate the main keys.
                    if (65...92).contains(code) || code > 95 { continue }
                    var dead: UInt32 = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    var len = 0
                    let st = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), carbonMod,
                                            UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                            &dead, 4, &len, &chars)
                    guard st == noErr, len == 1, dead == 0 else { continue }
                    let str = String(utf16CodeUnits: chars, count: len)
                    guard let ch = str.first, str.count == 1, !ch.isWhitespace || ch == " ",
                          ch.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { continue }
                    if map[ch] == nil { map[ch] = (CGKeyCode(code), flags) }
                }
            }
        }
        cachedLayout = (id, map)
        return map
    }

    /// Presses a key combo like "cmd+l", "return", "shift+tab", "cmd+shift+t", "space".
    static func key(_ combo: String) throws {
        var flags: CGEventFlags = []
        var keyName = ""
        for part in combo.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch part {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: keyName = part
            }
        }
        guard let code = keyCodes[keyName] else { throw SightError("unknown key '\(keyName)' in '\(combo)'") }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            e?.flags = flags
            post(e)
            usleep(25_000)
        }
    }

    /// Scrolls at a point (moves the pointer there first). dy > 0 scrolls content down.
    static func scroll(x: Double, y: Double, dx: Int, dy: Int) {
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left))
        usleep(40_000)
        let steps = max(1, max(abs(dx), abs(dy)) / 5)
        for _ in 0..<steps {
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                            wheel1: Int32(-dy / steps), wheel2: Int32(-dx / steps), wheel3: 0)
            post(e); usleep(15_000)
        }
    }

    /// Opens an app by name, a URL (optionally in a given app), or a file.
    static func open(app: String?, url: String?) throws {
        var args: [String] = []
        if let app, !app.isEmpty { args += ["-a", app] }
        if let url, !url.isEmpty { args.append(url) }
        guard !args.isEmpty else { throw SightError("open needs app and/or url") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = args
        let err = Pipe(); p.standardError = err
        try p.run(); p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw SightError("open failed: \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        // Bring it to front even if it was already running (no AppleScript: needs no Automation permission).
        // A bare URL goes to its default handler (the browser), which `open` doesn't always activate
        // when its window is on another display.
        var handler: URL?
        if (app ?? "").isEmpty, let url, let u = URL(string: url), u.scheme != nil {
            handler = NSWorkspace.shared.urlForApplication(toOpen: u)
        }
        if (app ?? "").isEmpty == false || handler != nil {
            let target = (app ?? "").lowercased().replacingOccurrences(of: ".app", with: "")
            usleep(300_000)
            if let r = NSWorkspace.shared.runningApplications.first(where: {
                if let h = handler { return $0.bundleURL?.standardizedFileURL == h.standardizedFileURL }
                return ($0.localizedName?.lowercased() == target) || ($0.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == target)
            }) {
                r.activate(options: [.activateAllWindows])
            }
        }
    }

    /// Every synthetic event carries Signals.marker so the overlay's input watch can tell
    /// Sight's input from the user's.
    private static func post(_ e: CGEvent?) {
        guard let e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: Signals.marker)
        e.post(tap: .cghidEventTap)
    }

    static let keyCodes: [String: CGKeyCode] = {
        var m: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
            "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
            "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
            "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
            ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
            "escape": 53, "esc": 53, "forwarddelete": 117, "home": 115, "end": 119,
            "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
        ]
        for (i, c) in [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].enumerated() { m["f\(i + 1)"] = CGKeyCode(c) }
        return m
    }()
}

private extension String {
    func chunked(_ n: Int) -> [String] {
        var out: [String] = [], cur = ""
        for ch in self { cur.append(ch); if cur.count >= n { out.append(cur); cur = "" } }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}
