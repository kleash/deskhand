// Apps and windows: listing, launching, quitting, activating, hiding; window list, focus and placement through AX.
import AppKit
import ApplicationServices

/// An app bundle by path, bundle ID, running app or name in the usual Applications folders.
func appURL(_ name: String) throws -> URL {
    if name.contains("/") { return URL(fileURLWithPath: (name as NSString).expandingTildeInPath) }
    if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return u }
    if let r = try? app(name), let u = r.bundleURL { return u }
    let file = name.hasSuffix(".app") ? name : name + ".app"
    for dir in ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                NSHomeDirectory() + "/Applications"] where FileManager.default.fileExists(atPath: dir + "/" + file) {
        return URL(fileURLWithPath: dir + "/" + file)
    }
    throw Fail("launch: no app \(name) in /Applications, /System/Applications or ~/Applications; pass its bundle ID or path")
}

func waitFor(_ seconds: Double, _ done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if done() { return true }; usleep(100_000) }
    return done()
}

let appCommands: [Command] = [
    Command(name: "app", summary: "list running apps, or launch, quit, activate, hide or unhide APP",
            params: [Param("action", .choice(["list", "launch", "quit", "activate", "hide", "unhide"]), "what to do"),
                     Param("name", optional: true, "app name, bundle ID or PID; launch also takes an .app path"),
                     Param("wait", .flag, "launch: wait until the app is running and has a window"),
                     Param("timeout", .number, optional: true, named: true, "seconds to wait: launch --wait (default 15), quit (default 5)"),
                     Param("force", .flag, "quit: force-quit, losing unsaved changes")], ax: false) { a in
        let action = try a.str("action")
        if action == "list" {
            for r in NSWorkspace.shared.runningApplications where r.activationPolicy == .regular {
                out("\(r.localizedName ?? "?")  \(r.bundleIdentifier ?? "-")  pid \(r.processIdentifier)"
                    + (r.isActive ? "  active" : "") + (r.isHidden ? "  hidden" : ""))
            }
            return
        }
        guard let name = a.opt("name") else { throw Fail("app \(action): missing NAME") }
        switch action {
        case "launch":
            let url = try appURL(name)
            var launched: NSRunningApplication?, error: Error?
            let done = DispatchSemaphore(value: 0)
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { r, e in
                launched = r; error = e; done.signal()
            }
            done.wait()
            guard let r = launched else { throw Fail("launch \(url.path): \(error.map(message) ?? "failed")") }
            let pid = r.processIdentifier
            if a.flag("wait") {
                guard AXIsProcessTrusted() else { throw Fail(axMessage) }
                let el = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(el, 1)
                let (timeout, note) = waitLimit(try a.optNum("timeout") ?? 15)
                guard waitFor(timeout, { !windows(el).isEmpty }) else {
                    throw Fail("launch: \(name) is running (pid \(pid)) but has no window yet\(note)")
                }
            }
            out(String(pid))
        case "quit":
            let r = try app(name), pid = r.processIdentifier
            _ = a.flag("force") ? r.forceTerminate() : r.terminate()
            // kill(pid, 0): NSRunningApplication.isTerminated only updates on a running main run loop
            guard waitFor(try a.optNum("timeout") ?? 5, { kill(pid, 0) != 0 }) else {
                throw Fail("quit: \(name) is still running (an unsaved-changes dialog? answer it, or use --force)")
            }
        case "activate":
            guard try app(name).activate(options: [.activateAllWindows]) else { throw Fail("activate: \(name) refused") }
        case "hide": _ = try app(name).hide() // returns false even when it hides (no run loop here), so not checked
        default: _ = try app(name).unhide()
        }
    },
    Command(name: "window", summary: "list APP's windows, or focus, move, resize, minimize, restore, close or maximize one",
            params: [Param("action", .choice(["list", "focus", "move", "resize", "minimize", "restore", "close", "maximize"]), "what to do"),
                     Param("app", "app name, bundle ID or PID"),
                     Param("title", optional: true, named: true, "pick the first window whose title contains this"),
                     Param("index", .number, optional: true, named: true, "pick window w<index> (as in window list and element IDs; default 0, the front one)"),
                     Param("x", .number, optional: true, named: true, "move: new left edge, global points"),
                     Param("y", .number, optional: true, named: true, "move: new top edge, global points"),
                     Param("width", .number, optional: true, named: true, "resize: new width in points"),
                     Param("height", .number, optional: true, named: true, "resize: new height in points")]) { a in
        let name = try a.str("app"), action = try a.str("action")
        let ws = windows(try appElement(name))
        func line(_ i: Int) -> String {
            let w = ws[i]
            var s = "[w\(i)] \"\(str(w, kAXTitleAttribute) ?? "")\""
            if let f = frame(w) { s += " @\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))" }
            return s + (attr(w, kAXMinimizedAttribute) as? Bool == true ? " minimized" : "")
        }
        if action == "list" { for i in ws.indices { out(line(i)) }; return }

        let i: Int
        if let t = a.opt("title") {
            guard let j = ws.firstIndex(where: { str($0, kAXTitleAttribute)?.localizedCaseInsensitiveContains(t) == true }) else {
                throw Fail("window: no \(name) window titled like \"\(t)\" (window list \(name))")
            }
            i = j
        } else { i = Int(try a.optNum("index") ?? 0) }
        guard ws.indices.contains(i) else { throw Fail("window: \(name) has \(ws.count) window(s); no w\(i)") }
        let w = ws[i]
        func set(_ attribute: String, _ value: AnyObject) throws {
            let r = AXUIElementSetAttributeValue(w, attribute as CFString, value)
            guard r == .success else { throw Fail("window \(action): setting \(attribute) failed (\(r.rawValue))") }
        }
        func place(_ p: CGPoint?, _ s: CGSize?) throws {
            if var p { try set(kAXPositionAttribute, AXValueCreate(.cgPoint, &p)!) }
            if var s { try set(kAXSizeAttribute, AXValueCreate(.cgSize, &s)!) }
        }
        switch action {
        case "focus":
            let r = AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            guard r == .success else { throw Fail("window focus: AXRaise failed (\(r.rawValue))") }
            try app(name).activate(options: [])
        case "move":
            guard let x = try a.optNum("x"), let y = try a.optNum("y") else { throw Fail("window move: needs --x and --y") }
            try place(CGPoint(x: x, y: y), nil)
        case "resize":
            guard let wd = try a.optNum("width"), let h = try a.optNum("height") else { throw Fail("window resize: needs --width and --height") }
            try place(nil, CGSize(width: wd, height: h))
        case "minimize": try set(kAXMinimizedAttribute, kCFBooleanTrue)
        case "restore": try set(kAXMinimizedAttribute, kCFBooleanFalse)
        case "close":
            guard let b = attr(w, kAXCloseButtonAttribute), CFGetTypeID(b) == AXUIElementGetTypeID() else { throw Fail("window close: no close button") }
            try axPress(b as! AXUIElement)
            return
        default: // maximize
            let primary = NSScreen.screens.first?.frame.height ?? 0
            let center = frame(w).map { CGPoint(x: $0.midX, y: $0.midY) } ?? .zero
            let screens = NSScreen.screens.map { (topLeft($0.frame, primary), topLeft($0.visibleFrame, primary)) }
            guard let vf = (screens.first { $0.0.contains(center) } ?? screens.first)?.1 else { throw Fail("window maximize: no screen") }
            try place(vf.origin, vf.size)
        }
        usleep(100_000)
        out(line(i))
    },
]

/// NSScreen rect (bottom-left origin) to the top-left global points AX and CG use; primaryHeight is screens[0]'s height.
func topLeft(_ r: CGRect, _ primaryHeight: CGFloat) -> CGRect {
    CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
}

let appTests: [(String, () throws -> Void)] = [
    ("screen rect to top-left points", {
        try check(topLeft(CGRect(x: 0, y: 0, width: 1728, height: 1079), 1117) == CGRect(x: 0, y: 38, width: 1728, height: 1079), "menu bar inset")
        try check(topLeft(CGRect(x: 1728, y: 500, width: 1920, height: 1080), 1117) == CGRect(x: 1728, y: -463, width: 1920, height: 1080), "screen above")
    }),
]
