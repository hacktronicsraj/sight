import Foundation
import Network

/// Minimal HTTP/1.1 JSON server bound to 127.0.0.1 only.
///   GET  /health
///   POST /context {file?, window?}
///   POST /locate  {query, file?, window?, ax?}
///   POST /ask     {question, file?, window?}
final class Server {
    let pipeline: Pipeline
    let port: UInt16
    private var listener: NWListener?

    init(pipeline: Pipeline, port: UInt16) { self.pipeline = pipeline; self.port = port }

    func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.start(queue: .global())
        listener = l
    }

    private func serve(_ c: NWConnection) {
        log("conn \(c.endpoint)")
        c.stateUpdateHandler = { st in log("state \(st)") }
        c.start(queue: .global())
        read(c, buffer: Data())
    }

    private func read(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            log("recv \(data?.count ?? -1) done=\(done) err=\(String(describing: err)) parsed=\(HTTPRequest(buf) != nil)")
            if let req = HTTPRequest(buf) {
                Task { await self.respond(c, req) }
            } else if done || err != nil || buf.count > 8 << 20 {
                c.cancel()
            } else {
                self.read(c, buffer: buf)
            }
        }
    }

    private func respond(_ c: NWConnection, _ req: HTTPRequest) async {
        var status = 200
        var body: Data
        do {
            body = try await route(req)
        } catch {
            status = (error as? SightError) != nil ? 400 : 500
            body = (try? JSONSerialization.data(withJSONObject: ["error": "\(error)"])) ?? Data()
        }
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }

    private func route(_ req: HTTPRequest) async throws -> Data {
        let j = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
        let file = j["file"] as? String
        let window = j["window"] as? Bool ?? true
        let useAX = j["ax"] as? Bool ?? true
        let apple = j["apple"] as? Bool ?? true
        switch (req.method, req.path) {
        case ("GET", "/health"):
            return try JSONSerialization.data(withJSONObject: [
                "ok": true, "ax": AX.trusted, "vlm": await pipeline.vlm.healthy(),
                "apple": pipeline.apple.status])
        case ("POST", "/context"):
            return try encode(pipeline.context(try await pipeline.snapshot(file: file, window: window)))
        case ("POST", "/locate"):
            guard let q = j["query"] as? String else { throw SightError("query required") }
            let s = try await pipeline.snapshot(file: file, window: window, useAX: useAX)
            return try encode(try await pipeline.locate(q, in: s, useAX: useAX, useApple: apple))
        case ("POST", "/ask"):
            guard let q = j["question"] as? String else { throw SightError("question required") }
            let s = try await pipeline.snapshot(file: file, window: window)
            return try encode(try await pipeline.ask(q, in: s, useApple: apple))
        default:
            throw SightError("no route \(req.method) \(req.path)")
        }
    }
}

func encode<T: Encodable>(_ v: T, pretty: Bool = false) throws -> Data {
    let e = JSONEncoder()
    e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.withoutEscapingSlashes]
    return try e.encode(v)
}

struct HTTPRequest {
    var method: String, path: String, body: Data

    /// Returns nil until the full request (headers + Content-Length body) has arrived.
    init?(_ data: Data) {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<sep.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return nil }
        method = String(parts[0]); path = String(parts[1].split(separator: "?").first ?? "")
        let len = lines.dropFirst().compactMap { l -> Int? in
            let kv = l.split(separator: ":", maxSplits: 1)
            return kv.count == 2 && kv[0].lowercased() == "content-length" ? Int(kv[1].trimmingCharacters(in: .whitespaces)) : nil
        }.first ?? 0
        let bodyStart = sep.upperBound
        guard data.count - bodyStart >= len else { return nil }
        body = data[bodyStart..<(bodyStart + len)]
    }
}

func log(_ s: String) { if ProcessInfo.processInfo.environment["SIGHT_DEBUG"] != nil { FileHandle.standardError.write(Data((s + "\n").utf8)) } }
