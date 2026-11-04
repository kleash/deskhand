// Elements: the accessibility tree of apps, element IDs, finding, pressing, clicking, values, menus, status items, Dock.
// An element ID is the path from the app's AXWindows list: w0/3/1 is child 1 of child 3 of the first window. IDs hold no
// state, so they work across CLI calls and in the MCP server; they go stale when the window's tree changes.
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

func appElement(_ name: String) throws -> AXUIElement { axApp(try app(name).processIdentifier, timeout: 3) }
func axApp(_ pid: pid_t, timeout: Float) -> AXUIElement {
    let e = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(e, timeout) // an app that hangs must not hang the agent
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
func element(_ e: AXUIElement, _ a: String) -> AXUIElement? {
    guard let v = attr(e, a), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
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
func actions(_ e: AXUIElement) -> [String] {
    var names: CFArray?
    return AXUIElementCopyActionNames(e, &names) == .success ? (names as? [String]) ?? [] : []
}
func rect(_ f: CGRect) -> String { "@\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))" }

func describe(_ e: AXUIElement) -> String {
    var s = str(e, kAXRoleAttribute) ?? "?"
    if let sr = str(e, kAXSubroleAttribute) { s += "/" + sr }
    for (label, a) in [("title", kAXTitleAttribute), ("desc", kAXDescriptionAttribute), ("id", kAXIdentifierAttribute),
                       ("help", kAXHelpAttribute)] {
        if let v = str(e, a) { s += " \(label)=\"\(v.prefix(80))\"" }
    }
    if let v = str(e, kAXValueAttribute) { s += " value=\"\(v.replacingOccurrences(of: "\n", with: "⏎").prefix(80))\"" }
    if let en = attr(e, kAXEnabledAttribute) as? Bool, !en { s += " disabled" }
    if let f = frame(e) { s += " " + rect(f) }
    return s
}

// MARK: IDs and walking

/// A short hash of what an element is (role and labels, not its value or place). IDs carry it ("w0/3/1~a3f9") so an ID
/// that has gone stale and now points at a different element is refused instead of acting on the wrong thing.
func fingerprint(_ e: AXUIElement) -> String {
    var h: UInt32 = 2166136261
    for a in [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute] {
        for b in Array((str(e, a) ?? "").utf8) + [0] { h = (h ^ UInt32(b)) &* 16777619 }
    }
    return String(format: "%04x", h & 0xffff)
}

/// "w0/3/1" or "w0/3/1~a3f9" -> [0, 3, 1]; nil when malformed.
func parseID(_ id: String) -> [Int]? {
    let id = id.split(separator: "~", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
    guard id.hasPrefix("w") else { return nil }
    let parts = id.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map { Int($0) ?? -1 }
    return parts.contains(where: { $0 < 0 }) ? nil : parts
}

func resolve(_ appName: String, _ id: String) throws -> AXUIElement {
    guard let path = parseID(id) else { throw Fail("bad element ID \"\(id)\": expected w<window>/<child>/..., like w0/3/1") }
    let root = try appElement(appName)
    var e: AXUIElement?
    for i in path {
        let kids = e.map(children) ?? windows(root)
        guard i < kids.count else { throw Fail("element \(id) no longer exists; run find or see again") }
        e = kids[i]
    }
    if let fp = id.split(separator: "~").dropFirst().first, fingerprint(e!) != fp {
        throw Fail("element \(id) has changed (now \(describe(e!))); run find or see again")
    }
    return e!
}

func windowRoots(_ root: AXUIElement) -> [(id: String, el: AXUIElement)] { windows(root).enumerated().map { ("w\($0.offset)", $0.element) } }

/// Depth-first walk with IDs. Stops after `limit` elements or 5 s so huge trees (Xcode, browsers) can't hang it;
/// returns false when it stopped early.
@discardableResult
func walk(_ roots: [(id: String, el: AXUIElement)], limit: Int = 10_000, maxDepth: Int = 60,
          _ visit: (AXUIElement, String, Int) -> Void) -> Bool {
    var left = limit, complete = true
    let deadline = Date().addingTimeInterval(5)
    func go(_ e: AXUIElement, _ id: String, _ depth: Int) {
        guard complete else { return }
        guard left > 0, Date() < deadline else { complete = false; return }
        left -= 1
        visit(e, id + "~" + fingerprint(e), depth)
        if depth < maxDepth { for (i, c) in children(e).enumerated() { go(c, "\(id)/\(i)", depth + 1) } }
    }
    for r in roots { go(r.el, r.id, 0) }
    return complete
}

// MARK: Query matching (find, press, click, wait)

let textAttributes = [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, kAXValueAttribute, kAXHelpAttribute, "AXPlaceholderValue"]

/// Items whose texts contain `query` (case-insensitive), exact matches first, otherwise in the given order.
func ranked<T>(_ items: [(T, [String])], _ query: String) -> [T] {
    let q = query.lowercased()
    if q.isEmpty { return items.map(\.0) } // role-only search: every element (Foundation's contains("") is false)
    var exact: [T] = [], partial: [T] = []
    for (item, texts) in items {
        let t = texts.map { $0.lowercased() }
        if t.contains(q) { exact.append(item) } else if t.contains(where: { $0.contains(q) }) { partial.append(item) }
    }
    return exact + partial
}

/// --role AXButton (or just "button") against an element's role.
func roleMatches(_ role: String?, _ want: String?) -> Bool {
    guard let w = want?.lowercased() else { return true }
    guard let r = role?.lowercased() else { return false }
    return r == w || r == "ax" + w
}

func matches(_ appName: String, _ query: String, role: String?) throws -> (hits: [(id: String, el: AXUIElement)], complete: Bool) {
    var items: [((id: String, el: AXUIElement), [String])] = []
    let complete = walk(windowRoots(try appElement(appName))) { e, id, _ in
        guard roleMatches(str(e, kAXRoleAttribute), role) else { return }
        items.append(((id, e), textAttributes.compactMap { str(e, $0) }))
    }
    return (ranked(items, query), complete)
}

let cutShort = "search stopped at 10000 elements or 5 s; narrow it with --role, or use an ID from see"

/// The element named by --on ID, or the Nth match of QUERY (--query) and --role.
func target(_ a: Args, query key: String) throws -> (id: String, el: AXUIElement) {
    let appName = try a.str("app")
    if let id = a.opt("on") { return (id, try resolve(appName, id)) }
    guard let q = a.opt(key) else { throw Fail("give --on ID or a query") }
    let n = Int(try a.optNum("n") ?? 1)
    let (hits, complete) = try matches(appName, q, role: a.opt("role"))
    guard n >= 1, n <= hits.count else {
        throw Fail("\(hits.count) element(s) match \"\(q)\"\(a.opt("role").map { " with role \($0)" } ?? "")" + (complete ? "" : "; " + cutShort))
    }
    return hits[n - 1]
}

// MARK: Acting

func axPress(_ e: AXUIElement) throws {
    let r = AXUIElementPerformAction(e, kAXPressAction as CFString)
    guard r == .success else { throw Fail("AXPress failed (\(r.rawValue)) on \(describe(e))") }
}

/// Clicks the center of the element's frame after bringing its app and window forward. Refuses when another app's
/// window still covers that point, so a click never lands somewhere unintended.
func clickCenter(_ e: AXUIElement, _ kind: String) throws -> CGPoint {
    guard let f = frame(e), f.width > 0, f.height > 0 else { throw Fail("no frame to click on \(describe(e))") }
    var pid: pid_t = 0
    AXUIElementGetPid(e, &pid)
    if let a = NSRunningApplication(processIdentifier: pid), !a.isActive { a.activate(options: []) }
    if let w = element(e, kAXWindowAttribute) { AXUIElementPerformAction(w, kAXRaiseAction as CFString) }
    usleep(200_000)
    let p = CGPoint(x: f.midX, y: f.midY)
    // The front normal-level window under the point; AX hit-testing is unreliable here (it fails for some apps).
    // shortcut: floating panels (layer > 0) are not checked; add them if clicks land on palettes.
    let wins = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let top = wins.first { w in
        (w[kCGWindowLayer as String] as? Int) == 0 && (w[kCGWindowAlpha as String] as? Double ?? 1) > 0
            && (CGRect(dictionaryRepresentation: w[kCGWindowBounds as String] as! CFDictionary)?.contains(p) ?? false)
    }
    let topPid = top?[kCGWindowOwnerPID as String] as? pid_t
    guard topPid == pid else {
        let other = topPid.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "no window"
        throw Fail("not clicking: \(other) is on top at \(Int(p.x)),\(Int(p.y)), the center of \(describe(e)); bring its window forward or use press")
    }
    clickAt(p, kind)
    return p
}

/// AXPress, or a click at the center when the element has no AXPress action. Returns what it did.
func pressOrClick(_ e: AXUIElement) throws -> String {
    if actions(e).contains(kAXPressAction) { try axPress(e); return "pressed" }
    let p = try clickCenter(e, "left")
    return "clicked \(Int(p.x)),\(Int(p.y))"
}

/// Lists `items` whose label contains NAME, or presses the first one (menubar, dock).
func listOrClick(_ items: [(label: String, el: AXUIElement)], _ a: Args) throws {
    let name = a.opt("name")?.lowercased()
    let hits = items.filter { name == nil || $0.label.lowercased().contains(name!) }
    if a.opt("action") == "click" {
        guard name != nil else { throw Fail("click: give NAME") }
        guard let h = hits.first else { throw Fail("nothing matches \"\(a.opt("name")!)\"; list them first") }
        out(try pressOrClick(h.el) + " " + h.label)
    } else {
        for h in hits { out(h.label + (frame(h.el).map { "  " + rect($0) } ?? "")) }
    }
}

// MARK: see

let actionableRoles: Set<String> = ["AXButton", "AXTextField", "AXTextArea", "AXComboBox", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
                                    "AXMenuButton", "AXLink", "AXTab", "AXSlider", "AXRow", "AXCell"]

/// The element's own text, else its first child's (a cell's text usually lives in an AXStaticText child).
func label(_ e: AXUIElement) -> String? {
    let own = { (x: AXUIElement) in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, "AXPlaceholderValue", kAXIdentifierAttribute].lazy.compactMap { str(x, $0) }.first }
    return own(e) ?? children(e).lazy.compactMap(own).first
}

// MARK: menus

/// "⌃⌥⇧⌘N" from AXMenuItemCmdChar and AXMenuItemCmdModifiers (bits: 1 shift, 2 option, 4 control, 8 no command, 16 fn).
func shortcutText(_ char: String, _ mods: Int) -> String {
    (mods & 16 != 0 ? "fn" : "") + (mods & 4 != 0 ? "⌃" : "") + (mods & 2 != 0 ? "⌥" : "") + (mods & 1 != 0 ? "⇧" : "") + (mods & 8 == 0 ? "⌘" : "") + char
}

/// The item titled `title` under a menu bar or menu item, looking through the AXMenu in between.
func menuChild(_ el: AXUIElement, _ title: String) -> AXUIElement? {
    var queue = children(el), fallback: AXUIElement?
    while !queue.isEmpty {
        let c = queue.removeFirst()
        let t = str(c, kAXTitleAttribute)
        if t == title { return c }
        if fallback == nil, t?.caseInsensitiveCompare(title) == .orderedSame { fallback = c }
        if str(c, kAXRoleAttribute) == "AXMenu" { queue += children(c) }
    }
    return fallback
}

let appParam = Param("app", "app name, bundle ID or PID")
let roleParam = Param("role", optional: true, named: true, "only this role, e.g. AXButton")

let axCommands: [Command] = [
    Command(name: "tree", summary: "accessibility tree of APP's windows: [id] role, title/desc/value, identifier, frame",
            params: [appParam, Param("depth", .number, optional: true, "max depth (default 12)")]) { a in
        let depth = Int(try a.optNum("depth") ?? 12)
        let complete = walk(windowRoots(try appElement(try a.str("app"))), limit: 4000, maxDepth: depth) { e, id, d in
            out(String(repeating: "  ", count: d) + "[\(id)] " + describe(e))
        }
        if !complete { out("… (stopped at 4000 elements or 5 s; pass a smaller depth or use find)") }
    },
    Command(name: "find", summary: "elements whose title, description, identifier, value, help or placeholder contains QUERY",
            params: [appParam, Param("query", "text to look for, case-insensitive; exact matches come first"), roleParam,
                     Param("limit", .number, optional: true, named: true, "most matches to print (default 50)")]) { a in
        let (hits, complete) = try matches(try a.str("app"), try a.str("query"), role: a.opt("role"))
        let limit = Int(try a.optNum("limit") ?? 50)
        for h in hits.prefix(limit) { out("[\(h.id)] " + describe(h.el)) }
        if hits.count > limit { out("… \(hits.count - limit) more (--limit)") }
        if hits.isEmpty { out("no match") }
        if !complete { out("… " + cutShort) }
    },
    Command(name: "press", summary: "AXPress an element by QUERY or --on ID (clicks its center when it has no AXPress)",
            params: [appParam, Param("query", optional: true, "text to look for, as in find"),
                     Param("on", optional: true, named: true, "element ID from find, see or tree"), roleParam,
                     Param("n", .number, optional: true, named: true, "which match, 1-based (default 1)")]) { a in
        let t = try target(a, query: "query")
        out(try pressOrClick(t.el) + " [\(t.id)] " + describe(t.el))
    },
    Command(name: "click", summary: "click at X Y, or the center of an element (--app with --on ID or --query Q)",
            params: [Param("x", .number, optional: true, "screen x in points"), Param("y", .number, optional: true, "screen y in points"),
                     Param("kind", .choice(["left", "right", "double"]), optional: true, "default left; with --app, give it as --kind"),
                     Param("app", optional: true, named: true, "app name, bundle ID or PID, to click an element"),
                     Param("on", optional: true, named: true, "element ID from find, see or tree"),
                     Param("query", optional: true, named: true, "text to look for, as in find"), roleParam,
                     Param("n", .number, optional: true, named: true, "which match, 1-based (default 1)")]) { a in
        let kind = a.opt("kind") ?? "left"
        if a.has("app") {
            let t = try target(a, query: "query")
            let p = try clickCenter(t.el, kind)
            out("clicked \(Int(p.x)),\(Int(p.y)) [\(t.id)] " + describe(t.el))
        } else {
            guard let x = try a.optNum("x"), let y = try a.optNum("y") else { throw Fail("click: give X Y, or --app with --on ID or --query Q") }
            clickAt(CGPoint(x: x, y: y), kind)
        }
    },
    Command(name: "action", summary: "perform an AX action (AXShowMenu, AXIncrement, AXRaise, AXConfirm…) on element ID; none lists them",
            params: [appParam, Param("id", "element ID"), Param("action", optional: true, "action name; omit to list")]) { a in
        let id = try a.str("id"), e = try resolve(try a.str("app"), id)
        guard let name = a.opt("action") else {
            for n in actions(e) {
                var d: CFString?
                AXUIElementCopyActionDescription(e, n as CFString, &d)
                out(n + ((d as String?).map { $0.isEmpty || $0 == n ? "" : "  \($0)" } ?? ""))
            }
            if actions(e).isEmpty { out("no actions on [\(id)] " + describe(e)) }
            return
        }
        // Some apps report success for actions they don't have, so check the list first.
        guard actions(e).contains(name) else { throw Fail("\(name) is not an action of [\(id)] \(describe(e)); it has: \(actions(e).joined(separator: " "))") }
        let r = AXUIElementPerformAction(e, name as CFString)
        guard r == .success else { throw Fail("\(name) failed (\(r.rawValue)) on [\(id)] \(describe(e))") }
        out("\(name) [\(id)] " + describe(e))
    },
    Command(name: "set-value", summary: "set element ID's value (text field, slider, …) and print it back",
            params: [appParam, Param("id", "element ID"), Param("value", "the new value")]) { a in
        let id = try a.str("id"), e = try resolve(try a.str("app"), id), value = try a.str("value")
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &settable)
        guard settable.boolValue else { throw Fail("set-value: [\(id)] \(describe(e)) has no settable value") }
        // Sliders, steppers and checkboxes hold numbers; a string there is refused.
        let new: AnyObject = attr(e, kAXValueAttribute) is NSNumber ? (Double(value).map { NSNumber(value: $0) } ?? value as NSString) : value as NSString
        let r = AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, new)
        guard r == .success else { throw Fail("set-value failed (\(r.rawValue)) on [\(id)] \(describe(e))") }
        out(str(e, kAXValueAttribute) ?? "")
    },
    Command(name: "wait", summary: "wait until an element matching QUERY appears (or is --gone); polls every 250 ms",
            params: [appParam, Param("query", "text to look for, as in find"), roleParam,
                     Param("gone", .flag, "wait for it to disappear instead"),
                     Param("timeout", .number, optional: true, named: true, "seconds (default 10)")]) { a in
        let appName = try a.str("app"), q = try a.str("query"), gone = a.flag("gone")
        let timeout = try a.optNum("timeout") ?? 10
        let deadline = Date().addingTimeInterval(timeout)
        var last = ""
        while true {
            do {
                let (hits, complete) = try matches(appName, q, role: a.opt("role"))
                if let h = hits.first {
                    if !gone { out("[\(h.id)] " + describe(h.el)); return }
                    last = "still there: [\(h.id)] " + describe(h.el)
                } else if !complete {
                    last = cutShort
                } else if gone { out("gone"); return } else { last = "no match" }
            } catch {
                if gone, (try? app(appName)) == nil { out("gone"); return }
                last = message(error) // not running yet: keep polling
            }
            guard Date() < deadline else { throw Fail("wait: timed out after \(timeout) s for \"\(q)\"\(gone ? " to go" : ""); last: \(last)") }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25)) // not usleep: NSWorkspace sees launches only via the run loop
        }
    },
    Command(name: "see", summary: "actionable elements of APP's front window as [id] role \"label\" @x,y wxh; --path also screenshots it",
            params: [appParam, Param("path", optional: true, named: true, "PNG to write with the front window"),
                     Param("annotate", .flag, "draw the element IDs onto the PNG")]) { a in
        let name = try a.str("app"), root = try appElement(name), ws = windows(root)
        guard !ws.isEmpty else { out("\(name) has no open window"); return }
        let front = element(root, kAXMainWindowAttribute) ?? element(root, kAXFocusedWindowAttribute)
        let i = front.flatMap { f in ws.firstIndex { CFEqual($0, f) } } ?? 0
        let bounds = frame(ws[i])
        var boxes: [(label: String, rect: CGRect)] = []
        let complete = walk([("w\(i)", ws[i])]) { e, id, _ in
            guard let role = str(e, kAXRoleAttribute), actionableRoles.contains(role), let f = frame(e), f.width > 0, f.height > 0,
                  bounds?.intersects(f) ?? true else { return }
            let text = label(e)
            if text == nil, role == "AXRow" || role == "AXCell" { return }
            out("[\(id)] \(role)\(str(e, kAXSubroleAttribute).map { "/" + $0 } ?? "") \"\((text ?? "").replacingOccurrences(of: "\n", with: "⏎").prefix(60))\" " + rect(f))
            boxes.append((id, f))
        }
        if boxes.isEmpty { out("no actionable elements in [w\(i)] " + describe(ws[i])) }
        if !complete { out("… (stopped at 10000 elements or 5 s)") }
        guard a.has("path") || a.flag("annotate") else { return }
        let path = URL(fileURLWithPath: a.opt("path") ?? NSTemporaryDirectory() + "deskhand-see.png").standardizedFileURL.path
        let covers = try capture(to: path, windowOf: try app(name).processIdentifier)
        if a.flag("annotate") { try annotate(path, origin: covers.origin, boxes: boxes) }
        out("image covers " + rect(covers) + ": pixel x,y is screen point x+\(Int(covers.minX)),y+\(Int(covers.minY))")
        outImage(path)
    },
    Command(name: "menu", summary: "choose a menu bar item by titles, e.g. \"File>Export…\"; --list (or no PATH) lists that level",
            params: [appParam, Param("path", optional: true, "titles separated by >"), Param("list", .flag, "list the items instead of choosing")]) { a in
        let target = try app(try a.str("app"))
        let root = axApp(target.processIdentifier, timeout: 3)
        guard let bar = element(root, kAXMenuBarAttribute) else { throw Fail("menu: \(target.localizedName ?? "app") has no menu bar") }
        let titles = (a.opt("path") ?? "").split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }
        if a.flag("list") || titles.isEmpty {
            // Reads the menus without opening them, so nothing is left open. shortcut: menus an app fills only on open
            // list as empty; open them with menu PATH first if that bites.
            var el = bar
            for t in titles {
                guard let n = menuChild(el, t) else { throw Fail("menu: no item \"\(t)\"") }
                el = n
            }
            let items = children(el).flatMap { str($0, kAXRoleAttribute) == "AXMenu" ? children($0) : [$0] }
            for c in items {
                guard let t = str(c, kAXTitleAttribute) else { continue } // separators
                var s = t
                if let ch = str(c, "AXMenuItemCmdChar") { s += "  " + shortcutText(ch, (attr(c, "AXMenuItemCmdModifiers") as? Int) ?? 0) }
                if children(c).contains(where: { str($0, kAXRoleAttribute) == "AXMenu" }), str(c, kAXRoleAttribute) != "AXMenuBarItem" { s += "  >" }
                if let en = attr(c, kAXEnabledAttribute) as? Bool, !en { s += "  (disabled)" }
                out(s)
            }
            return
        }
        target.activate(options: [])
        usleep(200_000)
        var el = bar
        for title in titles {
            guard let n = menuChild(el, title) else {
                if !CFEqual(el, bar) { try? pressCombo("esc") } // close the menu opened on the way
                throw Fail("menu: no item \"\(title)\"")
            }
            try axPress(n)
            usleep(150_000)
            el = n
        }
    },
    Command(name: "menubar", summary: "status items (right side of the menu bar): list, or click the one whose app, title or description has NAME",
            params: [Param("action", .choice(["list", "click"]), optional: true, "default list"),
                     Param("name", optional: true, "case-insensitive part of the app name, title or description")]) { a in
        var items: [(label: String, el: AXUIElement)] = []
        for ra in NSWorkspace.shared.runningApplications {
            // Short timeout: this asks every running process, and one hung app must not stall the list.
            guard let extras = element(axApp(ra.processIdentifier, timeout: 0.5), "AXExtrasMenuBar") else { continue }
            for c in children(extras) {
                // Most status items have no title or description, so the owning app's name is part of the label too.
                let text = [ra.localizedName ?? "?", str(c, kAXTitleAttribute), str(c, kAXDescriptionAttribute)].compactMap { $0 }
                items.append((text.joined(separator: ": "), c))
            }
        }
        try listOrClick(items, a)
    },
    Command(name: "dock", summary: "Dock items: list, or click the one whose title has NAME",
            params: [Param("action", .choice(["list", "click"]), optional: true, "default list"),
                     Param("name", optional: true, "case-insensitive part of the title")]) { a in
        let root = try appElement("com.apple.dock")
        let items = children(root).filter { str($0, kAXRoleAttribute) == "AXList" }.flatMap(children).compactMap { e -> (label: String, el: AXUIElement)? in
            guard let t = str(e, kAXTitleAttribute) else { return nil } // separators
            return (t + ((attr(e, "AXIsApplicationRunning") as? Bool) == true ? "  (running)" : ""), e)
        }
        try listOrClick(items, a)
    },
]

let axTests: [(String, () throws -> Void)] = [
    ("element IDs parse", {
        try check(parseID("w0") == [0] && parseID("w2/3/10") == [2, 3, 10] && parseID("w2/3~0af1") == [2, 3], "valid IDs")
        for bad in ["", "w", "0/1", "w0/", "w0//1", "w-1", "wx/1", "w0/1a"] { try check(parseID(bad) == nil, "rejects \"\(bad)\"") }
    }),
    ("query ranking: exact first, case-insensitive substring, tree order kept", {
        let items: [(String, [String])] = [("a", ["Save As…"]), ("b", ["save"]), ("c", ["Other", "Autosave"]), ("d", ["nothing"]), ("e", ["", "SAVE"])]
        try check(ranked(items, "Save") == ["b", "e", "a", "c"], "ranked \(ranked(items, "Save"))")
        try check(ranked(items, "zzz").isEmpty, "no match")
        try check(ranked(items, "").count == items.count, "empty query matches all")
        try check(roleMatches("AXButton", "button") && roleMatches("AXButton", "axbutton") && roleMatches("AXButton", nil)
                  && !roleMatches("AXButton", "AXCheckBox") && !roleMatches(nil, "AXButton"), "role filter")
    }),
    ("menu shortcut text", {
        try check(shortcutText("N", 0) == "⌘N" && shortcutText("N", 1) == "⇧⌘N" && shortcutText("F", 8 | 4) == "⌃F"
                  && shortcutText("S", 2 | 1) == "⌥⇧⌘S" && shortcutText("F", 24) == "fnF", "modifiers")
    }),
]
