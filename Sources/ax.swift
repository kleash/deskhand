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

/// The app's AX element. A bare PID works for any process, apps or not (UserNotificationCenter's alerts).
func appElement(_ name: String) throws -> AXUIElement {
    if let pid = pid_t(name), (try? app(name)) == nil, kill(pid, 0) == 0 || errno == EPERM { return axApp(pid, timeout: 3) }
    let a = try app(name), e = axApp(a.processIdentifier, timeout: 3)
    if pid_t(name) == nil { exposeWebContent(e, a) }
    return e
}
/// Chromium and Electron build the page's accessibility tree only for an assistive client, so say we are one.
func exposeWebContent(_ e: AXUIElement, _ a: NSRunningApplication) {
    if AXUIElementSetAttributeValue(e, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success { return } // Electron
    guard let b = a.bundleURL, isChromium((try? FileManager.default.contentsOfDirectory(atPath: b.path + "/Contents/Frameworks")) ?? []),
          attr(e, "AXEnhancedUserInterface") as? Bool != true else { return }
    AXUIElementSetAttributeValue(e, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) // returns an error but works
    usleep(1_000_000) // the page's tree takes a moment to appear
}
func isChromium(_ frameworks: [String]) -> Bool { frameworks.contains { $0.hasSuffix(" Framework.framework") } }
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
    let ws = windows(try appElement(appName)), fp = id.split(separator: "~").dropFirst().first.map(String.init)
    func follow(_ w: Int) -> AXUIElement? {
        var e = ws.indices.contains(w) ? ws[w] : nil
        for i in path.dropFirst() {
            guard let kids = e.map(children), i < kids.count else { return nil }
            e = kids[i]
        }
        return e
    }
    let e = follow(path[0])
    // A transient window (a dialog, a "Suggested" list) can take w0 and push the document to w1.
    if let fp, e.map(fingerprint) != fp, ws.indices.contains(path[0]), str(ws[path[0]], kAXSubroleAttribute) != "AXStandardWindow",
       let moved = follow(path[0] + 1), fingerprint(moved) == fp { return moved }
    guard let e else { throw Fail("element \(id) no longer exists; run find or see again") }
    if let fp, fingerprint(e) != fp { throw Fail("element \(id) has changed (now \(describe(e))); run find or see again") }
    return e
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

/// The texts a query is matched against. With `valueExact` (press, click) a value counts only when it equals the query,
/// so a document whose text contains "save" is not taken for the Save button.
func queryTexts(_ texts: [(attr: String, text: String)], _ query: String, valueExact: Bool) -> [String] {
    texts.filter { !valueExact || $0.attr != kAXValueAttribute || $0.text.caseInsensitiveCompare(query) == .orderedSame }.map(\.text)
}

func matches(_ appName: String, _ query: String, role: String?, valueExact: Bool = false) throws -> (hits: [(id: String, el: AXUIElement)], complete: Bool) {
    var items: [((id: String, el: AXUIElement), [String])] = []
    let complete = walk(windowRoots(try appElement(appName))) { e, id, _ in
        guard roleMatches(str(e, kAXRoleAttribute), role) else { return }
        items.append(((id, e), queryTexts(textAttributes.compactMap { a in str(e, a).map { (a, $0) } }, query, valueExact: valueExact)))
    }
    return (ranked(items, query), complete)
}

func noWindow(_ name: String) -> String {
    "\(name) has no window on this Space: app activate \(name) switches to it (window restore \(name) if it is minimized)"
}

let cutShort = "search stopped at 10000 elements or 5 s; narrow it with --role, or use an ID from see"

/// The element named by --on ID, or the Nth match of QUERY (--query) and --role.
func target(_ a: Args, query key: String) throws -> (id: String, el: AXUIElement) {
    let appName = try a.str("app")
    if let id = a.opt("on") { return (id, try resolve(appName, id)) }
    guard let q = a.opt(key) else { throw Fail("give --on ID or a query") }
    let n = Int(try a.optNum("n") ?? 1)
    let (hits, complete) = try matches(appName, q, role: a.opt("role"), valueExact: true)
    guard n >= 1, n <= hits.count else {
        throw Fail((windows(try appElement(appName)).isEmpty ? noWindow(appName) + "; " : "") + "\(hits.count) element(s) match \"\(q)\"\(a.opt("role").map { " with role \($0)" } ?? "")" + (complete ? "" : "; " + cutShort))
    }
    return hits[n - 1]
}

// MARK: Acting

func axPress(_ e: AXUIElement) throws {
    let r = AXUIElementPerformAction(e, kAXPressAction as CFString)
    guard r == .success else { throw Fail("AXPress failed (\(r.rawValue)) on \(describe(e))") }
}

/// Foreground input raises the window and checks for occlusion. A background event can pass through
/// covering windows, but the element must belong to the window receiving it.
func centerPoint(_ e: AXUIElement, _ background: BackgroundWindow? = nil) throws -> CGPoint {
    let win = element(e, kAXWindowAttribute)
    // The visible part: inside its nearest scroll area, else its window (not the toolbar); a scrolled text area's
    // frame runs far past both, even off screen.
    var clip = win, up = e
    for _ in 0..<60 {
        guard let p = element(up, kAXParentAttribute) else { break }
        if str(p, kAXRoleAttribute) == "AXScrollArea" { clip = p; break }
        up = p
    }
    guard let f = frame(e).map({ ef in clip.flatMap(frame).map(ef.intersection) ?? ef }), f.width > 0, f.height > 0 else {
        throw Fail("no frame to click on \(describe(e))")
    }
    let p = CGPoint(x: f.midX, y: f.midY)
    if let background { try background.checkElement(e); return p }
    var pid: pid_t = 0
    AXUIElementGetPid(e, &pid)
    if let a = NSRunningApplication(processIdentifier: pid), !a.isActive { a.activate(options: []) }
    if let win { AXUIElementPerformAction(win, kAXRaiseAction as CFString) }
    usleep(200_000)
    // The front window under the point below the main menu level (floating panels and system prompts count), or an
    // open pop-up menu (layer 101); AX hit-testing is unreliable here (it fails for some apps).
    let wins = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let top = wins.first { w in
        let l = w[kCGWindowLayer as String] as? Int ?? -1
        guard ((0..<24).contains(l) || l == 101) && (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              let r = CGRect(dictionaryRepresentation: w[kCGWindowBounds as String] as! CFDictionary), r.contains(p) else { return false }
        // macOS 27 keeps a transparent display-sized Dock window at layer 20; only the Dock bar itself can cover something.
        return !(w[kCGWindowOwnerName as String] as? String == "Dock" && r.width * r.height > 0.5 * (NSScreen.screens.map { $0.frame.width * $0.frame.height }.min() ?? 0))
    }
    let topPid = top?[kCGWindowOwnerPID as String] as? pid_t
    guard topPid == pid else {
        let other = topPid.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "no window"
        throw Fail("not clicking: \(other) is on top at \(Int(p.x)),\(Int(p.y)), the center of \(describe(e)); bring its window forward or use press")
    }
    return p
}

func clickCenter(_ e: AXUIElement, _ kind: String, _ mods: [Modifier] = [], _ bg: BackgroundWindow? = nil) throws -> CGPoint {
    let p = try centerPoint(e, bg)
    try clickAt(p, kind, mods, background: bg)
    return p
}

/// An element named by an ID from see/find, or else by query text (the first match).
func specElement(_ app: String, _ spec: String) throws -> AXUIElement {
    let isID = spec.range(of: #"^w\d+(/\d+)*~\w+$"#, options: .regularExpression) != nil
    return try target(Args(values: ["app": [app], isID ? "on" : "q": [spec]]), query: "q").el
}

/// X Y, or the center of the element --on ID / --query Q of --app APP.
func pointArg(_ a: Args, _ cmd: String, _ bg: BackgroundWindow?) throws -> CGPoint {
    if a.has("app"), bg == nil || a.has("on") || a.has("query") { return try centerPoint(target(a, query: "query").el, bg) }
    if let bg, cmd == "scroll", !a.has("x"), !a.has("y") { return CGPoint(x: bg.bounds.midX, y: bg.bounds.midY) }
    guard let x = try a.optNum("x"), let y = try a.optNum("y") else { throw Fail("\(cmd): give X Y, or --app with --on ID or --query Q") }
    return CGPoint(x: x, y: y)
}
let elementPointParams = [mouseBackground, Param("app", optional: true, named: true, "app name, bundle ID or PID for elements or background coordinates"),
                          Param("on", optional: true, named: true, "element ID from find, see or tree"),
                          Param("query", optional: true, named: true, "text to look for, as in find, but a value must equal it"), roleParam,
                          Param("n", .number, optional: true, named: true, "which match, 1-based (default 1)")]

/// AXPress, or a click at the center when the element has no AXPress action. Returns what it did.
func pressOrClick(_ e: AXUIElement, background: Bool = false) throws -> String {
    if actions(e).contains(kAXPressAction) { try axPress(e); return "pressed" }
    guard !background else { throw Fail("no AXPress action. Use click --app APP --background --on ID for a window-only click") }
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
                                    "AXMenuButton", "AXLink", "AXTab", "AXSlider", "AXRow", "AXCell", "AXMenuItem"]

/// see's line for an actionable element with a frame inside `bounds`, and that frame; nil for anything else.
func seeLine(_ e: AXUIElement, _ id: String, within bounds: CGRect?) -> (text: String, frame: CGRect)? {
    guard let role = str(e, kAXRoleAttribute), actionableRoles.contains(role), let f = frame(e), f.width > 0, f.height > 0,
          role == "AXMenuItem" || bounds?.intersects(f) ?? true else { return nil } // an open menu may hang past its window
    let text = label(e)
    if text == nil, role == "AXRow" || role == "AXCell" { return nil }
    // Separators: no title or description (label() would fall back to an identifier like "_NS:314").
    if role == "AXMenuItem", str(e, kAXTitleAttribute) == nil, str(e, kAXDescriptionAttribute) == nil { return nil }
    return ("[\(id)] \(role)\(str(e, kAXSubroleAttribute).map { "/" + $0 } ?? "") \"\((text ?? "").replacingOccurrences(of: "\n", with: "⏎").prefix(60))\" " + rect(f), f)
}

// MARK: dialogs

/// Dialog windows on screen, whichever process owns them: system prompts belong to UserNotificationCenter,
/// CoreServicesUIAgent or SecurityAgent, not to the app being driven. `index` is the window's w<index>.
// shortcut: sheets and popups without an AXDialog/AXSystemDialog subrole are not listed; add them if prompts slip by.
func dialogWindows() -> [(pid: pid_t, owner: String, index: Int, el: AXUIElement)] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var seen = Set<pid_t>(), found: [(pid: pid_t, owner: String, index: Int, el: AXUIElement)] = []
    for w in list {
        guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, seen.insert(pid).inserted else { continue }
        for (i, win) in windows(axApp(pid, timeout: 0.5)).enumerated() where ["AXDialog", "AXSystemDialog"].contains(str(win, kAXSubroleAttribute) ?? "") {
            found.append((pid, w[kCGWindowOwnerName as String] as? String ?? "pid \(pid)", i, win))
        }
    }
    return found
}

/// The AXStaticText values in a dialog.
func dialogTexts(_ win: AXUIElement) -> [String] {
    var texts: [String] = []
    walk([("w", win)], limit: 300) { e, _, _ in
        if str(e, kAXRoleAttribute) == "AXStaticText", let v = str(e, kAXValueAttribute) { texts.append(v.replacingOccurrences(of: "\n", with: "⏎")) }
    }
    return texts
}

/// One line per dialog on screen other than `except`, with its buttons, so a prompt from another process is not missed.
func dialogHint(except: AXUIElement? = nil) -> [String] {
    dialogWindows().filter { d in except.map { !CFEqual($0, d.el) } ?? true }.map { d in
        let t = dialogTexts(d.el).first ?? str(d.el, kAXTitleAttribute) ?? ""
        var buttons: [String] = []
        walk([("w\(d.index)", d.el)], limit: 300) { e, id, _ in
            if str(e, kAXRoleAttribute) == "AXButton" { buttons.append("[\(id)] \"\(label(e) ?? "")\"") }
        }
        return "also on screen: dialog from \(d.owner) (pid \(d.pid)): \"\(t.count > 60 ? String(t.prefix(59)) + "…" : t)\""
            + (buttons.isEmpty ? " (deskhand dialogs)" : "; buttons: \(buttons.joined(separator: " ")) (press \(d.pid) --on ID)")
    }
}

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

/// One line per item under a menu bar or menu item: title, shortcut, ">" for a submenu, "(disabled)".
func menuLines(_ el: AXUIElement) -> [String] {
    children(el).flatMap { str($0, kAXRoleAttribute) == "AXMenu" ? children($0) : [$0] }.compactMap { c in
        guard let t = str(c, kAXTitleAttribute) else { return nil } // separators
        var s = t
        if let ch = str(c, "AXMenuItemCmdChar") { s += "  " + shortcutText(ch, (attr(c, "AXMenuItemCmdModifiers") as? Int) ?? 0) }
        if children(c).contains(where: { str($0, kAXRoleAttribute) == "AXMenu" }), str(c, kAXRoleAttribute) != "AXMenuBarItem" { s += "  >" }
        if let en = attr(c, kAXEnabledAttribute) as? Bool, !en { s += "  (disabled)" }
        return s
    }
}
func noMenuItem(_ title: String, _ el: AXUIElement) -> Fail { Fail("menu: no item \"\(title)\"; here: " + menuLines(el).joined(separator: ", ")) }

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
                     Param("limit", .number, optional: true, named: true, "most matches to print (default 50)"),
                     Param("full", .flag, "also print each match's whole value below it (a document's text), up to ~40,000 chars in all")]) { a in
        let (hits, complete) = try matches(try a.str("app"), try a.str("query"), role: a.opt("role"))
        let limit = Int(try a.optNum("limit") ?? 50)
        var left = 40_000, cut = 0
        for h in hits.prefix(limit) {
            out("[\(h.id)] " + describe(h.el))
            guard a.flag("full"), let v = str(h.el, kAXValueAttribute) else { continue }
            if left > 0 { out(String(v.prefix(left))) }
            cut += max(0, v.count - left); left = max(0, left - v.count)
        }
        if cut > 0 { out("… (\(cut) more chars; narrow with --role or a longer query)") }
        if hits.count > limit { out("… \(hits.count - limit) more (--limit)") }
        if hits.isEmpty { out(windows(try appElement(try a.str("app"))).isEmpty ? noWindow(try a.str("app")) : "no match") }
        if !complete { out("… " + cutShort) }
    },
    Command(name: "press", summary: "AXPress an element by QUERY or --on ID (foreground mode can fall back to a real click)",
            params: [appParam, Param("background", .flag, "require AXPress, never fall back to the real mouse"), Param("query", optional: true, "text to look for, as in find, but a value must equal it"),
                     Param("on", optional: true, named: true, "element ID from find, see or tree"), roleParam,
                     Param("n", .number, optional: true, named: true, "which match, 1-based (default 1)")]) { a in
        let t = try target(a, query: "query"), before = describe(t.el) // pressing may close its window
        out(try pressOrClick(t.el, background: a.flag("background")) + " [\(t.id)] " + before)
    },
    Command(name: "click", summary: "click at X Y, or the center of an element (--app with --on ID or --query Q)",
            params: [Param("x", .number, optional: true, "screen x in points"), Param("y", .number, optional: true, "screen y in points"),
                     Param("kind", .choice(["left", "right", "double", "triple"]), optional: true, "default left; with --app, give it as --kind"),
                     Param("modifiers", optional: true, named: true, "keys held during the click, comma-separated: cmd,shift,alt,ctrl (cmd-click, shift-click)"),
                     Param("text", optional: true, named: true, "click the Nth line of on-screen text containing this (OCR, for windows with no elements; needs --app)")] + elementPointParams) { a in
        let bg = try BackgroundWindow(a)
        let verb = bg == nil ? "clicked" : "sent background click to"
        let kind = a.opt("kind") ?? "left"
        let mods = try parseModifiers(a.opt("modifiers")?.split(separator: ",").map(String.init) ?? [])
        if let text = a.opt("text") {
            guard let name = a.opt("app") else { throw Fail("click --text: give --app APP") }
            let n = Int(try a.optNum("n") ?? 1), lines = try ocrLines(Args(values: ["app": [name]]), "click", query: text)
            guard n >= 1, n <= lines.count else { throw Fail("click --text: \(lines.count) line(s) contain \"\(text)\" in \(name)'s front window") }
            let p = CGPoint(x: lines[n - 1].rect.midX, y: lines[n - 1].rect.midY)
            try clickAt(p, kind, mods, background: bg)
            out("\(verb) \(Int(p.x)),\(Int(p.y)) \"\(lines[n - 1].text)\"")
        } else if a.has("app"), bg == nil || a.has("on") || a.has("query") {
            let t = try target(a, query: "query")
            let p = try clickCenter(t.el, kind, mods, bg)
            out("\(verb) \(Int(p.x)),\(Int(p.y)) [\(t.id)] " + describe(t.el))
        } else {
            try clickAt(pointArg(a, "click", bg), kind, mods, background: bg)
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
        let (timeout, note) = waitLimit(try a.optNum("timeout") ?? 10)
        let start = Date(), deadline = start.addingTimeInterval(timeout), before = dialogWindows().map(\.el)
        var last = "", polls = 0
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
            polls += 1
            // Every ~2 s: a new dialog (a sheet, a system prompt) won't go away by itself, so say so instead of timing out.
            if polls % 8 == 0, dialogWindows().contains(where: { d in !before.contains { CFEqual($0, d.el) } }) {
                throw Fail("wait: stopped after \(Int(Date().timeIntervalSince(start))) s: a dialog appeared" + dialogHint().map { "\n" + $0 }.joined())
            }
            guard Date() < deadline else {
                throw Fail("wait: timed out after \(timeout) s for \"\(q)\"\(gone ? " to go" : ""); last: \(last)\(note)" + dialogHint().map { "\n" + $0 }.joined())
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25)) // not usleep: NSWorkspace sees launches only via the run loop
        }
    },
    Command(name: "see", summary: "actionable elements of APP's front window as [id] role \"label\" @x,y wxh; --path also screenshots it",
            params: [appParam, Param("window", .number, optional: true, named: true, "window index w<N> from window list (default: the front window)"),
                     Param("path", optional: true, named: true, "PNG to write with the window"),
                     Param("annotate", .flag, "draw the element IDs onto the PNG")]) { a in
        let name = try a.str("app"), root = try appElement(name), ws = windows(root)
        guard !ws.isEmpty else { out(noWindow(name)); dialogHint().forEach(out); return }
        let front = element(root, kAXMainWindowAttribute) ?? element(root, kAXFocusedWindowAttribute)
        let i = try a.optNum("window").map(Int.init) ?? front.flatMap { f in ws.firstIndex { CFEqual($0, f) } } ?? 0
        guard ws.indices.contains(i) else { throw Fail("see: \(name) has \(ws.count) window(s); no w\(i)") }
        let bounds = frame(ws[i])
        var boxes: [(label: String, rect: CGRect)] = []
        let complete = walk([("w\(i)", ws[i])]) { e, id, _ in
            guard let l = seeLine(e, id, within: bounds) else { return }
            out(l.text)
            boxes.append((id, l.frame))
        }
        if boxes.isEmpty { out("no actionable elements in [w\(i)] " + describe(ws[i])) }
        if !complete { out("… (stopped at 10000 elements or 5 s)") }
        dialogHint(except: ws[i]).forEach(out)
        guard a.has("path") || a.flag("annotate") else { return }
        let path = URL(fileURLWithPath: a.opt("path") ?? NSTemporaryDirectory() + "deskhand-see.png").standardizedFileURL.path
        let covers = try a.has("window") ? capture(to: path, region: bounds) : capture(to: path, windowOf: try app(name).processIdentifier) // shortcut: a chosen window is cropped from the screen, so anything over it shows
        if a.flag("annotate") { try annotate(path, origin: covers.origin, boxes: boxes) }
        out("image covers " + rect(covers) + ": pixel x,y is screen point x+\(Int(covers.minX)),y+\(Int(covers.minY))")
        outImage(path)
    },
    Command(name: "dialogs", summary: "dialog windows on screen, whichever process owns them (system prompts too): text, elements, how to answer",
            params: []) { _ in
        let ds = dialogWindows()
        if ds.isEmpty { out("no dialogs on screen") }
        for d in ds {
            out("dialog from \(d.owner) (pid \(d.pid)): [w\(d.index)] " + describe(d.el))
            for t in dialogTexts(d.el) { out("  \"\(t)\"") }
            walk([("w\(d.index)", d.el)], limit: 300) { e, id, _ in
                if let l = seeLine(e, id, within: nil) { out(l.text) }
            }
            out("answer: press \(d.pid) --on ID, or press \(d.pid) \"BUTTON TITLE\" --role AXButton") // no real title: it would read as advice
        }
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
                guard let n = menuChild(el, t) else { throw noMenuItem(t, el) }
                el = n
            }
            menuLines(el).forEach(out)
            return
        }
        target.activate(options: [])
        usleep(200_000)
        var el = bar
        for title in titles {
            let n = menuChild(el, title)
            guard let n, attr(n, kAXEnabledAttribute) as? Bool != false else {
                let fail = n == nil ? noMenuItem(title, el) : Fail("menu: \"\(title)\" is disabled") // listed while the menu is open
                if !CFEqual(el, bar) { try? pressCombo("esc") } // close the menu opened on the way
                throw fail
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
        let texts = [(kAXTitleAttribute, "Save"), (kAXValueAttribute, "please save it"), (kAXValueAttribute, "SAVE")]
        try check(queryTexts(texts, "save", valueExact: true) == ["Save", "SAVE"], "press: value only when equal")
        try check(queryTexts(texts, "save", valueExact: false).count == 3, "find: every text")
        try check(roleMatches("AXButton", "button") && roleMatches("AXButton", "axbutton") && roleMatches("AXButton", nil)
                  && !roleMatches("AXButton", "AXCheckBox") && !roleMatches(nil, "AXButton"), "role filter")
    }),
    ("Chromium-family bundles by framework name", {
        try check(isChromium(["Sparkle.framework", "Google Chrome Framework.framework"]) && isChromium(["Electron Framework.framework"]), "chromium")
        try check(!isChromium(["Sparkle.framework", "Squirrel.framework"]) && !isChromium([]), "native")
    }),
    ("menu shortcut text", {
        try check(shortcutText("N", 0) == "⌘N" && shortcutText("N", 1) == "⇧⌘N" && shortcutText("F", 8 | 4) == "⌃F"
                  && shortcutText("S", 2 | 1) == "⌥⇧⌘S" && shortcutText("F", 24) == "fnF", "modifiers")
    }),
]
