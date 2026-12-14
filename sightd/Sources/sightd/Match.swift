import Foundation

/// Cheap lexical matching between a user query ("the Send button") and UI names.
enum Match {
    static let roleWords: [String: [String]] = [
        "AXButton": ["button", "btn"], "AXTextField": ["field", "box", "input", "bar"],
        "AXTextArea": ["field", "box", "editor", "input"], "AXComboBox": ["field", "box", "bar", "dropdown"],
        "AXCheckBox": ["checkbox", "toggle", "check"], "AXRadioButton": ["radio", "option", "tab"],
        "AXPopUpButton": ["menu", "dropdown", "popup", "button"], "AXMenuButton": ["menu", "button"],
        "AXLink": ["link"], "AXTab": ["tab"], "AXSlider": ["slider"], "AXImage": ["image", "icon", "picture"],
        "AXStaticText": ["text", "label"], "AXSearchField": ["search", "field", "bar"],
    ]
    static let interactive: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXComboBox", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXLink", "AXTab", "AXSlider", "AXSearchField",
        "AXMenuItem", "AXCell", "AXRow", "AXDisclosureTriangle", "AXIncrementor",
    ]
    static let stop: Set<String> = ["the", "a", "an", "to", "on", "in", "of", "for", "where", "is", "click",
                                    "find", "point", "me", "show", "please", "that", "this", "with", "at"]

    static func tokens(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { !stop.contains($0) }
    }

    /// Quoted text in the query is treated as the exact label to look for.
    static func quoted(_ q: String) -> String? {
        for (o, c) in [("\"", "\""), ("'", "'"), ("“", "”")] {
            if let a = q.range(of: o), let b = q.range(of: c, range: a.upperBound..<q.endIndex), a.upperBound < b.lowerBound {
                return String(q[a.upperBound..<b.lowerBound])
            }
        }
        return nil
    }

    /// 0...1 score of how well `name` (with optional AX role) matches the query.
    static func score(query: String, name: String, role: String? = nil) -> Double {
        let n = name.lowercased().trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return 0 }
        if let q = quoted(query)?.lowercased() {
            if n == q { return 1 }
            return n.contains(q) ? 0.85 : 0
        }
        let qt = tokens(query)
        guard !qt.isEmpty else { return 0 }
        let rw = Set(role.flatMap { roleWords[$0] } ?? [])
        let core = coreTokens(query)
        let nt = Set(tokens(n))
        let hit = core.filter { t in nt.contains(t) || nt.contains(where: { $0.hasPrefix(t) && t.count >= 3 }) }.count
        var s = Double(hit) / Double(core.count)
        if s > 0, !rw.isEmpty, let last = qt.last, rw.contains(last) { s += 0.15 }  // role agrees
        if s > 0, nt.count > core.count + 3 {           // long text that merely mentions the words
            s *= max(0.25, 1 - Double(nt.count - core.count) / 12)
        }
        if n == core.joined(separator: " ") { s += 0.2 }
        return min(s, 1)
    }

    /// Query tokens minus a trailing role word: "the Copy link button" → [copy, link].
    static func coreTokens(_ query: String) -> [String] {
        var qt = tokens(query)
        let allRoleWords = Set(roleWords.values.joined()).union(["element", "icon", "control"])
        if qt.count > 1, let last = qt.last, allRoleWords.contains(last) { qt.removeLast() }
        return qt
    }

    /// The element's name is exactly what the query asks for.
    static func isExact(query: String, name: String) -> Bool {
        if let q = quoted(query) { return q.lowercased() == name.lowercased().trimmingCharacters(in: .whitespaces) }
        let core = coreTokens(query)
        return !core.isEmpty && tokens(name) == core
    }
}
