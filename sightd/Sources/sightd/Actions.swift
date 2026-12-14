import AppKit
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

    /// Types arbitrary Unicode text (layout-independent).
    static func type(_ text: String) {
        for chunk in text.chunked(16) {
            let utf16 = Array(chunk.utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                post(e)
            }
            usleep(12_000)
        }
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
        if let app, !app.isEmpty {   // bring it to front even if it was already running (no AppleScript: needs no Automation permission)
            let target = app.lowercased().replacingOccurrences(of: ".app", with: "")
            usleep(300_000)
            if let r = NSWorkspace.shared.runningApplications.first(where: {
                ($0.localizedName?.lowercased() == target) || ($0.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == target)
            }) {
                r.activate(options: [.activateAllWindows])
            }
        }
    }

    private static func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap) }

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
