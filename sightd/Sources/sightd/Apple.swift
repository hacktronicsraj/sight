import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Apple Intelligence on-device model (Foundation Models, macOS 27). Jobs:
///   answerFromText  answer over exact Vision OCR text (fallback when LFM3 is offline)
///   answerFromImage independent second look at the image (image attachments)
///   reconcile       judge whether two answers agree (guided generation) + merged answer
///   choose          pick among candidate elements (opt-in: SIGHT_APPLE_CHOOSE=1; lost to a rule in eval)
/// Every method returns nil when the model is unavailable, so the pipeline degrades.
///
/// Guided generation uses runtime `DynamicGenerationSchema`, not `@Generable`: the
/// macro plugin ships only with full Xcode, and this builds with the Command Line Tools.
final class AppleModel: @unchecked Sendable {
    struct Verdict { var agree: Bool; var answer: String }

    var available: Bool { refresh(); return _available }
    var canSeeImages: Bool { refresh(); return _images }
    var status: String { refresh(); return _status }

    private var _available = false
    private var _images = false
    private var _status = "not built with FoundationModels (needs the macOS 27 SDK)"
    private var checked = Date.distantPast
    /// Off switch for tests / users: SIGHT_APPLE=0
    private let enabled = ProcessInfo.processInfo.environment["SIGHT_APPLE"] != "0"

    #if canImport(FoundationModels)
    private func refresh() {
        guard Date().timeIntervalSince(checked) > 30 else { return }  // availability can change (model download)
        checked = Date()
        guard enabled else { _available = false; _status = "disabled (SIGHT_APPLE=0)"; return }
        guard #available(macOS 27.0, *) else { _status = "needs macOS 27"; return }
        let m = SystemLanguageModel.default
        switch m.availability {
        case .available:
            _available = true
            _images = m.capabilities.contains(.vision)
            _status = "available" + (_images ? " (text + images)" : " (text only)")
        case .unavailable(let why):
            _available = false
            _status = "unavailable: \(why)" + (why == .modelNotReady ? " — still downloading; check System Settings > Apple Intelligence" : "")
        @unknown default:
            _available = false; _status = "unavailable"
        }
    }

    private func choice(_ name: String, _ options: [String]) throws -> GenerationSchema {
        let root = DynamicGenerationSchema(name: name, properties: [
            .init(name: "value", schema: DynamicGenerationSchema(name: name + "Value", anyOf: options))])
        return try GenerationSchema(root: root, dependencies: [])
    }

    /// The local decision model: does the screen (as text) satisfy `condition`? nil = can't tell.
    func holds(condition: String, screen: String) async -> Bool? {
        guard available, #available(macOS 27.0, *) else { return nil }
        do {
            // Screen text is arbitrary third-party content; the default guardrails reject a lot of it.
            let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
            let s = LanguageModelSession(model: model, instructions: """
                You check whether a computer screen is in an expected state, using only the screen text given
                (app, window title, focused element, interactive elements with their values, and on-screen text).
                Answer yes only if the text clearly shows the condition holds; otherwise no.
                """)
            let r = try await s.respond(to: "Screen:\n\(screen)\n\nCondition: \(condition)\nDoes the condition hold?",
                                        schema: try choice("Holds", ["yes", "no"]))
            let v = (try? r.content.value(String.self, forProperty: "value")) ?? ""
            return v == "yes" ? true : v == "no" ? false : nil
        } catch { log("holds: \(error)"); return nil }
    }

    func answerFromText(question: String, ocr: String) async -> String? {
        guard available, #available(macOS 27.0, *) else { return nil }
        do {
            let s = LanguageModelSession(instructions: """
                You answer questions about a computer screen using only the OCR text given.
                Each OCR line starts with its position as [x%,y%]; never copy those markers.
                Answer in one or two sentences, quoting the relevant text exactly. Never list the OCR lines.
                If the text does not contain the answer, reply exactly: NOT_FOUND
                """)
            let r = try await s.respond(to: "OCR text:\n\(ocr)\n\nQuestion: \(question)")
            let a = Self.clean(r.content)
            // A dump of the OCR is not an answer; let the VLM path handle it.
            let looksLikeDump = a.count > 600 || a.split(separator: "\n").count > 6
            return a.contains("NOT_FOUND") || a.isEmpty || looksLikeDump ? nil : a
        } catch { return nil }
    }

    func answerFromImage(question: String, image: String, ocr: String) async -> String? {
        guard available, canSeeImages, #available(macOS 27.0, *) else { return nil }
        do {
            let s = LanguageModelSession(instructions: "You look at a screenshot and answer briefly, only from what is visible.")
            let r = try await s.respond {
                "OCR text found on this screen (position as x%,y%):\n\(String(ocr.prefix(4000)))"
                "Question: \(question)"
                Attachment(imageURL: URL(fileURLWithPath: image))
            }
            return Self.clean(r.content)
        } catch { return nil }
    }

    /// Strip OCR position markers the model sometimes echoes.
    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: #"\[\d{1,3},\s?\d{1,3}\]\s*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func reconcile(question: String, a: String, b: String, ocr: String) async -> Verdict? {
        guard available, #available(macOS 27.0, *) else { return nil }
        do {
            let root = DynamicGenerationSchema(name: "Verdict", properties: [
                .init(name: "agree", description: "true if both answers say the same thing in substance",
                      schema: DynamicGenerationSchema(name: "Agree", anyOf: ["yes", "no"])),
                .init(name: "answer", description: "the best final answer, supported by the OCR text where possible",
                      schema: DynamicGenerationSchema(type: String.self)),
            ])
            let s = LanguageModelSession(instructions: """
                Two vision models answered the same question about a screenshot. Compare them against
                the OCR text (which is exact). Decide if they agree, then write the best final answer.
                Prefer facts that the OCR text supports. Be brief.
                """)
            let r = try await s.respond(to: """
                Question: \(question)
                Answer A: \(a)
                Answer B: \(b)
                OCR text:
                \(String(ocr.prefix(4000)))
                """, schema: try GenerationSchema(root: root, dependencies: []))
            return Verdict(agree: try r.content.value(String.self, forProperty: "agree") == "yes",
                           answer: Self.clean(try r.content.value(String.self, forProperty: "answer")))
        } catch { return nil }
    }

    func choose(query: String, options: [Located], image: String) async -> Int? {
        guard available, !options.isEmpty, #available(macOS 27.0, *) else { return nil }
        let list = options.enumerated().map { i, o in
            "\(i): \(o.role ?? "text") '\(o.text.prefix(60))' at (\(Int(o.box.midX)),\(Int(o.box.midY)))"
        }.joined(separator: "\n")
        do {
            let s = LanguageModelSession(instructions: "Pick the on-screen element that best matches what the user is looking for.")
            let schema = try choice("Pick", options.indices.map(String.init))
            let prompt = "Looking for: \(query)\nCandidates:\n\(list)"
            let r: LanguageModelSession.Response<GeneratedContent>
            if canSeeImages {
                r = try await s.respond(schema: schema) {
                    prompt
                    Attachment(imageURL: URL(fileURLWithPath: image))
                }
            } else {
                r = try await s.respond(to: prompt, schema: schema)
            }
            return Int(try r.content.value(String.self, forProperty: "value"))
        } catch { return nil }
    }
    #else
    private func refresh() {}
    func answerFromText(question: String, ocr: String) async -> String? { nil }
    func holds(condition: String, screen: String) async -> Bool? { nil }
    func answerFromImage(question: String, image: String, ocr: String) async -> String? { nil }
    func reconcile(question: String, a: String, b: String, ocr: String) async -> Verdict? { nil }
    func choose(query: String, options: [Located], image: String) async -> Int? { nil }
    #endif
}
