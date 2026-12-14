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
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        // Chrome/Electron only build their tree once an AT says hello.
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let root: AXUIElement = attr(appEl, kAXFocusedWindowAttribute) ?? appEl
        var out: [AXNode] = []
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        while let (el, depth) = stack.popLast(), out.count < maxNodes {
            if let node = makeNode(el, depth: depth) { out.append(node) }
            guard depth < maxDepth else { continue }
            let kids: [AXUIElement] = attr(el, kAXChildrenAttribute) ?? []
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
        return node
    }

    private static func nonEmpty(_ s: String?) -> String? { (s?.isEmpty ?? true) ? nil : s }

    private static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &ref) == .success, let ref else { return nil }
        if T.self == AXValue.self { return (CFGetTypeID(ref) == AXValueGetTypeID()) ? (ref as! T) : nil }
        if T.self == AXUIElement.self { return (CFGetTypeID(ref) == AXUIElementGetTypeID()) ? (ref as! T) : nil }
        return ref as? T
    }
}
