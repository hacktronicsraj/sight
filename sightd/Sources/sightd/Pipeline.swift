import CoreGraphics
import ApplicationServices
import Foundation

// MARK: - Output schema (v1)

/// Everything Sight knows about one frame. Boxes are global screen points for the
/// screen, image pixels for files.
struct VisualContext: Codable {
    var source: Source
    var text: [Located]
    var elements: [Located]
    var answer: String?
    var target: Target?
    var route: String?
    var confidence: Double?
    var evidence: [String] = []
    var timings: [String: Int] = [:]

    struct Source: Codable {
        var kind: String          // "screen" | "window" | "file"
        var app: String
        var title: String?
        var bounds: Box
        var scale: Double
        var image: String?        // path of the saved full-res capture
    }
}

struct Located: Codable {
    var text: String
    var role: String?
    var box: Box
    var source: String            // "ax" | "ocr" | "vlm"
    var confidence: Double?
    var value: String? = nil      // AX value when it differs from the name (text field contents, URL)
    var axElement: AXUIElement? = nil   // live AX handle for source "ax" (not encoded)

    enum CodingKeys: String, CodingKey { case text, role, box, source, confidence, value }
}

struct Target: Codable {
    var label: String
    var box: Box
    var x: Double, y: Double      // point to click
    var source: String            // which signal produced the final box
    var confidence: Double
    var axElement: AXUIElement? = nil   // live AX handle when the box came from the AX tree (not encoded)

    enum CodingKeys: String, CodingKey { case label, box, x, y, source, confidence }
}

// MARK: - Pipeline

final class Pipeline {
    let vlm = VLMClient()
    let apple = AppleModel()
    /// Long side of the overview image sent to LFM3: ~1.4k image tokens, ~2-3 s on M4.
    var overviewSide = 1470
    var zoomPoints = (w: 640.0, h: 400.0)

    struct Snapshot {
        var frame: Frame
        var ax: [AXNode]
        var ocr: [Located]
        var imagePath: String
        var overviewPath: String
        var overviewScale: Double   // overview px per full-res px
        var timings: [String: Int]
    }

    // MARK: capture + Apple signals

    func snapshot(file: String? = nil, window: Bool = true, useAX: Bool = true) async throws -> Snapshot {
        var t: [String: Int] = [:]
        var clock = Date()
        func lap(_ k: String) { t[k] = Int(Date().timeIntervalSince(clock) * 1000); clock = Date() }

        var frame: Frame
        var ax: [AXNode] = []
        if let file {
            frame = try Capture.file(file)
        } else {
            var app = "", title: String?, wf: Box?
            if let p = Privacy.app, !Privacy.allowsFrontApp {
                // Private mode with another app in front: no AX from it; the capture shows only p.
                app = "\(p) (private mode; the front app is hidden)"
                if let r = Privacy.running(p), let b = Instant.frontWindowBounds(r) { wf = Box(x: b.minX, y: b.minY, w: b.width, h: b.height) }
            } else if useAX, AX.trusted {
                let r = AX.frontmostWindow()
                app = r.app; ax = r.nodes
                if let w = ax.first(where: { $0.role == "AXWindow" }) {
                    title = w.title; wf = Box(x: w.x, y: w.y, w: w.w, h: w.h)
                }
                lap("ax")
            }
            frame = try await Capture.screen(window: window, windowFrame: wf, app: app, title: title)
            lap("capture")
        }
        Imaging.prune()
        let stamp = UUID().uuidString.prefix(8)
        let imagePath = try Imaging.write(frame.image, name: "frame-\(stamp).png")
        let (ov, ovScale) = Imaging.fit(frame.image, maxSide: overviewSide)
        let overviewPath = try Imaging.write(ov, name: "overview-\(stamp).png")
        lap("encode")
        let lines: [TextLine]
        do { lines = try OCR.recognize(frame.image) } catch {
            log("ocr failed: \(error)"); lines = []   // degrade: AX + VLM still work
        }
        let ocr = lines.map { Located(text: $0.text, role: nil,
                                      box: frame.toPoints(Box(x: $0.x, y: $0.y, w: $0.w, h: $0.h)),
                                      source: "ocr", confidence: Double($0.confidence)) }
        lap("ocr")
        return Snapshot(frame: frame, ax: ax, ocr: ocr, imagePath: imagePath, overviewPath: overviewPath,
                        overviewScale: ovScale, timings: t)
    }

    func context(_ s: Snapshot) -> VisualContext {
        let f = s.frame
        let elements = s.ax.filter { n in
            n.role != "AXWindow" && (Match.interactive.contains(n.role) || !n.name.isEmpty)
        }.map { n -> Located in
            let secure = n.subrole == "AXSecureTextField"
            let v = (secure || n.value == n.name) ? nil : n.value
            return Located(text: n.name, role: n.role, box: Box(x: n.x, y: n.y, w: n.w, h: n.h), source: "ax", value: v, axElement: n.element)
        }
        return VisualContext(
            source: .init(kind: f.isScreen ? (s.ax.isEmpty ? "screen" : "window") : "file", app: f.app,
                          title: f.windowTitle, bounds: f.bounds, scale: f.scale, image: s.imagePath),
            text: s.ocr, elements: elements, timings: s.timings)
    }

    // MARK: locate

    /// Find a UI element / object and return an exact box + click point.
    /// AX label match → OCR label match → LFM3 overview point → zoom → snap.
    /// With `useAX: false` it behaves as it would on an app with no accessibility tree.
    func locate(_ query: String, in s: Snapshot, useAX: Bool = true, useApple: Bool = true, useVLM: Bool = true) async throws -> VisualContext {
        var ctx = context(s)
        ctx.route = "locate"
        var clock = Date()
        func lap(_ k: String) { ctx.timings[k] = Int(Date().timeIntervalSince(clock) * 1000); clock = Date() }

        // 1. Accessibility labels: exact, instant.
        let axCands = useAX ? rank(query, ctx.elements) : []
        // 2. OCR labels.
        let ocrCands = rank(query, s.ocr)
        log("ax top: " + axCands.prefix(3).map { "\($0.item.text.prefix(30))=\(fmt($0.score))" }.joined(separator: ", "))
        let exact = axCands.filter { Match.isExact(query: query, name: $0.item.text) }
        if exact.count == 1, let top = exact.first {
            ctx.target = target(top.item, source: "ax", confidence: 0.97)
            ctx.evidence.append("exact accessibility label")
            lap("match")
            return ctx
        }
        if exact.isEmpty, let top = axCands.first, top.score >= 0.75,
           axCands.count == 1 || top.score - axCands[1].score >= 0.2 {
            ctx.target = target(top.item, source: "ax", confidence: 0.95 * top.score)
            ctx.evidence.append("accessibility label match \(fmt(top.score))")
            lap("match")
            return ctx
        }

        // 3. LFM3 on the overview → approximate point. Slow (seconds); callers that can show
        //    the planner a marked screenshot instead skip it.
        if !useVLM {
            if let top = (axCands + ocrCands).max(by: { $0.score < $1.score }), top.score >= 0.5 {
                ctx.target = target(top.item, source: top.item.source, confidence: top.score)
                ctx.evidence.append("label match (local vision model skipped)")
            }
            return ctx
        }
        guard await vlm.healthy() else {
            if let top = (axCands + ocrCands).max(by: { $0.score < $1.score }), top.score >= 0.5 {
                ctx.target = target(top.item, source: top.item.source, confidence: 0.6 * top.score)
                ctx.evidence.append("vlm offline; best label match only")
                return ctx
            }
            throw SightError("LFM3 sidecar is not running (cd sidecar && uv run python server.py)")
        }
        let r1 = try await vlm.point(image: s.overviewPath, target: query)
        lap("vlm_overview")
        guard let p1 = r1.items.first, let px = p1.x, let py = p1.y else {
            if let top = (axCands + ocrCands).first, top.score >= 0.5 {
                ctx.target = target(top.item, source: top.item.source, confidence: 0.5 * top.score)
                ctx.evidence.append("vlm found nothing; fell back to label match")
                return ctx
            }
            ctx.evidence.append("vlm found nothing: \(r1.text.prefix(80))")
            ctx.confidence = 0
            return ctx
        }
        var pt = s.frame.toPoints(Box(x: px / s.overviewScale, y: py / s.overviewScale, w: 0, h: 0))
        ctx.evidence.append("lfm3 overview point (\(Int(pt.x)),\(Int(pt.y)))")

        // 4. Zoom: full-res crop around the point, ask again.
        let zoomBox = Box(x: pt.x - zoomPoints.w / 2, y: pt.y - zoomPoints.h / 2, w: zoomPoints.w, h: zoomPoints.h)
            .clamped(to: s.frame.bounds)
        let zoomPx = s.frame.toPixels(zoomBox)
        if zoomBox.area > 0, let crop = Imaging.crop(s.frame.image, zoomPx) {
            let path = try Imaging.write(crop, name: "zoom-\(UUID().uuidString.prefix(8)).png")
            if let r2 = try? await vlm.point(image: path, target: query), let p2 = r2.items.first,
               let zx = p2.x, let zy = p2.y {
                let refined = Box(x: zoomBox.x + zx / s.frame.scale, y: zoomBox.y + zy / s.frame.scale, w: 0, h: 0)
                // Trust the zoom only if it stays near the overview guess.
                if refined.distance(to: pt.x, pt.y) < max(zoomPoints.w, zoomPoints.h) / 2 {
                    pt = refined
                    ctx.evidence.append("lfm3 zoom point (\(Int(pt.x)),\(Int(pt.y)))")
                }
            }
            lap("vlm_zoom")
        }

        // 5. Snap to the exact box of an AX element / OCR line at that point.
        var candidates: [(Located, Double)] = []   // (item, score)
        let pool = (useAX ? ctx.elements : []) + s.ocr
        for item in pool {
            let d = item.box.distance(to: pt.x, pt.y)
            guard d < 24, item.box.area < s.frame.bounds.area * 0.25 else { continue }
            let label = Match.score(query: query, name: item.text, role: item.role)
            let inside = d == 0 ? 1.0 : 0.5
            let tight = 1 / (1 + item.box.area / 20000)        // prefer small, specific boxes
            let isInteractive = item.role.map { Match.interactive.contains($0) } ?? false
            // Snap only to something that is either named like the query, or a control under the point.
            guard label >= 0.3 || (d == 0 && isInteractive) else { continue }
            candidates.append((item, inside * 0.5 + label * 0.6 + tight * 0.2 + (isInteractive ? 0.15 : 0)))
        }
        candidates.sort { $0.1 > $1.1 }

        // 6. Disagreement between label matching and the VLM → ask Apple's model to pick.
        let labelTop = (axCands + ocrCands).sorted { $0.score > $1.score }.first
        // Eval (v2): an exact on-screen label beats the VLM point; Apple's model picking among
        // coordinates did worse than this rule (51% vs 56%), so it is opt-in: SIGHT_APPLE_CHOOSE=1.
        if let lt = labelTop, !lt.item.box.contains(pt.x, pt.y, pad: 12),
           Match.isExact(query: query, name: lt.item.text),
           lt.item.source == "ax" || lt.item.text.count >= 2,   // OCR misreads single glyphs (9→6)
           (useAX ? ctx.elements : []).filter({ Match.isExact(query: query, name: $0.text) }).count
             + s.ocr.filter({ Match.isExact(query: query, name: $0.text) }).count == 1 {
            ctx.target = target(lt.item, source: lt.item.source, confidence: 0.85)
            ctx.evidence.append("exact \(lt.item.source) label '\(lt.item.text.prefix(40))' overrides vlm point")
            lap("snap")
            return ctx
        }
        if let lt = labelTop, lt.score >= 0.5, !lt.item.box.contains(pt.x, pt.y, pad: 12),
           useApple, apple.available, ProcessInfo.processInfo.environment["SIGHT_APPLE_CHOOSE"] == "1" {
            let options = [lt.item] + candidates.prefix(3).map(\.0)
            if let pick = await apple.choose(query: query, options: options, image: s.overviewPath) {
                ctx.target = target(options[pick], source: options[pick].source + "+apple", confidence: 0.8)
                ctx.evidence.append("apple model resolved disagreement → option \(pick)")
                lap("apple_choose")
                return ctx
            }
        }

        if let (best, sc) = candidates.first, sc >= 0.45 {
            let named = Match.score(query: query, name: best.text, role: best.role) >= 0.5
            ctx.target = target(best, source: "vlm→\(best.source)",
                                confidence: named ? min(0.95, 0.5 + sc / 3) : 0.5)
            ctx.evidence.append("snapped to \(best.source) '\(best.text.prefix(40))' score \(fmt(sc))")
        } else {
            let b = Box(x: pt.x - 8, y: pt.y - 8, w: 16, h: 16)
            ctx.target = Target(label: p1.label ?? query, box: b, x: pt.x, y: pt.y, source: "vlm", confidence: 0.5)
            ctx.evidence.append("no box to snap to; raw vlm point")
        }
        lap("snap")
        return ctx
    }

    // MARK: ask

    enum Route: String, Codable { case read, locate, describe }

    /// Answer a question about the screen/image.
    ///
    /// Design from eval (ask v1): LFM3 with an OCR-anchored prompt is the primary answerer;
    /// Apple's model answering from OCR text alone misses layout questions, and routing
    /// "which ... is selected" questions to locate loses the answer. Apple's model is used
    /// as an independent second look at the image and as the agreement judge.
    func ask(_ question: String, in s: Snapshot, useApple: Bool = true) async throws -> VisualContext {
        var clock = Date()
        let route: Route = Self.ruleRoute(question)
        var ctx = context(s)
        func lap(_ k: String) { ctx.timings[k] = Int(Date().timeIntervalSince(clock) * 1000); clock = Date() }
        ctx.route = route.rawValue
        if route == .locate {
            var located = try await locate(question, in: s, useApple: useApple)
            located.timings.merge(ctx.timings) { a, _ in a }
            located.answer = located.target.map { "\($0.label) at (\(Int($0.x)), \(Int($0.y)))" }
            located.confidence = located.target?.confidence
            return located
        }
        let ocrText = Self.ocrDigest(s.ocr, bounds: s.frame.bounds, limit: 150)

        guard await vlm.healthy() else {
            // Degraded mode: Apple's model over OCR text only.
            if useApple, apple.available, let a = await apple.answerFromText(question: question, ocr: ocrText) {
                ctx.answer = a; ctx.confidence = 0.5
                ctx.evidence.append("lfm3 offline; apple model over OCR text only")
                return ctx
            }
            throw SightError("LFM3 sidecar is not running (cd sidecar && uv run python server.py)")
        }
        let prompt = Self.anchoredPrompt(question, ocrText)
        let r = try await vlm.describe(image: s.overviewPath, question: prompt, maxTokens: 300)
        let first = Self.tidy(r.text)
        ctx.answer = first
        ctx.confidence = 0.65
        ctx.evidence.append("lfm3 on overview with OCR anchor (\(r.prompt_tokens) tok)")
        lap("vlm_describe")

        guard useApple, apple.available, apple.canSeeImages,
              let second = await apple.answerFromImage(question: question, image: s.overviewPath, ocr: ocrText),
              !second.isEmpty else { return ctx }
        lap("apple_image")
        ctx.evidence.append("apple second opinion: \(second.prefix(120))")
        let agreeNow: Bool
        if Self.sameAnswer(first, second) { agreeNow = true } else {
            guard let v = await apple.reconcile(question: question, a: first, b: second, ocr: ocrText) else { return ctx }
            agreeNow = v.agree
            lap("apple_judge")
        }
        if agreeNow {
            ctx.confidence = 0.9
            ctx.evidence.append("models agree")
            return ctx
        }
        // Disagreement: ask LFM3 again on a sharper image, then use self-consistency.
        ctx.evidence.append("models disagree; detail retry")
        let (big, _) = Imaging.fit(s.frame.image, maxSide: 2200)
        let p = try Imaging.write(big, name: "detail-\(UUID().uuidString.prefix(8)).png")
        guard let r2 = try? await vlm.describe(image: p, question: prompt, maxTokens: 300) else { return ctx }
        let detail = Self.tidy(r2.text)
        lap("vlm_detail")
        var selfConsistent = Self.sameAnswer(first, detail)
        if !selfConsistent { selfConsistent = await apple.reconcile(question: question, a: first, b: detail, ocr: ocrText)?.agree ?? false }
        var appleAgrees = Self.sameAnswer(detail, second)
        if !appleAgrees { appleAgrees = await apple.reconcile(question: question, a: detail, b: second, ocr: ocrText)?.agree ?? false }
        lap("apple_judge2")
        if appleAgrees {
            ctx.answer = detail; ctx.confidence = 0.8
            ctx.evidence.append("detail pass agrees with apple")
        } else if selfConsistent {
            ctx.answer = first; ctx.confidence = 0.6
            ctx.evidence.append("lfm3 consistent across resolutions; apple disagrees")
        } else {
            // Unresolved: keep the primary (best-measured) answer, flag low confidence.
            ctx.answer = first; ctx.confidence = 0.35
            ctx.evidence.append("unresolved disagreement; alternative answers: '\(detail.prefix(80))' / '\(second.prefix(80))'")
        }
        return ctx
    }

    /// Cheap deterministic agreement: same normalized text, or one short answer inside the other.
    static func sameAnswer(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> [String] {
            let fillers: Set<String> = ["the", "a", "an", "is", "are", "answer", "it", "this", "shown", "on", "screen"]
            return s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." })
                .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
                .filter { !$0.isEmpty && !fillers.contains($0) }
        }
        let x = norm(a), y = norm(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let (short, long) = x.count <= y.count ? (x, y) : (y, x)
        guard short.count <= 4 else { return false }
        // every token of the short answer appears, in order, in the long one
        var i = long.startIndex
        for t in short {
            guard let j = long[i...].firstIndex(of: t) else { return false }
            i = long.index(after: j)
        }
        return true
    }

    static func anchoredPrompt(_ question: String, _ ocr: String) -> String {
        """
        Text on this screen, read by OCR (position as % from left,top):
        \(ocr)

        Use that text when it is relevant. Answer briefly and only from what is visible.
        Do not repeat the position markers.
        Question: \(question)
        """
    }

    /// Strip echoed OCR markers / boxes from VLM output.
    static func tidy(_ s: String) -> String {
        s.replacingOccurrences(of: #"\[\d{1,4}(,\s?\d{1,4}){1,3}\]\s*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: helpers

    static func ruleRoute(_ q: String) -> Route {
        let l = q.lowercased()
        if ["where is", "where's", "where are", "point to", "locate ", "click", "position of", "coordinates of"].contains(where: l.contains) {
            return .locate
        }
        if ["what does it say", "read", "text", "quote", "copy", "what is written", "error message", "title of",
            "url", "how much", "price", "total", "amount", "date", "number"].contains(where: l.contains) {
            return .read
        }
        return .describe
    }

    static func ocrDigest(_ ocr: [Located], bounds: Box, limit: Int) -> String {
        ocr.sorted { ($0.box.y, $0.box.x) < ($1.box.y, $1.box.x) }.prefix(limit).map { l in
            let px = Int((l.box.x - bounds.x) / max(bounds.w, 1) * 100)
            let py = Int((l.box.y - bounds.y) / max(bounds.h, 1) * 100)
            return "[\(px),\(py)] \(l.text)"
        }.joined(separator: "\n")
    }

    private func rank(_ q: String, _ items: [Located]) -> [(item: Located, score: Double)] {
        items.compactMap { i in
            let s = Match.score(query: q, name: i.text, role: i.role)
            return s > 0 ? (i, s) : nil
        }.sorted { a, b in a.score != b.score ? a.score > b.score : a.item.box.area < b.item.box.area }
    }

    private func target(_ i: Located, source: String, confidence: Double) -> Target {
        Target(label: i.text, box: i.box, x: i.box.midX, y: i.box.midY, source: source, confidence: confidence,
               axElement: i.source == "ax" ? i.axElement : nil)
    }

    private func fmt(_ d: Double) -> String { String(format: "%.2f", d) }
}
