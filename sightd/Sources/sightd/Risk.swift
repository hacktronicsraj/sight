import AppKit
import Foundation

/// Decides which actions need a human OK, and asks for it.
/// Asking goes to Dr Watson's notch (agent-prompt socket); if Dr Watson is not running,
/// a macOS dialog asks instead. No answer = deny.
enum Risk {
    static let verbs = ["send", "post", "publish", "tweet", "reply", "submit", "buy", "purchase", "pay",
                        "order", "checkout", "check out", "place order", "delete", "remove", "trash",
                        "discard", "erase", "transfer", "confirm", "install", "uninstall", "share",
                        "invite", "subscribe", "unsubscribe", "book", "sign out", "log out", "empty"]
    static let messagingApps = ["Messages", "Mail", "Slack", "WhatsApp", "Discord", "Telegram",
                                "Microsoft Teams", "Signal", "Outlook", "Spark", "Messenger"]

    /// A reason to confirm a click on `label`, or nil.
    static func forClick(label: String, role: String?) -> String? {
        let l = label.lowercased()
        guard let v = verbs.first(where: { w in
            l == w || l.hasPrefix(w + " ") || l.hasSuffix(" " + w) || l.contains(" " + w + " ")
        }) else { return nil }
        return "click '\(label.prefix(60))' (\(v))"
    }

    /// A reason to confirm typing, or nil. Secure fields are always confirmed and never echoed.
    static func forType(focused: AXNode?) -> String? {
        guard let f = focused else { return nil }
        if f.subrole == "AXSecureTextField" || f.role == "AXSecureTextField" { return "type into a password field" }
        let n = f.name.lowercased()
        if ["password", "passcode", "pin", "cvv", "card number", "otp"].contains(where: n.contains) {
            return "type into '\(f.name.prefix(40))'"
        }
        return nil
    }

    /// Return / cmd+return inside a messaging app sends a message.
    static func forKey(_ combo: String, app: String) -> String? {
        let c = combo.lowercased()
        guard c.hasSuffix("return") || c.hasSuffix("enter") else { return nil }
        if messagingApps.contains(where: { app.localizedCaseInsensitiveContains($0) }) {
            return "press \(combo) in \(app) (sends a message)"
        }
        return nil
    }

    // MARK: asking

    static var socketPath: String {
        NSString(string: "~/Library/Application Support/com.drwatson.utils/agent-prompt.sock").expandingTildeInPath
    }

    /// Blocks until the person answers. true = allowed.
    static func confirm(title: String, detail: String, timeout: TimeInterval = 120) -> Bool {
        let env = ProcessInfo.processInfo.environment
        if env["SIGHT_AUTO_CONFIRM"] == "1" { return true }  // tests only
        // The user chose (2026-12-15) not to be asked about clicks, typing or key presses.
        // SIGHT_CONFIRM=risky turns the prompts back on.
        // Default: no question, but a short visible countdown that Esc cancels (like Skydive's
        // pause before sending). SIGHT_CONFIRM=off skips it; =risky asks instead.
        let mode = env["SIGHT_CONFIRM"] ?? "countdown"
        if mode == "risky" {
            if let r = askDrWatson(title: title, detail: detail, timeout: timeout) { return r }
            return askDialog(title: title, detail: detail, timeout: timeout)
        }
        if mode == "off" || mode == "none" { return true }
        return countdown(detail.replacingOccurrences(of: "\n", with: " "))
    }

    /// Shows "<what> in 2…" on screen; false if the user pressed Esc (or stopped Sight) meanwhile.
    static func countdown(_ what: String) -> Bool {
        let secs = max(1, Int(ProcessInfo.processInfo.environment["SIGHT_COUNTDOWN"] ?? "2") ?? 2)
        let start = Signals.nowMs()
        Overlay.countdown(String(what.prefix(70)), seconds: secs)
        for _ in 0..<(secs * 10) {
            usleep(100_000)
            if Signals.lastStopMs > start { return false }
        }
        return true
    }

    /// Same line-JSON protocol as ~/.drwatson/agent-prompt-hook.py. nil = Dr Watson unavailable.
    static func askDrWatson(title: String, detail: String, timeout: TimeInterval) -> Bool? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = socketPath
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { p in
            p.withMemoryRebound(to: CChar.self, capacity: path.utf8.count + 1) { strcpy($0, path) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { return nil }
        var tv = timeval(tv_sec: Int(timeout) + 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let payload: [String: Any] = ["method": "ask", "kind": "permission", "provider": "claude",
                                      "session": "sight-\(getpid())", "title": "Sight: \(title)",
                                      "detail": String(detail.prefix(600)), "tool": "Sight", "transcript": ""]
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        data.append(0x0A)
        let sent = data.withUnsafeBytes { send(fd, $0.baseAddress, data.count, 0) }
        guard sent == data.count else { return nil }
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !buf.contains(0x0A) {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return false }   // timed out or closed without an answer → deny
            buf.append(contentsOf: chunk[0..<n])
        }
        let reply = (try? JSONSerialization.jsonObject(with: buf)) as? [String: Any]
        return (reply?["answer"] as? String) == "allow"
    }

    /// Something only the user can do (sign-in, 2FA, password, admin/Touch ID prompt):
    /// ask them to do it and wait. true = they finished and Sight should continue.
    /// Always asks, whatever SIGHT_CONFIRM says. Waits up to 10 minutes.
    static func handoff(_ reason: String) -> Bool {
        if ProcessInfo.processInfo.environment["SIGHT_AUTO_CONFIRM"] == "1" { return true }
        let title = "Your turn: \(reason)"
        let detail = "Sight paused. Do this yourself, then press Allow to let Sight continue. Deny stops the task."
        let deadline = Date().addingTimeInterval(600)
        while Date() < deadline {
            let asked = Date()
            if let r = askDrWatson(title: title, detail: detail, timeout: 600) { return r }
            // Dr Watson is missing (instant nil): fall back to a dialog. A prompt that
            // expired unanswered (Dr Watson drops them after a few minutes): ask again.
            if Date().timeIntervalSince(asked) < 5 {
                return askDialog(title: title, detail: detail, timeout: deadline.timeIntervalSinceNow,
                                 buttons: ("Stop", "Continue"))
            }
        }
        return false
    }

    static func askDialog(title: String, detail: String, timeout: TimeInterval,
                          buttons: (no: String, yes: String) = ("Deny", "Allow")) -> Bool {
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let script = """
        display dialog "\(esc(detail))" with title "Sight: \(esc(title))" buttons {"\(buttons.no)", "\(buttons.yes)"} \
        default button "\(buttons.no)" cancel button "\(buttons.no)" giving up after \(Int(timeout)) with icon caution
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return p.terminationStatus == 0 && s.contains("button returned:\(buttons.yes)") && !s.contains("gave up:true")
    }
}
