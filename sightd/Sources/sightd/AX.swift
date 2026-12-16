import AppKit
import ApplicationServices

/// One UI element from the macOS Accessibility tree. Frame is in global screen
/// points, top-left origin (same space as CGWindow bounds).
struct AXNode: Codable {
    var role: String
    var subrole: String?
    var title: String?
    var label: String?      // AXDescription
    var value: String?
    var identifier: String?
    var help: String? = nil  // AXHelp (tooltip), read only for otherwise unnamed elements
    var x: Double, y: Double, w: Double, h: Double
    var depth: Int
    /// Live handle to the element, so actions can run on it directly (background lane).
    /// Not encoded: it only means something inside this process, for this run.
    var element: AXUIElement? = nil

    enum CodingKeys: String, CodingKey {
        case role, subrole, title, label, value, identifier, help, x, y, w, h, depth
    }

    /// The best human-readable name for matching against a query.
    var name: String {
        [title, label, value, help, usefulIdentifier].compactMap { $0 }.first { !$0.isEmpty && !(subrole == "AXSecureTextField" && $0 == value) } ?? ""
    }

    /// Developer ids like "_NS:123" or UUIDs say nothing to a user or a planner.
    var usefulIdentifier: String? {
        guard let id = identifier, !id.hasPrefix("_NS:"), id.count <= 40,
              id.range(of: "^[0-9A-Fa-f-]{16,}$", options: .regularExpression) == nil else { return nil }
        return id
    }
}

enum AX {
    static var trusted: Bool { AXIsProcessTrusted() }

    static func promptForTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Walks the focused window of the frontmost app.
    static func frontmostWindow(maxNodes: Int = 3000, maxDepth: Int = 40) -> (app: String, nodes: [AXNode]) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return ("", []) }
        return focusedWindow(of: app, maxNodes: maxNodes, maxDepth: maxDepth)
    }

    /// Walks the focused window of `app`.
    static func focusedWindow(of app: NSRunningApplication, maxNodes: Int = 3000, maxDepth: Int = 40) -> (app: String, nodes: [AXNode]) {
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        // Chrome/Electron only build their tree once an AT says hello.
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let root: AXUIElement = attr(appEl, kAXFocusedWindowAttribute) ?? appEl
        var out: [AXNode] = []
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        while let (el, depth) = stack.popLast(), out.count < maxNodes {
            let node = makeNode(el, depth: depth)
            if let node { out.append(node) }
            guard depth < maxDepth else { continue }
            var kids: [AXUIElement] = attr(el, kAXChildrenAttribute) ?? []
            // Big tables/outlines (Finder with 800+ files) list every row as a child; reading them
            // all took ~6 s. Only the rows on screen matter.
            if let r = node?.role, r == "AXOutline" || r == "AXTable", kids.count > 60,
               let rows: [AXUIElement] = attr(el, kAXVisibleRowsAttribute), !rows.isEmpty {
                kids = rows
            }
            for k in kids.reversed() { stack.append((k, depth + 1)) }
        }
        return (app.localizedName ?? "", out)
    }

    /// The element that has keyboard focus in the frontmost app.
    static func focusedElement() -> AXNode? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        guard let el: AXUIElement = attr(appEl, kAXFocusedUIElementAttribute) else { return nil }
        return makeNode(el, depth: 0)
    }

    private static func makeNode(_ el: AXUIElement, depth: Int) -> AXNode? {
        guard let role: String = attr(el, kAXRoleAttribute) else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        if let v: AXValue = attr(el, kAXPositionAttribute) { AXValueGetValue(v, .cgPoint, &pos) }
        if let v: AXValue = attr(el, kAXSizeAttribute) { AXValueGetValue(v, .cgSize, &size) }
        guard size.width > 1, size.height > 1 else { return nil }
        let value: String? = (attr(el, kAXValueAttribute) as Any?).flatMap { v in
            guard let s = v as? String, !s.isEmpty else { return nil }
            return String(s.prefix(200))
        }
        var node = AXNode(role: role, subrole: attr(el, kAXSubroleAttribute),
                          title: nonEmpty(attr(el, kAXTitleAttribute)),
                          label: nonEmpty(attr(el, kAXDescriptionAttribute)),
                          value: value, identifier: nonEmpty(attr(el, kAXIdentifierAttribute)),
                          x: pos.x, y: pos.y, w: size.width, h: size.height, depth: depth)
        if node.title == nil, node.label == nil, node.value == nil {
            node.help = nonEmpty(attr(el, kAXHelpAttribute))
        }
        node.element = el
        return node
    }

    // MARK: background lane (act through Accessibility, no pointer, no key events)

    /// Roles where a "click" means put the caret in, so AXConfirm (= Return) must never stand in for it.
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"]

    enum PressResult {
        case done(action: String)                   // the app accepted the action
        case timedOut(action: String)               // sent, but the app didn't reply in time (menus, modal sheets)
        case unsupported(String)                    // no suitable action / element gone: use the pointer
        case failed(action: String, code: Int32)    // the app refused it
    }

    /// Presses an element without moving the pointer or activating its app. Tries AXPress, then
    /// AXPick (menu items), then AXConfirm (not on text inputs, where it means Return).
    /// AXOpen is deliberately not used: on Finder items it opens (a double click), while a
    /// single click only selects.
    static func press(_ el: AXUIElement) -> PressResult {
        AXUIElementSetMessagingTimeout(el, 1.0)
        var namesRef: CFArray?
        let err = AXUIElementCopyActionNames(el, &namesRef)
        guard err == .success, let names = namesRef as? [String] else {
            return .unsupported(err == .invalidUIElement ? "element is gone" : "no actions (\(err.rawValue))")
        }
        let role: String = attr(el, kAXRoleAttribute) ?? ""
        let subrole: String = attr(el, kAXSubroleAttribute) ?? ""
        var order = [kAXPressAction as String, kAXPickAction as String]
        if !textRoles.contains(role), subrole != "AXSearchField" { order.append(kAXConfirmAction as String) }
        guard let action = order.first(where: names.contains) else {
            return .unsupported(names.isEmpty ? "no actions" : "only \(names.prefix(4).joined(separator: ","))")
        }
        switch AXUIElementPerformAction(el, action as CFString) {
        case .success: return .done(action: action)
        case .cannotComplete: return .timedOut(action: action)
        case .invalidUIElement: return .unsupported("element is gone")
        case let e: return .failed(action: action, code: e.rawValue)
        }
    }

    /// The window (or other top-level element) that holds `el`.
    static func window(of el: AXUIElement) -> AXUIElement? {
        attr(el, kAXWindowAttribute) ?? attr(el, kAXTopLevelUIElementAttribute)
    }

    /// A cheap fingerprint of what a window shows: roles, titles, values and child counts of up to
    /// `maxNodes` elements (one batched AX call per element). Small changes the live screen's
    /// coarse grid can't see (one digit in Calculator's display) still change this. 0 = window gone.
    static func digest(_ win: AXUIElement, maxNodes: Int = 250) -> Int {
        AXUIElementSetMessagingTimeout(win, 0.3)
        let names = [kAXRoleAttribute, kAXTitleAttribute, kAXValueAttribute, kAXChildrenAttribute] as CFArray
        var h = Hasher()
        var stack: [AXUIElement] = [win], n = 0
        while let el = stack.popLast(), n < maxNodes {
            var ref: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, names, [], &ref) == .success,
                  let vals = ref as? [AnyObject], vals.count == 4 else {
                if n == 0 { return 0 }
                continue
            }
            n += 1
            for v in vals.prefix(3) where CFGetTypeID(v) != AXValueGetTypeID() {
                h.combine(String(describing: v).prefix(200))   // missing attributes come back as AXValue errors
            }
            if CFGetTypeID(vals[3]) != AXValueGetTypeID(), let kids = vals[3] as? [AXUIElement] {
                h.combine(kids.count)
                stack.append(contentsOf: kids.reversed())
            }
        }
        let v = h.finalize()
        return v == 0 ? 1 : v
    }

    /// Current center of an element (it may have moved since observe); nil if unreadable.
    static func center(_ el: AXUIElement) -> (Double, Double)? {
        var pos = CGPoint.zero, size = CGSize.zero
        guard let p: AXValue = attr(el, kAXPositionAttribute), let s: AXValue = attr(el, kAXSizeAttribute),
              AXValueGetValue(p, .cgPoint, &pos), AXValueGetValue(s, .cgSize, &size), size.width > 1, size.height > 1 else { return nil }
        return (pos.x + size.width / 2, pos.y + size.height / 2)
    }

    /// The element as a node (fresh attributes), for risk checks.
    static func node(_ el: AXUIElement) -> AXNode? { makeNode(el, depth: 0) }

    /// Name of the app that owns the element.
    static func appName(_ el: AXUIElement) -> String? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.localizedName
    }

    /// True if the element sits inside web content (AXWebArea), where setting AXValue doesn't
    /// fire the page's input events.
    static func inWebArea(_ el: AXUIElement) -> Bool {
        var cur: AXUIElement? = el
        for _ in 0..<60 {
            guard let c = cur else { return false }
            if (attr(c, kAXRoleAttribute) as String?) == "AXWebArea" { return true }
            cur = attr(c, kAXParentAttribute)
        }
        return false
    }

    /// Whether text can be put into the element by setting its value (single-line native inputs).
    static func canSetText(_ el: AXUIElement) -> Bool {
        let role: String = attr(el, kAXRoleAttribute) ?? ""
        let subrole: String = attr(el, kAXSubroleAttribute) ?? ""
        guard ["AXTextField", "AXComboBox", "AXSearchField"].contains(role), subrole != "AXSecureTextField" else { return false }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue else { return false }
        return !inWebArea(el)
    }

    /// Focuses the element inside its app (no app activation) and appends `text` to its value.
    /// Returns the value read back, or nil if the app refused.
    @discardableResult
    static func setText(_ el: AXUIElement, append text: String) -> String? {
        AXUIElementSetMessagingTimeout(el, 1.0)
        AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let old: String = attr(el, kAXValueAttribute) ?? ""
        guard AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, (old + text) as CFString) == .success else { return nil }
        return attr(el, kAXValueAttribute) ?? ""
    }

    /// Puts a field's earlier value back (after a background attempt that showed no change).
    static func setText(_ el: AXUIElement, replace text: String) {
        AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, text as CFString)
    }

    /// AXConfirm on a text field: what Return does, delivered to the field itself.
    static func confirm(_ el: AXUIElement) -> Bool {
        var namesRef: CFArray?
        guard AXUIElementCopyActionNames(el, &namesRef) == .success, let names = namesRef as? [String],
              names.contains(kAXConfirmAction as String) else { return false }
        let r = AXUIElementPerformAction(el, kAXConfirmAction as CFString)
        return r == .success || r == .cannotComplete
    }

    static func nonEmpty(_ s: String?) -> String? { (s?.isEmpty ?? true) ? nil : s }

    static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &ref) == .success, let ref else { return nil }
        if T.self == AXValue.self { return (CFGetTypeID(ref) == AXValueGetTypeID()) ? (ref as! T) : nil }
        if T.self == AXUIElement.self { return (CFGetTypeID(ref) == AXUIElementGetTypeID()) ? (ref as! T) : nil }
        return ref as? T
    }
}
