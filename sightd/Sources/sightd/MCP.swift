import Foundation

/// MCP over stdio (JSON-RPC 2.0, newline-delimited). Tools run the pipeline in-process.
///   claude mcp add sight -- /path/to/sightd mcp
enum MCP {
    static let tools: [[String: Any]] = [
        tool("screen_context", "Structured view of the frontmost window (or an image file): OCR text lines and accessibility elements with global screen-point boxes.",
             ["file": str("Optional absolute path to an image instead of the screen"),
              "max_items": ["type": "integer", "description": "Cap per list (default 150)"]], []),
        tool("locate", "Find a UI element or object on screen and return its exact box and click point (global screen points). Combines the accessibility tree, Apple Vision OCR and LFM3-VL pointing.",
             ["query": str("What to find, e.g. 'the Send button' or 'the \"Save\" button'"),
              "file": str("Optional absolute image path")], ["query"]),
        tool("ask", "Answer a question about what is on screen (or in an image) using local models only. Returns answer, confidence and evidence.",
             ["question": str("The question"), "file": str("Optional absolute image path")], ["question"]),
    ]

    static func run(pipeline: Pipeline) async {
        while let line = readLine(strippingNewline: true) {
            guard let d = line.data(using: .utf8),
                  let msg = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
            let id = msg["id"]
            let method = msg["method"] as? String ?? ""
            let params = msg["params"] as? [String: Any] ?? [:]
            guard id != nil else { continue }  // notifications
            var result: Any = [:]
            var error: [String: Any]?
            switch method {
            case "initialize":
                result = ["protocolVersion": (params["protocolVersion"] as? String) ?? "2025-06-18",
                          "capabilities": ["tools": [:]],
                          "serverInfo": ["name": "sight", "version": "1.0.0"]]
            case "tools/list":
                result = ["tools": tools]
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let a = params["arguments"] as? [String: Any] ?? [:]
                do {
                    let text = try await call(name, a, pipeline)
                    result = ["content": [["type": "text", "text": text]]]
                } catch {
                    result = ["content": [["type": "text", "text": "error: \(error)"]], "isError": true]
                }
            case "ping":
                result = [:]
            default:
                error = ["code": -32601, "message": "method not found: \(method)"]
            }
            var reply: [String: Any] = ["jsonrpc": "2.0", "id": id!]
            if let error { reply["error"] = error } else { reply["result"] = result }
            if let out = try? JSONSerialization.data(withJSONObject: reply) {
                FileHandle.standardOutput.write(out + Data("\n".utf8))
            }
        }
    }

    static func call(_ name: String, _ a: [String: Any], _ p: Pipeline) async throws -> String {
        let file = a["file"] as? String
        switch name {
        case "screen_context":
            var c = p.context(try await p.snapshot(file: file))
            let cap = a["max_items"] as? Int ?? 150
            c.text = Array(c.text.prefix(cap)); c.elements = Array(c.elements.prefix(cap))
            return String(decoding: try encode(c), as: UTF8.self)
        case "locate":
            guard let q = a["query"] as? String else { throw SightError("query required") }
            var c = try await p.locate(q, in: try await p.snapshot(file: file))
            c.text = []; c.elements = []
            return String(decoding: try encode(c), as: UTF8.self)
        case "ask":
            guard let q = a["question"] as? String else { throw SightError("question required") }
            var c = try await p.ask(q, in: try await p.snapshot(file: file))
            c.text = []; c.elements = []
            return String(decoding: try encode(c), as: UTF8.self)
        default:
            throw SightError("unknown tool \(name)")
        }
    }

    private static func str(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
    private static func tool(_ n: String, _ d: String, _ props: [String: Any], _ req: [String]) -> [String: Any] {
        ["name": n, "description": d, "inputSchema": ["type": "object", "properties": props, "required": req]]
    }
}
