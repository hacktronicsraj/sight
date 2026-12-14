import Foundation

/// Talks to the LFM3-VL sidecar on 127.0.0.1. Coordinates come back in pixels of the sent image.
struct VLMClient {
    var base = URL(string: "http://127.0.0.1:\(ProcessInfo.processInfo.environment["SIGHT_VLM_PORT"] ?? "7879")")!

    struct Item: Codable {
        var label: String?
        var x: Double?, y: Double?
        var x0: Double?, y0: Double?, x1: Double?, y1: Double?
    }
    struct Reply: Codable {
        var text: String
        var items: [Item]
        var prompt_tokens: Int
        var gen_tokens: Int
        var seconds: Double
    }

    func healthy() async -> Bool {
        guard let (d, r) = try? await URLSession.shared.data(from: base.appendingPathComponent("health")) else { return false }
        return (r as? HTTPURLResponse)?.statusCode == 200 && !d.isEmpty
    }

    func describe(image: String, question: String, maxTokens: Int = 400) async throws -> Reply {
        try await post("describe", ["image": image, "question": question, "max_tokens": maxTokens])
    }
    func point(image: String, target: String) async throws -> Reply {
        try await post("point", ["image": image, "target": target])
    }
    func boxes(image: String, target: String) async throws -> Reply {
        try await post("boxes", ["image": image, "target": target])
    }

    private func post(_ path: String, _ body: [String: Any]) async throws -> Reply {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw SightError("vlm \(path): \(String(data: data, encoding: .utf8) ?? "?")")
        }
        return try JSONDecoder().decode(Reply.self, from: data)
    }
}
