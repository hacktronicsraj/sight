import Darwin
import notify
import Foundation

/// Cross-process signals between Sight's processes (agent session, MCP tools, overlay, remote),
/// via Darwin notifications. Each name also carries a 64-bit state: a unix time in ms.
///   local.sight.stop   the user asked everything to stop (Esc twice, the bar, the phone)
///   local.sight.human  the user touched the mouse or keyboard (not Sight's own events)
enum Signals {
    static let stopName = "local.sight.stop"
    static let humanName = "local.sight.human"
    /// Stamped on every synthetic event Sight posts, so the input watcher can tell them apart.
    static let marker: Int64 = 0x53_49_47_48_54   // "SIGHT"

    static func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var tokens: [String: Int32] = [:]
    private static func token(_ name: String) -> Int32 {
        lock.lock(); defer { lock.unlock() }
        if let t = tokens[name] { return t }
        var t: Int32 = 0
        notify_register_check(name, &t)
        tokens[name] = t
        return t
    }

    static func store(_ name: String, _ v: UInt64) { notify_set_state(token(name), v); notify_post(name) }
    static func load(_ name: String) -> UInt64 { var v: UInt64 = 0; notify_get_state(token(name), &v); return v }

    static func requestStop() { store(stopName, nowMs()) }
    /// ms timestamp of the last stop request (0 = never).
    static var lastStopMs: UInt64 { load(stopName) }

    nonisolated(unsafe) private static var lastHumanPost: UInt64 = 0
    /// Throttled: at most 4 posts a second.
    static func markHuman() {
        let now = nowMs()
        if now - lastHumanPost < 250 { return }
        lastHumanPost = now
        store(humanName, now)
    }
    /// Seconds since the user last touched the mouse or keyboard (large if never / unknown).
    static var secondsSinceHuman: Double {
        let v = load(humanName)
        return v == 0 ? 1e9 : Double(nowMs() &- v) / 1000
    }

    nonisolated(unsafe) private static var dispatchTokens: [Int32] = []
    static func onStop(_ handler: @escaping () -> Void) {
        var t: Int32 = 0
        notify_register_dispatch(stopName, &t, DispatchQueue.global()) { _ in handler() }
        dispatchTokens.append(t)
    }
}

/// Runs `work` but gives up after `seconds` (returning nil). The work may keep running in the
/// background; use it for calls that can hang on an XPC reply (on-device models).
func withDeadline<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async -> T?) async -> T? {
    await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
        let lock = NSLock()
        nonisolated(unsafe) var done = false
        @Sendable func finish(_ v: T?) {
            lock.lock(); defer { lock.unlock() }
            if done { return }
            done = true; c.resume(returning: v)
        }
        Task { finish(await work()) }
        Task { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); finish(nil) }
    }
}
