import Foundation

/// Latency trace shared by the agent session and the MCP server (separate processes).
/// `SIGHT_TIMING=/path/file.jsonl` appends one JSON line per event with a wall-clock `ms`;
/// both processes write with O_APPEND so lines interleave cleanly. Off when unset.
enum Timing {
    static let path = ProcessInfo.processInfo.environment["SIGHT_TIMING"].flatMap { $0.isEmpty ? nil : $0 }
    static var on: Bool { path != nil }
    private static let lock = NSLock()

    static func log(_ event: String, _ fields: [String: Any] = [:]) {
        guard let path else { return }
        var o = fields
        o["ev"] = event
        o["ms"] = Signals.nowMs()
        o["pid"] = getpid()
        guard var d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
        d.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        d.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
        close(fd)
    }
}
