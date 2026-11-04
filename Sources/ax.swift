// Elements: the accessibility tree of apps, element IDs, finding, pressing, clicking and menus.
import AppKit
import ApplicationServices

/// A running app by name, bundle ID or PID.
func app(_ name: String) throws -> NSRunningApplication {
    let apps = NSWorkspace.shared.runningApplications
    if let a = apps.first(where: { $0.localizedName == name || $0.bundleIdentifier == name }) { return a }
    if let a = apps.first(where: { $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame }) { return a }
    if let pid = pid_t(name), let a = NSRunningApplication(processIdentifier: pid) { return a }
    throw Fail("no running app named \(name)")
}

func appElement(_ name: String) throws -> AXUIElement {
    let e = AXUIElementCreateApplication(try app(name).processIdentifier)
    AXUIElementSetMessagingTimeout(e, 3) // an app that hangs must not hang the agent
    return e
}

func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
}
func str(_ e: AXUIElement, _ a: String) -> String? {
    guard let v = attr(e, a) else { return nil }
    if let s = v as? String { return s.isEmpty ? nil : s }
    if let n = v as? NSNumber { return n.stringValue }
    return nil
}
func frame(_ e: AXUIElement) -> CGRect? {
    guard let p = attr(e, kAXPositionAttribute), let s = attr(e, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &pt)
    AXValueGetValue(s as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}
func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
func windows(_ root: AXUIElement) -> [AXUIElement] { (attr(root, kAXWindowsAttribute) as? [AXUIElement]) ?? [] }

func describe(_ e: AXUIElement) -> String {
    var s = str(e, kAXRoleAttribute) ?? "?"
    if let sr = str(e, kAXSubroleAttribute) { s += "/" + sr }
    for (label, a) in [("title", kAXTitleAttribute), ("desc", kAXDescriptionAttribute), ("id", kAXIdentifierAttribute),
                       ("help", kAXHelpAttribute)] {
        if let v = str(e, a) { s += " \(label)=\"\(v.prefix(80))\"" }
    }
    if let v = str(e, kAXValueAttribute) { s += " value=\"\(v.replacingOccurrences(of: "\n", with: "⏎").prefix(80))\"" }
    if let en = attr(e, kAXEnabledAttribute) as? Bool, !en { s += " disabled" }
    if let f = frame(e) { s += " @\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))" }
    return s
}

func dump(_ e: AXUIElement, _ depth: Int, _ max: Int, _ budget: inout Int) {
    guard budget > 0 else { return }
    budget -= 1
    print(String(repeating: "  ", count: depth) + describe(e))
    if depth < max { for c in children(e) { dump(c, depth + 1, max, &budget) } }
}

func find(_ e: AXUIElement, _ text: String, _ hits: inout [AXUIElement], _ depth: Int = 0) {
    guard depth < 40 else { return }
    for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute] where str(e, a) == text {
        hits.append(e); break
    }
    for c in children(e) { find(c, text, &hits, depth + 1) }
}

func axPress(_ e: AXUIElement) throws {
    let r = AXUIElementPerformAction(e, kAXPressAction as CFString)
    guard r == .success else { throw Fail("AXPress failed (\(r.rawValue)) on \(describe(e))") }
}

let axCommands: [Command] = [
    Command(name: "tree", summary: "accessibility tree of APP's windows: role, title/desc/value, identifier, frame",
            params: [Param("app", "app name, bundle ID or PID"), Param("depth", .number, optional: true, "max depth (default 12)")]) { a in
        let root = try appElement(try a.str("app"))
        var budget = 4000
        let depth = Int(try a.optNum("depth") ?? 12)
        for w in windows(root) { dump(w, 0, depth, &budget) }
        if budget == 0 { out("… (truncated at 4000 elements; pass a smaller depth)") }
    },
    Command(name: "press", summary: "AXPress the Nth element whose title, description or identifier is TEXT",
            params: [Param("app", "app name, bundle ID or PID"), Param("text", "exact title, description or identifier"),
                     Param("n", .number, optional: true, "which match, 1-based (default 1)")]) { a in
        let text = try a.str("text")
        var hits: [AXUIElement] = []
        find(try appElement(try a.str("app")), text, &hits)
        let n = Int(try a.optNum("n") ?? 1)
        guard n >= 1, hits.count >= n else { throw Fail("press: \(hits.count) element(s) match \"\(text)\"") }
        try axPress(hits[n - 1])
        out(describe(hits[n - 1]))
    },
    Command(name: "click", summary: "click at screen point X Y",
            params: [Param("x", .number, "screen x in points"), Param("y", .number, "screen y in points"),
                     Param("kind", .choice(["left", "right", "double"]), optional: true, "default left")]) { a in
        clickAt(CGPoint(x: try a.num("x"), y: try a.num("y")), a.opt("kind") ?? "left")
    },
    Command(name: "menu", summary: "choose a menu bar item by titles, e.g. \"File>Export…\"",
            params: [Param("app", "app name, bundle ID or PID"), Param("path", "titles separated by >")]) { a in
        let target = try app(try a.str("app"))
        target.activate(options: [])
        usleep(200_000)
        let root = AXUIElementCreateApplication(target.processIdentifier)
        guard let bar = attr(root, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else { throw Fail("menu: \(target.localizedName ?? "app") has no menu bar") }
        var el = bar as! AXUIElement
        for title in try a.str("path").split(separator: ">").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            var next: AXUIElement?
            var queue = children(el)
            while !queue.isEmpty, next == nil {
                let c = queue.removeFirst()
                if str(c, kAXTitleAttribute) == title { next = c } else if str(c, kAXRoleAttribute) == "AXMenu" { queue += children(c) }
            }
            guard let n = next else { throw Fail("menu: no item \"\(title)\"") }
            try axPress(n)
            usleep(150_000)
            el = n
        }
    },
]

let axTests: [(String, () throws -> Void)] = []
