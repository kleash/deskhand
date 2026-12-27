// Mouse events delivered to one on-screen window. Never bring a window forward or use the shared input stream.
import AppKit

let mouseBackground = Param("background", .flag, "with --app: send only to its main window without moving the real pointer. Verify with see or shot --app; some apps ignore background input")

struct BackgroundWindow {
    let pid: pid_t, id: CGWindowID, bounds: CGRect
    private let isPhoneMirror: Bool

    init?(_ a: Args) throws {
        guard a.flag("background") else { return nil }
        let name = try a.str("app")
        let target = try app(name)
        pid = target.processIdentifier
        isPhoneMirror = target.bundleIdentifier == "com.apple.ScreenContinuity"
        guard pid > 0, let w = frontWindow(pid) else {
            throw Fail("background: no on-screen main window for \(name). Leave the window open on this Space")
        }
        id = w.id
        bounds = w.bounds
    }

    func checkElement(_ e: AXUIElement) throws {
        var owner: pid_t = 0
        let window = element(e, kAXWindowAttribute) ?? e
        guard AXUIElementGetPid(window, &owner) == .success, owner == pid, frame(window)?.integral == bounds.integral else {
            throw Fail("background: element is outside the targeted main window")
        }
    }

    func post(_ type: CGEventType, at p: CGPoint, clicks: Int64 = 1, flags: CGEventFlags = [], wheel: CGEvent? = nil) throws {
        try event(type, at: p, clicks: clicks, flags: flags, wheel: wheel).postToPid(pid)
        usleep(15_000)
    }

    func event(_ type: CGEventType, at p: CGPoint, clicks: Int64 = 1, flags: CGEventFlags = [], wheel: CGEvent? = nil) throws -> CGEvent {
        // On macOS 27.2 the inactive phone surface drops a counted mouse-down.
        // Send each tap or swipe as an uncounted pair. clickAt still repeats multi-taps.
        let count = isPhoneMirror && (type == .leftMouseDown || type == .leftMouseUp) ? 0 : Int(clicks)
        guard let height = NSScreen.screens.first?.frame.height,
              let kind = NSEvent.EventType(rawValue: UInt(type.rawValue)),
              let event = NSEvent.mouseEvent(with: wheel == nil ? kind : .mouseMoved, location: try windowLocation(p, in: bounds, mainHeight: height),
                  modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(id), context: nil,
                  eventNumber: 0, clickCount: count, pressure: type == .leftMouseUp || type == .rightMouseUp ? 0 : 1)?.cgEvent
        else { throw Fail("background: could not create a window event") }
        // AppKit's mouse event carries the destination window and local point. A bare CG scroll event loses both.
        if let wheel {
            event.type = .scrollWheel
            for field: CGEventField in [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                        .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2,
                                        .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2] {
                event.setDoubleValueField(field, value: wheel.getDoubleValueField(field))
            }
        }
        event.flags = flags
        return event
    }
}

// For a foreign window number AppKit flips Y against the main screen when bridging to CGEvent.
// The receiving window needs the resulting top-left point relative to its own origin.
func windowLocation(_ p: CGPoint, in bounds: CGRect, mainHeight: CGFloat) throws -> CGPoint {
    guard bounds.contains(p) else { throw Fail("background: point outside target window \(rect(bounds))") }
    return CGPoint(x: p.x - bounds.minX, y: mainHeight - (p.y - bounds.minY))
}

// Apply this before a batch begins, so a later foreground-only step rejects the entire batch.
func backgroundArgs(_ c: Command, _ args: Args, required: Bool) throws -> Args {
    var a = args
    if required {
        if c.params.contains(where: { $0.name == "background" }) {
            a.values["background"] = ["true"]
        } else {
            switch c.name {
            case "set-value": break
            case "action" where a.opt("action") != kAXRaiseAction: break
            case "clipboard" where a.opt("action") != "get", "permissions" where a.flag("request"):
                throw Fail("\(c.name): unavailable in background mode")
            default:
                if acting(c, a) { throw Fail("\(c.name): unavailable in background mode") }
            }
        }
    }
    guard a.flag("background") else { return a }
    guard let app = a.opt("app"), !app.isEmpty else { throw Fail("\(c.name) needs --app APP in background mode") }
    switch c.name {
    case "click", "move", "scroll":
        let selectors = ["on", "query", "text"].filter(a.has)
        let point = a.has("x") && a.has("y")
        guard a.has("x") == a.has("y"), selectors.count + (point ? 1 : 0) <= 1,
              point || !selectors.isEmpty || c.name == "scroll" else {
            throw Fail("\(c.name): give one target (X Y or an element)")
        }
    case "drag":
        let points = ["x1", "y1", "x2", "y2"].filter(a.has)
        let elements = ["from", "to"].filter(a.has)
        guard points.count == 4 && elements.isEmpty || points.isEmpty && elements.count == 2 else {
            throw Fail("drag: give X1 Y1 X2 Y2 or --from and --to")
        }
    default: break
    }
    return a
}

let backgroundTests: [(String, () throws -> Void)] = [
    ("window coordinates on a secondary display", {
        let b = CGRect(x: -1200, y: -200, width: 800, height: 600)
        try check(try windowLocation(CGPoint(x: -1170, y: -150), in: b, mainHeight: 1080) == CGPoint(x: 30, y: 1030), "window-local point")
        for p in [CGPoint(x: -1201, y: 0), CGPoint(x: -400, y: 0), CGPoint(x: -800, y: 400)] {
            try check((try? windowLocation(p, in: b, mainHeight: 1080)) == nil, "outside window")
        }
    }),
    ("explicit background mouse targets", {
        for (name, args) in [("click", ["10", "20", "double"]), ("move", ["10", "20"]), ("scroll", ["-3"]), ("drag", ["1", "2", "3", "4"])] {
            let c = commands.first { $0.name == name }!
            try check((try? parse(c, args + ["--background"])) == nil, "no untargeted \(name)")
            try check(try parse(c, args + ["--app", "Example", "--background"]).flag("background"), "targeted \(name)")
            try check(try !parse(c, args).flag("background"), "foreground \(name) unchanged")
        }
        let click = commands.first { $0.name == "click" }!
        for bad in [["1"], ["--on", "w0", "--query", "X"], ["1", "2", "--text", "X"]] {
            try check((try? parse(click, ["--app", "Example", "--background"] + bad)) == nil, "ambiguous \(bad)")
        }
        try check((try? mcpArgs(click, ["background": "true"])) == nil, "no silent downgrade of malformed MCP flag")
    }),
    ("background session applies to CLI, MCP and batches", {
        backgroundOnly = true
        defer { backgroundOnly = false; mcpMode = false }
        func args(_ words: [String]) throws -> Args {
            try parse(commands.first { $0.name == words[0] }!, Array(words.dropFirst()))
        }
        for words in [["press", "App", "OK"], ["click", "--app", "App", "--text", "OK"], ["move", "--app", "App", "--on", "w0"],
                      ["scroll", "-3", "--app", "App"], ["drag", "--app", "App", "--from", "X", "--to", "Y"],
                      ["key", "--app", "App", "return"], ["type", "--app", "App", "hi"]] {
            try check(try args(words).flag("background"), "forced \(words)")
        }
        for words in [["click", "1", "2"], ["paste", "x"], ["menu", "App", "Edit>Copy"], ["window", "focus", "App"],
                      ["app", "activate", "App"], ["action", "App", "w0", "AXRaise"], ["dock", "click", "X"],
                      ["menubar", "click", "X"], ["clipboard", "clear"], ["permissions", "--request"]] {
            try check((try? args(words)) == nil, "blocked \(words)")
        }
        for words in [["see", "App"], ["window", "list", "App"], ["menu", "App", "--list"], ["set-value", "App", "w0", "X"]] {
            _ = try args(words)
        }
        let click = commands.first { $0.name == "click" }!
        let a = try validated(click, mcpArgs(click, ["app": "App", "query": "OK", "background": false]))
        try check(a.flag("background"), "MCP false cannot opt out")
        let result = mcpCall(["name": "batch", "arguments": ["steps": [["sleep", "0"], ["click", "1", "2"], ["unknown"]]]])
        let text = (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        try check(text.hasPrefix("step 2: click needs --app") && text.hasSuffix("nothing was run"), text)
    }),
]
