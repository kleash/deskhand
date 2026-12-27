// Foreground input uses the shared HID stream. Background input goes directly to the requested process.
import AppKit

/// Set only while key or type --background runs (run() clears it).
var keyPid: pid_t?
func post(_ e: CGEvent?) { if let keyPid { e?.postToPid(keyPid) } else { e?.post(tap: .cghidEventTap) }; usleep(15_000) }

func mouse(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton = .left, clicks: Int64 = 1, flags: CGEventFlags = [], background: BackgroundWindow?) throws {
    if let background { return try background.post(type, at: p, clicks: clicks, flags: flags) }
    let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button)
    e?.setIntegerValueField(.mouseEventClickState, value: clicks)
    if !flags.isEmpty { e?.flags = flags }
    post(e)
}

/// Background gestures carry modifiers on the events only. Holding a real modifier would also affect the user.
func clickAt(_ p: CGPoint, _ kind: String, _ mods: [Modifier] = [], background: BackgroundWindow? = nil) throws {
    let f = CGEventFlags(mods.map(\.flag))
    if background == nil { holdModifiers(mods, true) }
    defer { if background == nil { holdModifiers(mods, false) } }
    try mouse(.mouseMoved, p, flags: f, background: background)
    let right = kind == "right", button: CGMouseButton = right ? .right : .left
    for n in 1...(kind == "triple" ? 3 : kind == "double" ? 2 : 1) {
        try mouse(right ? .rightMouseDown : .leftMouseDown, p, button, clicks: Int64(n), flags: f, background: background)
        try mouse(right ? .rightMouseUp : .leftMouseUp, p, button, clicks: Int64(n), flags: f, background: background)
    }
}

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
    "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "equal": 24, "=": 24, "9": 25, "7": 26,
    "minus": 27, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "l": 37, "j": 38,
    "'": 39, "k": 40, ";": 41, "\\": 42, "comma": 43, ",": 43, "/": 44, "slash": 44, "n": 45, "m": 46, "period": 47, ".": 47,
    "tab": 48, "space": 49, "`": 50, "delete": 51, "backspace": 51, "esc": 53, "escape": 53, "capslock": 57,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
    "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
    "help": 114, "home": 115, "pageup": 116, "pgup": 116, "forwarddelete": 117, "end": 119, "pagedown": 121, "pgdown": 121,
    "left": 123, "right": 124, "down": 125, "up": 126, "enter": 76,
    "kp0": 82, "kp1": 83, "kp2": 84, "kp3": 85, "kp4": 86, "kp5": 87, "kp6": 88, "kp7": 89, "kp8": 91, "kp9": 92,
    "kpdecimal": 65, "kpmultiply": 67, "kpplus": 69, "kpclear": 71, "kpdivide": 75, "kpenter": 76, "kpminus": 78, "kpequal": 81,
]

typealias Modifier = (code: CGKeyCode, flag: CGEventFlags)
let modifierKeys: [String: Modifier] = [
    "cmd": (55, .maskCommand), "command": (55, .maskCommand), "shift": (56, .maskShift), "alt": (58, .maskAlternate),
    "opt": (58, .maskAlternate), "option": (58, .maskAlternate), "ctrl": (59, .maskControl), "control": (59, .maskControl),
    "fn": (63, .maskSecondaryFn),
]

func parseModifiers(_ names: [String]) throws -> [Modifier] {
    try names.map { m in
        guard let k = modifierKeys[m.lowercased()] else { throw Fail("unknown modifier \(m) (cmd, shift, alt, ctrl, fn)") }
        return k
    }
}

/// combo: e.g. cmd+shift+period, return, f5
func parseCombo(_ combo: String) throws -> (key: CGKeyCode, mods: [Modifier]) {
    var parts = combo.lowercased().split(separator: "+").map(String.init)
    guard let key = parts.popLast() else { throw Fail("key: empty combo") }
    let mods = try parseModifiers(parts)
    guard let code = keyCodes[key] else { throw Fail("key: unknown key \(key)") }
    return (code, mods)
}

// Modifiers go down and up as real key events (apps that read the live modifier state need them). No .maskNonCoalesced:
// with it, a modifier key-up leaves the HID state stuck on that modifier.
let hidKeySource = CGEventSource(stateID: .hidSystemState)
let backgroundKeySource = CGEventSource(stateID: .privateState)
var keySource: CGEventSource? { keyPid == nil ? hidKeySource : backgroundKeySource }
func postKey(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags) {
    let e = CGEvent(keyboardEventSource: keySource, virtualKey: code, keyDown: down)
    e?.flags = flags
    post(e)
}

/// Presses (down) or releases the modifier keys themselves, as a person does around a shortcut.
func holdModifiers(_ mods: [Modifier], _ down: Bool) {
    var flags = down ? CGEventFlags() : CGEventFlags(mods.map(\.flag))
    for m in down ? mods : mods.reversed() {
        if down { flags.insert(m.flag) } else { flags.remove(m.flag) }
        postKey(m.code, down, flags)
    }
}

func pressCombo(_ combo: String) throws { pressKey(try parseCombo(combo)) }
func pressKey(_ k: (key: CGKeyCode, mods: [Modifier])) {
    let (code, mods) = k
    let flags = CGEventFlags(mods.map(\.flag))
    holdModifiers(mods, true)
    postKey(code, true, flags)
    postKey(code, false, flags)
    holdModifiers(mods, false)
}

/// Splits text into Unicode-event chunks (at most 20 UTF-16 units, never splitting a character); a newline becomes
/// "\n" and a tab "\t" on their own, so they can be sent as the Return and Tab keys.
func typingChunks(_ s: String) -> [String] {
    var out: [String] = [], cur = ""
    for ch in s {
        if ch.isNewline || ch == "\t" {
            if !cur.isEmpty { out.append(cur); cur = "" }
            out.append(ch == "\t" ? "\t" : "\n")
        } else {
            if cur.utf16.count + String(ch).utf16.count > 20 { out.append(cur); cur = "" }
            cur.append(ch)
        }
    }
    if !cur.isEmpty { out.append(cur) }
    return out
}

func typeText(_ s: String) {
    for chunk in typingChunks(s) {
        if chunk == "\n" || chunk == "\t" {
            let code = keyCodes[chunk == "\n" ? "return" : "tab"]!
            postKey(code, true, []); postKey(code, false, [])
            continue
        }
        let u = Array(chunk.utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: keySource, virtualKey: 0, keyDown: down)
            e?.flags = []
            e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
            post(e)
        }
    }
}

/// With --app, makes that app frontmost before keystrokes (they go to whatever app is in front), or refuses.
func frontmost(_ name: String?) throws {
    guard let name else { return }
    let target = try app(name), pid = target.processIdentifier
    // A fresh AX read: NSWorkspace.frontmostApplication goes stale without a run loop.
    func front() -> pid_t? {
        guard let e = element(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute) else { return nil }
        var p: pid_t = 0
        return AXUIElementGetPid(e, &p) == .success ? p : nil
    }
    // No focused app (an active app with no window open): ask the target itself.
    func inFront() -> Bool { let f = front(); return f == pid || f == nil && attr(axApp(pid, timeout: 1), kAXFrontmostAttribute) as? Bool == true }
    if inFront() { return }
    target.activate(options: [])
    AXUIElementSetAttributeValue(axApp(pid, timeout: 3), kAXFrontmostAttribute as CFString, kCFBooleanTrue) // works where activate is refused
    guard waitFor(1, inFront) else {
        throw Fail("not typing: \(front().flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "no app") is frontmost, not \(name)")
    }
}
let frontParam = Param("app", optional: true, named: true, "app name, bundle ID or PID to bring in front first; refuses when it won't come")
let backgroundParam = Param("background", .flag, "with --app: send the keys to that app only, leaving the front app alone")
/// --app brings the app in front; --app with --background aims this command's keys at its process instead.
func keyTarget(_ a: Args) throws {
    guard a.flag("background") else { return try frontmost(a.opt("app")) }
    guard let name = a.opt("app") else { throw Fail("--background needs --app APP: nothing was sent") }
    keyPid = try app(name).processIdentifier
}

func dragAt(_ p: CGPoint, _ q: CGPoint, _ mods: [Modifier], background bg: BackgroundWindow?) throws {
    let flags = CGEventFlags(mods.map(\.flag))
    if let bg, !bg.bounds.contains(q) { throw Fail("background: drag must end inside the same window") }
    if bg == nil { holdModifiers(mods, true) }
    defer { if bg == nil { holdModifiers(mods, false) } }
    try mouse(.mouseMoved, p, background: bg)
    try mouse(.leftMouseDown, p, flags: flags, background: bg)
    var last = p
    do {
        for i in 1...20 {
            let t = Double(i) / 20
            let next = CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)
            try mouse(.leftMouseDragged, next, flags: flags, background: bg)
            last = next
            usleep(20_000)
        }
    } catch {
        try? mouse(.leftMouseUp, last, flags: flags, background: bg)
        throw error
    }
    usleep(300_000)
    try mouse(.leftMouseUp, q, flags: flags, background: bg)
}

let inputCommands: [Command] = [
    Command(name: "key", summary: "press key combos in turn: cmd+n, cmd+shift+period, return, esc, tab, down, f5",
            params: [Param("combo", .rest, "one or more combos: modifiers (cmd, shift, alt, ctrl, fn) and a key joined by +, e.g. cmd+shift+z, return, pgdown, f12, kp5"),
                     frontParam, backgroundParam]) { a in
        guard !a.list("combo").isEmpty else { throw Fail("key: missing combo") }
        let keys = try a.list("combo").map(parseCombo) // all parsed before any is pressed
        try keyTarget(a)
        keys.forEach(pressKey)
    },
    Command(name: "type", summary: "type TEXT as Unicode (any keyboard layout); newline and tab are sent as Return and Tab",
            params: [Param("text", .rest, "the text"), frontParam, backgroundParam]) { a in
        try keyTarget(a)
        typeText(a.list("text").joined(separator: " "))
    },
    Command(name: "paste", summary: "paste TEXT through the clipboard (fast for long text), then restore the clipboard",
            params: [Param("text", .rest, "the text"), frontParam]) { a in // no --background: apps ignore a background cmd+v
        try frontmost(a.opt("app"))
        let pb = NSPasteboard.general
        let saved = (pb.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        pb.clearContents()
        let temp = NSPasteboardItem()
        temp.setString(a.list("text").joined(separator: " "), forType: .string)
        temp.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) // clipboard managers skip it
        pb.writeObjects([temp])
        try pressCombo("cmd+v")
        usleep(300_000) // the app reads the pasteboard asynchronously after cmd+v
        pb.clearContents()
        // A password manager's concealed or transient copy is not put back: that would defeat its auto-clear.
        let secret = saved.contains { $0.types.contains { ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"].contains($0.rawValue) } }
        if !saved.isEmpty, !secret { pb.writeObjects(saved) }
    },
    Command(name: "clipboard", summary: "get, set or clear the clipboard's text",
            params: [Param("action", .choice(["get", "set", "clear"]), "get prints the text; set TEXT replaces it; clear empties it"),
                     Param("text", .rest, optional: true, "the text for set")], ax: false) { a in
        let pb = NSPasteboard.general
        switch try a.str("action") {
        case "get": out(pb.string(forType: .string) ?? "")
        case "set":
            guard a.has("text") else { throw Fail("clipboard set: missing TEXT") }
            pb.clearContents(); pb.setString(a.list("text").joined(separator: " "), forType: .string)
        default: pb.clearContents()
        }
    },
    Command(name: "move", summary: "move the pointer to screen point X Y, or to an element's center (hover)",
            params: [Param("x", .number, optional: true, "screen x in points"), Param("y", .number, optional: true, "screen y in points")] + elementPointParams) { a in
        let bg = try BackgroundWindow(a)
        try mouse(.mouseMoved, pointArg(a, "move", bg), background: bg)
    },
    Command(name: "scroll", summary: "scroll by DY lines (negative = down) and --dx columns (negative = right), optionally at X Y or over an element",
            params: [Param("dy", .number, "lines; negative scrolls down"), Param("x", .number, optional: true, "screen x"),
                     Param("y", .number, optional: true, "screen y"),
                     Param("dx", .number, optional: true, named: true, "horizontal lines; negative scrolls right")] + elementPointParams) { a in
        let bg = try BackgroundWindow(a)
        if bg == nil, a.has("app") || (a.has("x") && a.has("y")) {
            try mouse(.mouseMoved, pointArg(a, "scroll", nil), background: nil)
        }
        guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: Int32(try a.num("dy")),
                                  wheel2: Int32(try a.optNum("dx") ?? 0), wheel3: 0) else { throw Fail("could not create a scroll event") }
        if let bg {
            try bg.post(.scrollWheel, at: pointArg(a, "scroll", bg), clicks: 0, wheel: wheel)
        } else { post(wheel) }
    },
    Command(name: "drag", summary: "press at X1 Y1, move, release at X2 Y2 (or --app APP --from ELEMENT --to ELEMENT), optionally holding --modifiers",
            params: [Param("x1", .number, optional: true, "from x"), Param("y1", .number, optional: true, "from y"),
                     Param("x2", .number, optional: true, "to x"), Param("y2", .number, optional: true, "to y"),
                     Param("app", optional: true, named: true, "app name, bundle ID or PID for element drags or background coordinates"),
                     Param("from", optional: true, named: true, "element ID or query text to press on (with --app)"),
                     Param("to", optional: true, named: true, "element ID or query text to release on (with --app)"), mouseBackground,
                     Param("modifiers", optional: true, named: true, "keys held during the drag, comma-separated: cmd,shift,alt,ctrl")]) { a in
        let bg = try BackgroundWindow(a)
        let p, q: CGPoint
        if let name = a.opt("app"), bg == nil || a.has("from") || a.has("to") {
            guard let f = a.opt("from"), let t = a.opt("to") else { throw Fail("drag: --app needs --from and --to") }
            p = try centerPoint(specElement(name, f), bg); q = try centerPoint(specElement(name, t), bg)
        } else { p = CGPoint(x: try a.num("x1"), y: try a.num("y1")); q = CGPoint(x: try a.num("x2"), y: try a.num("y2")) }
        let mods = try parseModifiers(a.opt("modifiers")?.split(separator: ",").map(String.init) ?? [])
        try dragAt(p, q, mods, background: bg)
    },
]

let inputTests: [(String, () throws -> Void)] = [
    ("unknown key rejected", { try check((try? pressCombo("cmd+nosuchkey")) == nil, "unknown key") }),
    ("key aliases", {
        for (a, b) in [("backspace", "delete"), ("pgup", "pageup"), ("pgdown", "pagedown"), ("=", "equal"), ("-", "minus")] {
            try check(keyCodes[a] != nil && keyCodes[a] == keyCodes[b], "\(a) = \(b)")
        }
        for n in 1...20 { try check(keyCodes["f\(n)"] != nil, "f\(n)") }
    }),
    ("combo parsing", {
        let (k, m) = try parseCombo("Cmd+Shift+=")
        try check(k == 24 && m.map(\.code) == [55, 56], "cmd+shift+=")
        try check(try parseCombo("cmd+-").key == 27, "cmd+-")
        try check((try? parseCombo("hyper+a")) == nil, "unknown modifier")
    }),
    ("--background needs --app", {
        for name in ["key", "type"] {
            let c = commands.first { $0.name == name }!, a = try parse(c, ["--app", "TextEdit", "--background", "a"])
            try check(a.flag("background") && a.opt("app") == "TextEdit", "\(name) --background \(a.values)")
        }
        try check((try? keyTarget(Args(values: ["background": ["true"]]))) == nil && keyPid == nil, "refused before any key")
        try? run(Command(name: "t", summary: "", params: [], ax: false) { _ in keyPid = 1; throw Fail("x") }, Args(values: [:]))
        try check(keyPid == nil, "run() clears keyPid even on a throw")
    }),
    ("click modifiers and triple", {
        let c = commands.first { $0.name == "click" }!, a = try parse(c, ["5", "6", "triple", "--modifiers", "cmd,shift"])
        try check(a.opt("kind") == "triple" && a.opt("modifiers") == "cmd,shift", "click \(a.values)")
        try check((try? parse(c, ["5", "6", "quad"])) == nil, "kind validated")
    }),
    ("typing chunks", {
        try check(typingChunks("a\tb\r\nc\n") == ["a", "\t", "b", "\n", "c", "\n"], "\(typingChunks("a\tb\r\nc\n"))")
        try check(typingChunks(String(repeating: "x", count: 25)).map(\.count) == [20, 5], "20-unit chunks")
        try check(typingChunks(String(repeating: "x", count: 19) + "😀").map(\.count) == [19, 1], "no split surrogate pair")
    }),
]
