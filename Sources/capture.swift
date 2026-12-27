// Capture: screenshots scaled to points (an image pixel is a point), taken by Deskhand.app so that only the app needs
// Screen Recording. `deskhand shot` runs `open -W -n -g Deskhand.app --args --capture OUT ...`; the app process
// lands in captureHelperMain.
import AppKit
import Vision

/// The Deskhand.app this binary lives in (Contents/MacOS/deskhand), however it was invoked (PATH, symlink, wrapper).
func appBundle() throws -> URL {
    let exe = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath()
    let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard app.pathExtension == "app" else { throw Fail("deskhand must run from inside Deskhand.app (found \(exe.path)); build with build.sh") }
    return app
}

/// NSScreen frames have a bottom-left origin at the menu-bar display's bottom edge; deskhand uses top-left points.
func topLeft(_ r: CGRect, mainHeight: CGFloat) -> CGRect {
    CGRect(x: r.minX, y: mainHeight - r.maxY, width: r.width, height: r.height)
}
func topLeft(_ r: CGRect) -> CGRect { topLeft(r, mainHeight: NSScreen.screens.first?.frame.height ?? 0) }

let screenRecordingMessage = "no Screen Recording permission for Deskhand.app (System Settings > Privacy & Security > Screen Recording: turn on Deskhand, or add %@ with +)"

/// Runs Deskhand.app as the helper with `--capture ARGS`. Returns its exit code and message. `open -W` neither
/// passes the exit code through nor reliably waits for a fast exit, so the helper reports on stderr: "CODE message".
func runHelper(_ args: [String]) throws -> (code: Int32, message: String) {
    let bundle = try appBundle().path
    let err = FileManager.default.temporaryDirectory.appendingPathComponent("deskhand-\(UUID().uuidString).err")
    defer { try? FileManager.default.removeItem(at: err) }
    FileManager.default.createFile(atPath: err.path, contents: nil)
    let p = Process(), openErr = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-W", "-n", "-g", "--stderr", err.path, bundle, "--args", "--capture"] + args
    p.standardError = openErr
    try p.run(); p.waitUntilExit()
    let said = (try? String(contentsOf: err, encoding: .utf8)) ?? ""
    guard let last = said.split(separator: "\n").last, let sp = last.firstIndex(of: " "), let code = Int32(last[..<sp]) else {
        let why = String(data: openErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        throw Fail("Deskhand.app did not report back (\(bundle)): \(said)\(why)".trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return (code, String(last[last.index(after: sp)...]))
}

/// The on-screen, normal-layer window of `pid` that is its AX main window (apps like Finder own other small windows),
/// else its largest: its CGWindowID and global top-left bounds.
func frontWindow(_ pid: pid_t) -> (id: CGWindowID, bounds: CGRect)? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let mine = list.compactMap { w -> (id: CGWindowID, bounds: CGRect)? in
        guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
              let id = w[kCGWindowNumber as String] as? CGWindowID, let b = w[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b), r.width > 1, r.height > 1 else { return nil }
        return (id, r)
    }
    let root = AXUIElementCreateApplication(pid)
    let mainWindow = attr(root, kAXMainWindowAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    let main = (mainWindow ?? windows(root).first).flatMap(frame)
    // A main window that isn't on screen (Stage Manager strip, another Space) must not fall back to some thumbnail.
    if let main { return mine.first { $0.bounds.integral == main.integral } }
    return mine.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
}

/// Takes a screenshot into `path` through the helper app: the main display, display N (index into `deskhand displays`),
/// the front window of process `windowOf`, or a global region. Returns the global rect (points) the image covers, so
/// that image pixel (x, y) is screen point (rect.minX + x, rect.minY + y). `full` keeps the display's pixels (no scaling).
func capture(to path: String, display: Int? = nil, windowOf: pid_t? = nil, region: CGRect? = nil, full: Bool = false) throws -> CGRect {
    let path = URL(fileURLWithPath: path).standardizedFileURL.path
    let rect: CGRect, flags: [String]
    if let pid = windowOf {
        guard let w = frontWindow(pid) else { throw Fail("no on-screen window for \(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)") (minimised, hidden, off-stage in Stage Manager or on another Space? app activate it first)") }
        (rect, flags) = (w.bounds, ["-o", "-l", String(w.id)])
    } else if let r = region {
        guard r.width >= 1, r.height >= 1 else { throw Fail("region must be at least 1x1") }
        rect = r.integral
        flags = ["-R", [rect.minX, rect.minY, rect.width, rect.height].map { String(Int($0)) }.joined(separator: ",")]
    } else {
        let n = display ?? 0, screens = NSScreen.screens
        guard screens.indices.contains(n) else { throw Fail("no display \(n): there are \(screens.count) (deskhand displays)") }
        let id = screens[n].deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
        // screencapture -D counts the active display list from 1 (the main display first), not NSScreen's order.
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        guard let i = ids.prefix(Int(count)).firstIndex(of: id) else { throw Fail("display \(n) is not active") }
        (rect, flags) = (topLeft(screens[n].frame), ["-D", String(i + 1)])
    }
    try? FileManager.default.removeItem(atPath: path)
    let r = try runHelper([path, full ? "0" : String(Int(rect.width.rounded()))] + flags)
    switch r.code {
    case 0: return rect
    case 3: throw Fail(String(format: screenRecordingMessage, try appBundle().path))
    default: throw Fail("shot: \(r.message)")
    }
}

/// Runs inside Deskhand.app. argv: OUT WIDTH (0: unscaled) SCREENCAPTURE-FLAGS..., or --check [--request]. Reports "CODE message" on
/// stderr (see runHelper) and exits with CODE: 0 ok, 2 bad args, 3 no Screen Recording, 4 capture failed.
func captureHelperMain(_ args: [String]) -> Never {
    func done(_ code: Int32, _ msg: String = "ok") -> Never {
        FileHandle.standardError.write("\(code) \(msg)\n".data(using: .utf8)!)
        exit(code)
    }
    if args.first == "--check" {
        if args.contains("--request") { CGRequestScreenCaptureAccess() }
        done(CGPreflightScreenCaptureAccess() ? 0 : 3, "screen recording")
    }
    guard args.count >= 2, let width = Int(args[1]), width >= 0 else { done(2, "usage: --capture OUT WIDTH FLAGS...") }
    if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess(); done(3, "no Screen Recording") }
    let out = args[0], tmp = out + ".full.png"
    func run(_ tool: String, _ a: [String]) -> String {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = a
        p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return "\(tool): \(error)" }
        let said = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        return p.terminationStatus == 0 ? "" : said.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var why = run("/usr/sbin/screencapture", ["-x", "-t", "png"] + args.dropFirst(2) + [tmp])
    if why.isEmpty, FileManager.default.fileExists(atPath: tmp), width == 0 {
        do { try FileManager.default.moveItem(atPath: tmp, toPath: out) } catch { why = "\(error)" }
    } else if why.isEmpty, FileManager.default.fileExists(atPath: tmp) {
        why = run("/usr/bin/sips", ["--resampleWidth", String(width), tmp, "--out", out])
    } else if why.isEmpty { why = "screencapture wrote no image (\(args.dropFirst(2).joined(separator: " ")))" }
    try? FileManager.default.removeItem(atPath: tmp)
    if why.isEmpty, FileManager.default.fileExists(atPath: out) { done(0) }
    done(4, why.replacingOccurrences(of: "\n", with: " "))
}

let boxColors: [NSColor] = [.systemRed, .systemBlue, .systemGreen, .systemOrange, .systemPurple, .systemPink]

/// Draws each box (global points) with its label onto the PNG at `path`, whose top-left is global point `origin`.
func annotate(_ path: String, origin: CGPoint, boxes: [(label: String, rect: CGRect)]) throws {
    guard let data = FileManager.default.contents(atPath: path), let img = NSBitmapImageRep(data: data)?.cgImage,
          let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: img.width, pixelsHigh: img.height, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0),
          let g = NSGraphicsContext(bitmapImageRep: rep) else { throw Fail("annotate: cannot read PNG \(path)") }
    let ctx = g.cgContext, h = CGFloat(img.height)
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: CGFloat(img.width), height: h))
    ctx.translateBy(x: 0, y: h); ctx.scaleBy(x: 1, y: -1)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    let font = NSFont.boldSystemFont(ofSize: 10)
    for (i, b) in boxes.enumerated() {
        let color = boxColors[i % boxColors.count], r = b.rect.offsetBy(dx: -origin.x, dy: -origin.y)
        color.setStroke()
        let edge = NSBezierPath(rect: r.insetBy(dx: 1, dy: 1))
        edge.lineWidth = 2
        edge.stroke()
        let text = NSAttributedString(string: b.label, attributes: [.font: font, .foregroundColor: NSColor.white])
        let size = text.size(), th = size.height + 2
        let tag = CGRect(x: r.minX, y: r.minY >= th ? r.minY - th : r.minY, width: size.width + 6, height: th) // above the box when it fits
        color.setFill()
        tag.fill()
        text.draw(at: CGPoint(x: tag.minX + 3, y: tag.minY + 1))
    }
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { throw Fail("annotate: cannot encode PNG") }
    try png.write(to: URL(fileURLWithPath: path))
}

/// The app that macOS asks about for Accessibility: the nearest ancestor process that is an app (Terminal, iTerm, Code...).
func hostApp() -> NSRunningApplication? {
    var pid = getppid()
    while pid > 1 {
        if let a = NSRunningApplication(processIdentifier: pid), a.bundleURL?.pathExtension == "app" { return a }
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        pid = info.kp_eproc.e_ppid
    }
    return nil
}

func screenLocked() -> Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true }

func int(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))" }

/// shot's and ocr's target options: one of a display, an app's front window or a region.
let targetParams = [Param("display", .number, optional: true, named: true, "display index from deskhand displays"),
                    Param("app", optional: true, named: true, "app name, bundle ID or PID: its front window"),
                    Param("region", optional: true, named: true, "global rect X,Y,W,H in points")]
func captureTarget(_ a: Args, _ cmd: String) throws -> (display: Int?, windowOf: pid_t?, region: CGRect?) {
    guard [a.has("display"), a.has("app"), a.has("region")].filter({ $0 }).count <= 1 else { throw Fail("\(cmd): give one of --display, --app, --region") }
    var region: CGRect?
    if let s = a.opt("region") {
        let v = s.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard v.count == 4 else { throw Fail("\(cmd) --region: X,Y,W,H expected, got \"\(s)\"") }
        region = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
    }
    return (try a.optNum("display").map { Int($0) }, try a.opt("app").map { try app($0).processIdentifier }, region)
}

/// Vision's normalized, bottom-left box to global top-left points, for an image that covers `rect`.
func ocrRect(_ b: CGRect, in rect: CGRect) -> CGRect {
    CGRect(x: rect.minX + b.minX * rect.width, y: rect.minY + (1 - b.maxY) * rect.height, width: b.width * rect.width, height: b.height * rect.height)
}

/// Lines of text on the target (--display, --app or --region) with their screen rects, top to bottom; query filters them.
func ocrLines(_ a: Args, _ cmd: String, query: String?) throws -> [(text: String, rect: CGRect)] {
    let t = try captureTarget(a, cmd), path = NSTemporaryDirectory() + "deskhand-ocr-\(getpid()).png"
    defer { try? FileManager.default.removeItem(atPath: path) }
    // Full resolution: small UI text is misread on the points-scaled image.
    let covers = try capture(to: path, display: t.display, windowOf: t.windowOf, region: t.region, full: true)
    return try recognizeLines(VNImageRequestHandler(url: URL(fileURLWithPath: path)), in: covers, query: query)
}

func recognizeLines(_ handler: VNImageRequestHandler, in covers: CGRect, query: String? = nil) throws -> [(text: String, rect: CGRect)] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    try handler.perform([request])
    let q = query.flatMap { $0.isEmpty ? nil : $0 } // "" means every line (Foundation's contains("") is false)
    return (request.results ?? []).compactMap { o -> (text: String, rect: CGRect)? in
        guard let c = o.topCandidates(1).first, c.confidence >= 0.3, q.map({ c.string.localizedCaseInsensitiveContains($0) }) ?? true else { return nil }
        return (c.string, ocrRect(o.boundingBox, in: covers))
    }.sorted { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }
}

let captureCommands: [Command] = [
    Command(name: "shot", summary: "screenshot of a display (default the main one), an app's front window or a region, scaled to points",
            params: [Param("path", "PNG to write")] + targetParams, ax: false) { a in
        let t = try captureTarget(a, "shot"), path = URL(fileURLWithPath: try a.str("path")).standardizedFileURL.path
        let rect = try capture(to: path, display: t.display, windowOf: t.windowOf, region: t.region)
        outImage(path)
        out("covers \(int(rect)) (image pixel + origin = screen point)")
    },
    Command(name: "ocr", summary: "text on screen read by Vision (for windows with no elements): \"text\" @x,y wxh in screen points, top to bottom",
            params: [Param("query", optional: true, "only lines containing this, case-insensitive")] + targetParams, ax: false) { a in
        let lines = try ocrLines(a, "ocr", query: a.opt("query"))
        for l in lines.prefix(150) { out("\"\(l.text)\" " + rect(l.rect)) }
        if lines.count > 150 { out("… \(lines.count - 150) more: narrow with QUERY or --region") }
        if lines.isEmpty { out("no text found") }
    },
    Command(name: "displays", summary: "displays: index, ID, frame and visible frame (global top-left points), scale",
            params: [], ax: false) { _ in
        for (i, s) in NSScreen.screens.enumerated() {
            let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
            out("\(i) id=\(id)\(i == 0 ? " main" : "") frame=\(int(topLeft(s.frame))) visible=\(int(topLeft(s.visibleFrame))) scale=\(s.backingScaleFactor)")
        }
    },
    Command(name: "permissions", summary: "check Accessibility (this process) and Screen Recording (Deskhand.app); --request asks for both",
            params: [Param("request", .flag, "show the system prompts")], ax: false) { a in
        let request = a.flag("request")
        let ax = request ? AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
                         : AXIsProcessTrusted()
        let host = hostApp().map { "\($0.localizedName ?? "?") (\($0.bundleURL?.path ?? "?"))" } ?? "the app that runs deskhand"
        out("accessibility: \(ax ? "granted" : "missing") for \(host)")
        let sr = try runHelper(["--check"] + (request ? ["--request"] : []))
        out("screen recording: \(sr.code == 0 ? "granted" : "missing") for Deskhand.app (\(try appBundle().path))")
        out("screen: " + (screenLocked() ? "locked (deskhand can't act on or unlock a locked screen; someone must unlock it)" : "unlocked"))
        if !ax { out("to grant: System Settings > Privacy & Security > Accessibility (on macOS 27 maybe \"Device Control and Data Access\"): turn on \(host), then restart it") }
        if sr.code != 0 { out("to grant: System Settings > Privacy & Security > Screen Recording: turn on Deskhand") }
    },
]

let captureTests: [(String, () throws -> Void)] = [
    ("NSScreen bottom-left to top-left", {
        try check(topLeft(CGRect(x: 0, y: 0, width: 1728, height: 1117), mainHeight: 1117) == CGRect(x: 0, y: 0, width: 1728, height: 1117), "main")
        // a 1080-high display above the main one: its top is 1080 points above the main display's top
        try check(topLeft(CGRect(x: 100, y: 1117, width: 1920, height: 1080), mainHeight: 1117) == CGRect(x: 100, y: -1080, width: 1920, height: 1080), "above")
    }),
    ("OCR box to screen points", {
        try check(ocrRect(CGRect(x: 0, y: 0, width: 1, height: 0.5), in: CGRect(x: 100, y: 200, width: 400, height: 300)) == CGRect(x: 100, y: 350, width: 400, height: 150), "bottom half")
    }),
    ("annotate draws box edges", {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deskhand-selftest-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("blank.png").path
        let blank = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 60, pixelsHigh: 60, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for x in 0..<60 { for y in 0..<60 { blank.setColor(NSColor(deviceRed: 1, green: 1, blue: 1, alpha: 1), atX: x, y: y) } }
        try blank.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
        // origin (100, 200): the box at global (120, 230) lands at image (20, 30)
        try annotate(path, origin: CGPoint(x: 100, y: 200), boxes: [("A", CGRect(x: 120, y: 230, width: 20, height: 20))])
        let out = NSBitmapImageRep(data: FileManager.default.contents(atPath: path)!)!
        func white(_ x: Int, _ y: Int) -> Bool { (out.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.greenComponent ?? 0) > 0.9 }
        try check(!white(20, 45) && !white(39, 45), "left and right edges drawn")
        try check(white(30, 45) && white(10, 45) && white(45, 45), "inside and outside untouched")
    }),
]
