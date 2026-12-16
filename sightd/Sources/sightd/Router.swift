import Foundation

/// Picks the Claude model per request: a fast model for simple one-app tasks, a strong one for
/// multi-step, multi-app, writing or judgment tasks. One warm session switches between them with the
/// stream-json `set_model` control request (it applies from the next API call, mid-turn too, and the
/// conversation carries over). A local heuristic, microseconds, no model call.
///   SIGHT_MODEL          force one model (no routing), as before
///   SIGHT_FAST_MODEL     default claude-sonnet-5-5
///   SIGHT_STRONG_MODEL   default claude-opus-5-5
/// Defaults from the 2026-12-17 benchmark (6 tasks × 2 runs per model, see README): per round trip Haiku
/// thought no faster than Sonnet (1.34 s vs 1.18 s; time to first token ~0.85 s for all three dominates)
/// and made more round trips and mistakes; Opus took ~0.2 s longer per round trip (longer outputs).
///   SIGHT_ROUTE=0        no routing: always the strong model
/// Escalation (see Agent.Session): a fast-model turn that errors, loops, or whose expects keep failing
/// is handed to the strong model in the same conversation.
enum Router {
    enum Tier: String { case fast, strong }

    struct Choice: Equatable {
        let tier: Tier
        let reason: String
    }

    static var env: [String: String] { ProcessInfo.processInfo.environment }
    static var forced: String? { env["SIGHT_MODEL"].flatMap { $0.isEmpty ? nil : $0 } }
    static var fastModel: String { env["SIGHT_FAST_MODEL"].flatMap { $0.isEmpty ? nil : $0 } ?? "claude-sonnet-5-5" }
    static var strongModel: String { env["SIGHT_STRONG_MODEL"].flatMap { $0.isEmpty ? nil : $0 } ?? "claude-opus-5-5" }
    static var enabled: Bool { env["SIGHT_ROUTE"] != "0" }

    static func model(_ t: Tier) -> String { t == .fast ? fastModel : strongModel }

    /// Words that mean writing, judging or open-ended work: the strong model.
    private static let hardWords = [
        "compare", "summarize", "summarise", "summary", "write", "draft", "compose", "reply", "respond", "rewrite",
        "translate", "figure out", "work out why", "explain", "analyze", "analyse", "investigate", "debug", "fix",
        "research", "review", "decide", "recommend", "which is better", "best one", "organize", "organise", "sort out",
        "plan", "fill in", "fill out", "form", "spreadsheet", "email", "emails", "message", "messages", "send", "post",
        "tweet", "comment", "buy", "order", "pay", "book", "delete", "remove", "log in", "login", "sign in", "logs", "every",
        "all the", "each", "go through", "check the", "find out", "look for", "why", "best",
    ]
    private static let hardRegex = try! NSRegularExpression(
        pattern: "\\b(" + hardWords.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|") + ")\\b")
    /// Sequencing words: more than one of these = several sub-steps.
    private static let thenWords = [" then ", " and then ", " after that", " afterwards", " next,", " finally", " once ", " after you", " and also "]

    static func route(_ text: String, mode: String? = nil) -> Choice {
        let s = " " + text.lowercased()
            .replacingOccurrences(of: "\n", with: " \n ")
            .replacingOccurrences(of: "’", with: "'") + " "
        let words = s.split(whereSeparator: { $0.isWhitespace }).count
        if mode == "guide" { return Choice(tier: .strong, reason: "guide mode") }
        // Not English (e.g. Telugu dictation): the strong model reads it better.
        if text.unicodeScalars.contains(where: { $0.properties.isAlphabetic && $0.value > 0x24F }) {
            return Choice(tier: .strong, reason: "non-Latin script")
        }
        // Numbered or bulleted lists, several lines.
        let lines = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if lines.count >= 3 { return Choice(tier: .strong, reason: "\(lines.count) lines") }
        if (try? NSRegularExpression(pattern: "(^|\\s)(2[.)]|second(ly)?,|step 2)")).map({ $0.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }) == true {
            return Choice(tier: .strong, reason: "numbered steps")
        }
        if words > 28 { return Choice(tier: .strong, reason: "\(words) words") }
        if let r = hardRegex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let w = Range(r.range(at: 1), in: s) {
            return Choice(tier: .strong, reason: "'\(s[w])'")
        }
        let thens = thenWords.reduce(0) { $0 + s.components(separatedBy: $1).count - 1 }
        // Clauses: "open X, go to Y, click Z and W" — count actions joined by commas / "and".
        let clauses = s.components(separatedBy: CharacterSet(charactersIn: ",;.")).filter { $0.split(separator: " ").count >= 2 }.count
            + max(0, s.components(separatedBy: " and ").count - 1)
        if thens >= 2 || clauses + thens >= 4 { return Choice(tier: .strong, reason: "\(clauses + thens) sub-steps") }
        // Two or more apps named.
        let apps = appsNamed(in: s)
        if apps.count >= 2 { return Choice(tier: .strong, reason: "apps: " + apps.sorted().joined(separator: ", ")) }
        return Choice(tier: .fast, reason: "simple (\(words) words)")
    }

    /// Distinct app names mentioned (installed apps plus common spoken names), whole words only.
    static func appsNamed(in s: String) -> Set<String> {
        var names = Set(Instant.installedApps().keys.filter { $0.count >= 4 })
        names.formUnion(["chrome", "safari", "finder", "spotify", "whatsapp", "slack", "mail", "notes", "calendar",
                         "messages", "excel", "terminal", "settings", "calculator", "spotify"])
        // App names that are also everyday words.
        let generic: Set<String> = ["music", "photos", "preview", "books", "news", "stocks", "home", "maps", "clock", "tips", "games"]
        var found = Set<String>()
        for n in names where !generic.contains(n) {
            if [" ", ",", ". ", "? ", "! ", "'s "].contains(where: { s.contains(" " + n + $0) }) {
                found.insert(canonical(n))
            }
        }
        return found
    }

    private static func canonical(_ n: String) -> String {
        switch n {
        case "chrome", "google chrome": return "chrome"
        case "settings", "system settings": return "settings"
        default: return n
        }
    }

    /// `sightd route-test`: the heuristic against known requests.
    static func selfTest() -> Int32 {
        let cases: [(String, Tier)] = [
            ("In Calculator compute 58 times 73 using the on-screen buttons", .fast),
            ("Open System Settings and go to Displays", .fast),
            ("In Google Chrome open youtube.com and search for lofi hip hop", .fast),
            ("What does the Calculator show?", .fast),
            ("In Chrome open a new tab and go to github.com", .fast),
            ("In Finder open the Downloads folder", .fast),
            ("open youtube in chrome, search 3blue1brown neural network, play the first video from 2:30", .fast),
            ("pause the video", .fast),
            ("where is the percent button?", .fast),
            ("Open WhatsApp and send a message to Priya saying I'm late", .strong),
            ("Go to Spotify, go through my gym playlist. In that, search for a song by Kanye West.", .strong),
            ("Open Chrome, switch to Sitsfarm profile, go to observability.sitsfarm.net, check the master pod logs in that.", .strong),
            ("1. Open Chrome.\n2. Open Sids Farm profile in Chrome.\n3. Go to AWS.", .strong),
            ("summarize this page", .strong),
            ("compare the prices of these two laptops", .strong),
            ("copy the address from Safari and paste it in Notes", .strong),
            ("reply to the last email", .strong),
            ("open the downloads folder in finder then sort by date then open the newest pdf", .strong),
            ("figure out why the build failed", .strong),
            ("whatsappలో చిక్కికి happy birthday చెప్పు", .strong),
        ]
        var fails = 0
        for (text, want) in cases {
            let c = route(text)
            let ok = c.tier == want
            if !ok { fails += 1 }
            print("\(ok ? "ok  " : "FAIL") \(c.tier.rawValue.padding(toLength: 6, withPad: " ", startingAt: 0)) \(String(text.prefix(70)).replacingOccurrences(of: "\n", with: " / "))  [\(c.reason)]")
        }
        print("\(cases.count - fails)/\(cases.count) passed")
        return fails == 0 ? 0 : 1
    }
}
