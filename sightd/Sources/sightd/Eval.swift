import CoreGraphics
import Foundation

/// Eval set = real screenshots of the user's apps, labelled automatically from the
/// accessibility tree (exact element frames are ground truth).
///
///   sightd eval-capture <dir> [count]   capture the frontmost window + pick targets
///   sightd eval <dir> [--quick]         score methods on every sample in <dir>
enum Eval {
    struct Meta: Codable {
        var app: String; var title: String?
        var originX: Double; var originY: Double; var scale: Double
        var targets: [Item]
        var ax: [AXNode]
    }
    struct Item: Codable { var query: String; var name: String; var role: String; var box: Box }

    static func capture(dir: String, count: Int, pipeline: Pipeline) async throws {
        let s = try await pipeline.snapshot()
        let f = s.frame
        let name = "\(f.app.replacingOccurrences(of: " ", with: "_"))-\(Int(Date().timeIntervalSince1970))"
        let out = URL(fileURLWithPath: dir).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try Imaging.write(f.image, name: "frame.png", to: out)

        var seen = Set<String>()
        let fb = f.bounds
        let pool = s.ax.filter { n in
            Match.interactive.contains(n.role) && !n.name.isEmpty && n.name.count <= 40
                && n.w >= 8 && n.h >= 8 && n.w * n.h < fb.area * 0.1
                && fb.contains(n.x + n.w / 2, n.y + n.h / 2)
        }.filter { n in
            let k = n.name.lowercased()
            // Names must be unique on screen, or the label is ambiguous.
            return seen.insert(k).inserted
        }.filter { n in s.ax.filter { $0.name.lowercased() == n.name.lowercased() }.count == 1 }
        let picked = pool.shuffled().prefix(count).map { n in
            Item(query: "the \(n.name) \(Match.roleWords[n.role]?.first ?? "element")",
                 name: n.name, role: n.role, box: Box(x: n.x, y: n.y, w: n.w, h: n.h))
        }
        let meta = Meta(app: f.app, title: f.windowTitle, originX: f.origin.x, originY: f.origin.y,
                        scale: f.scale, targets: Array(picked), ax: s.ax)
        try encode(meta, pretty: true).write(to: out.appendingPathComponent("meta.json"))
        print("saved \(out.path): \(picked.count) targets (\(pool.count) candidates) from \(f.app)")
    }

    struct Row { var method: String; var hit: Bool; var ms: Int; var dist: Double }

    static func run(dir: String, quick: Bool, pipeline: Pipeline) async throws {
        let fm = FileManager.default
        let samples = try fm.contentsOfDirectory(atPath: dir).sorted()
            .map { URL(fileURLWithPath: dir).appendingPathComponent($0) }
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("meta.json").path) }
        guard !samples.isEmpty else { throw SightError("no samples in \(dir)") }
        guard await pipeline.vlm.healthy() else { throw SightError("start the sidecar first") }
        var rows: [Row] = []
        let methodFilter = ProcessInfo.processInfo.environment["SIGHT_EVAL_METHODS"]?.split(separator: ",").map(String.init)
        var methods = quick ? ["lfm3_raw", "lfm3+zoom+ocr_snap"]
                            : ["lfm3_raw", "lfm3+zoom+ocr_snap", "full"]
        if let f = methodFilter { methods = methods.filter(f.contains) }
        print("apple model: \(pipeline.apple.status)")
        print("method\tsample\tquery\thit\tms\tdist_pt")
        for url in samples {
            let meta = try JSONDecoder().decode(Meta.self, from: Data(contentsOf: url.appendingPathComponent("meta.json")))
            let img = try OCR.loadImage(url.appendingPathComponent("frame.png").path)
            let frame = Frame(image: img, origin: (meta.originX, meta.originY), scale: meta.scale,
                              app: meta.app, windowTitle: meta.title, isScreen: true)
            let snap = try pipeline.snapshot(frame: frame, ax: meta.ax)
            let only = ProcessInfo.processInfo.environment["SIGHT_EVAL_ONLY"]
            for t in meta.targets where only == nil || t.query.localizedCaseInsensitiveContains(only!) {
                for m in methods {
                    let t0 = Date()
                    var pt: (Double, Double)?
                    switch m {
                    case "lfm3_raw":
                        if let r = try? await pipeline.vlm.point(image: snap.overviewPath, target: t.query),
                           let p = r.items.first, let x = p.x, let y = p.y {
                            let b = frame.toPoints(Box(x: x / snap.overviewScale, y: y / snap.overviewScale, w: 0, h: 0))
                            pt = (b.x, b.y)
                        }
                    case "lfm3+zoom+ocr_snap":
                        if let c = try? await pipeline.locate(t.query, in: snap, useAX: false, useApple: false), let g = c.target { pt = (g.x, g.y) }
                    case "lfm3+zoom+ocr_snap+apple":
                        if let c = try? await pipeline.locate(t.query, in: snap, useAX: false, useApple: true), let g = c.target { pt = (g.x, g.y) }
                    default:
                        if let c = try? await pipeline.locate(t.query, in: snap, useAX: true, useApple: true), let g = c.target { pt = (g.x, g.y) }
                    }
                    let ms = Int(Date().timeIntervalSince(t0) * 1000)
                    let hit = pt.map { t.box.contains($0.0, $0.1, pad: 3) } ?? false
                    let dist = pt.map { t.box.distance(to: $0.0, $0.1) } ?? -1
                    rows.append(Row(method: m, hit: hit, ms: ms, dist: dist))
                    print("\(m)\t\(url.lastPathComponent)\t\(t.query)\t\(hit ? 1 : 0)\t\(ms)\t\(Int(dist))")
                }
            }
        }
        print("\nmethod                        hit-rate  within-30pt   n   median ms")
        for m in methods {
            let r = rows.filter { $0.method == m }
            let hits = r.filter(\.hit).count
            let near = r.filter { $0.dist >= 0 && $0.dist <= 30 }.count
            let med = r.map(\.ms).sorted()[r.count / 2]
            print(String(format: "%-28@  %6.1f%%  %8.1f%%   %3d   %6d", m as NSString,
                         100 * Double(hits) / Double(max(r.count, 1)), 100 * Double(near) / Double(max(r.count, 1)), r.count, med))
        }
    }
}

extension Pipeline {
    /// Snapshot from an already-captured frame (eval replays).
    func snapshot(frame: Frame, ax: [AXNode]) throws -> Snapshot {
        let stamp = UUID().uuidString.prefix(8)
        let imagePath = try Imaging.write(frame.image, name: "frame-\(stamp).png")
        let (ov, s) = Imaging.fit(frame.image, maxSide: overviewSide)
        let overviewPath = try Imaging.write(ov, name: "overview-\(stamp).png")
        let ocr = ((try? OCR.recognize(frame.image)) ?? []).map {
            Located(text: $0.text, role: nil, box: frame.toPoints(Box(x: $0.x, y: $0.y, w: $0.w, h: $0.h)),
                    source: "ocr", confidence: Double($0.confidence))
        }
        return Snapshot(frame: frame, ax: ax, ocr: ocr, imagePath: imagePath, overviewPath: overviewPath,
                        overviewScale: s, timings: [:])
    }
}

/// Question-answering eval: hand-written questions with accepted keywords.
/// File: [{"image": abs path, "q": question, "any": [["kw1","kw2"], ["alt"]]}]
/// An answer passes if it contains every keyword of at least one alternative (case-insensitive).
enum AskEval {
    struct Case: Codable { var image: String; var q: String; var any: [[String]] }

    static func run(file: String, pipeline: Pipeline) async throws {
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        guard await pipeline.vlm.healthy() else { throw SightError("start the sidecar first") }
        var methods = ["lfm3_plain", "lfm3+ocr_anchor", "full"]
        if !pipeline.apple.available { methods.removeLast() }
        if let f = ProcessInfo.processInfo.environment["SIGHT_EVAL_METHODS"]?.split(separator: ",").map(String.init) {
            methods = methods.filter(f.contains)
        }
        print("apple model: \(pipeline.apple.status)")
        var score: [String: (Int, [Int])] = [:]
        for c in cases {
            let snap = try await pipeline.snapshot(file: c.image)
            for m in methods {
                let t0 = Date()
                var answer = ""
                switch m {
                case "lfm3_plain":
                    answer = (try? await pipeline.vlm.describe(image: snap.overviewPath, question: c.q + " Answer briefly.", maxTokens: 200).text) ?? ""
                case "lfm3+ocr_anchor":
                    answer = (try? await pipeline.ask(c.q, in: snap, useApple: false).answer) ?? ""
                default:
                    answer = (try? await pipeline.ask(c.q, in: snap, useApple: true).answer) ?? ""
                }
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                let a = answer.lowercased()
                // Short keywords ("0", "5") must match as whole words, not inside "-1" or "2026".
                let words = Set(a.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." })
                                 .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
                let ok = c.any.contains { alt in alt.allSatisfy { k in
                    let k = k.lowercased()
                    return k.count <= 2 ? words.contains(k) : a.contains(k)
                } }
                var s = score[m] ?? (0, [])
                s.0 += ok ? 1 : 0; s.1.append(ms); score[m] = s
                print("\(m)\t\(ok ? 1 : 0)\t\(ms)\t\(c.q)\t\(answer.replacingOccurrences(of: "\n", with: " ").prefix(140))")
            }
        }
        print("\nmethod              correct     median ms")
        for m in methods {
            let (ok, ms) = score[m]!
            print(String(format: "%-18@  %3d/%-3d   %6d", m as NSString, ok, cases.count, ms.sorted()[ms.count / 2]))
        }
    }
}
