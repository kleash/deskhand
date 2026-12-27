// A short, background-only sequence in one app. All points and boxes use the returned image's pixels.
import AppKit
import Vision

enum FlowStep {
    case down(CGPoint), move(CGPoint), up
    case tap(CGPoint), drag(CGPoint, CGPoint), scroll(Int32, CGPoint), sleep(Double)
    case raw, shot(String), live, ocr(CGRect?), text(String), wait(String, gone: Bool)
    case image(FramePixels, CGPoint)
    case motion(MotionTarget, tap: Bool)

    init(_ word: String, in space: FrameSpace) throws {
        if word == "shot" { self = .raw; return }
        if word == "up" { self = .up; return }
        if word == "live" { self = .live; return }
        if word == "ocr" { self = .ocr(nil); return }
        let parts = word.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Fail("expected a flow step, got \(word)")
        }
        let value = String(parts[1]), error = Fail("invalid flow step: \(word)")
        func numbers(_ input: String, _ count: Int) throws -> [Int] {
            let items = input.split(separator: ",", omittingEmptySubsequences: false)
            let ns = items.compactMap { Int32($0).map(Int.init) }
            guard items.count == count, ns.count == count else { throw error }
            return ns
        }
        func point(_ v: [Int], _ i: Int) throws -> CGPoint {
            let p = CGPoint(x: v[i], y: v[i+1])
            guard space.area.contains(p) else { throw Fail("\(word) outside \(rect(space.area))") }
            return p
        }
        switch parts[0] {
        case "down": self = .down(try point(numbers(value, 2), 0))
        case "move": self = .move(try point(numbers(value, 2), 0))
        case "track", "intercept": self = .motion(try MotionTarget(value, in: space.area), tap: parts[0] == "intercept")
        case "tap": self = .tap(try point(numbers(value, 2), 0))
        case "drag":
            let v = try numbers(value, 4)
            self = .drag(try point(v, 0), try point(v, 2))
        case "scroll":
            let v = try numbers(value, value.contains(",") ? 3 : 1)
            self = .scroll(Int32(v[0]), v.count == 1 ? CGPoint(x: space.area.midX, y: space.area.midY) : try point(v, 1))
        case "sleep":
            guard let seconds = Double(value), (0...30).contains(seconds) else { throw Fail("sleep: seconds must be 0–30") }
            self = .sleep(seconds)
        case "ocr":
            let v = try numbers(value, 4)
            let region = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
            guard v[2] > 0, v[3] > 0, space.area.contains(region) else {
                throw Fail("\(word) needs a positive rectangle inside \(rect(space.area))")
            }
            self = .ocr(region)
        case "shot": self = .shot(URL(fileURLWithPath: value).standardizedFileURL.path)
        case "text": self = .text(value)
        case "wait", "gone": self = .wait(value, gone: parts[0] == "gone")
        case "image":
            let pair = value.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { throw error }
            let v = try numbers(String(pair[0]), 4)
            let region = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
            guard (10...96).contains(v[2]), (10...96).contains(v[3]), space.area.contains(region),
                  let data = FileManager.default.contents(atPath: String(pair[1])),
                  let ref = NSBitmapImageRep(data: data)?.cgImage,
                  ref.width == Int(space.size.width), ref.height == Int(space.size.height),
                  let crop = ref.cropping(to: region) else {
                throw Fail("image: use a reference shot of the same size and a 10–96 px box around the target")
            }
            self = .image(try FramePixels(crop), region.origin)
        default: throw error
        }
    }

    func holding(after held: Bool) throws -> Bool {
        switch self {
        case .up: return false
        case .down:
            guard !held else { throw Fail("already holding. Send up first") }
            return true
        case .move:
            guard held else { throw Fail("move requires down in this flow") }
        case .tap, .drag, .scroll, .text, .image, .motion(_, true):
            guard !held else { throw Fail("only move or up can send input while holding") }
        case .raw, .shot, .live, .ocr, .wait, .sleep, .motion(_, false): break
        }
        return held
    }
}

func flowSendsInput(_ word: String) -> Bool {
    ["down:", "move:", "tap:", "text:", "image:", "drag:", "scroll:", "intercept:"].contains { word.hasPrefix($0) }
}

// Crop at capture resolution and map the actual pixel edges back to the flow grid.
func flowOCRInput(_ image: CGImage, in space: FrameSpace, region: CGRect?) throws -> (CGImage, CGRect) {
    guard let region else { return (image, space.area) }
    let scale = CGAffineTransform(scaleX: CGFloat(image.width)/space.size.width, y: CGFloat(image.height)/space.size.height)
    let pixels = region.applying(scale).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    guard let crop = image.cropping(to: pixels) else { throw Fail("cannot crop OCR region") }
    return (crop, pixels.applying(scale.inverted()))
}

let flowCommand = Command(name: "flow", summary: "run background steps in one window. Coordinates are local to flow shots. Use wait/gone to verify effects.",
    params: [appParam, Param("steps", .rest, """
             1–20 steps: shot:FILE, ocr or ocr:X,Y,W,H (boxes in flow coordinates), tap:X,Y, text:EXACT, image:X,Y,W,H:FILE,
               drag:X,Y,X,Y, scroll:DY[,X,Y], wait:TEXT, gone:TEXT, live, sleep:SEC (0–30 seconds).
               Hold with down:X,Y move:X,Y up. For live steering use stdin as the only step (CLI only).
               Send one step per line until up or EOF. In stdin, shot emits rgba W H N then N raw RGBA bytes and ready. Holds release on error, exit or 2 seconds without a new step.
               Put wait:TEXT before a tap to require a case-insensitive substring. Timeout stops the flow before the tap (CLI exit 1).
               Moving color: track:X,Y,W,H:RRGGBB[,tolerance[,leadMs]] previews, intercept: with the same arguments taps once.
             """),
             Param("phone", .flag, "iPhone Mirroring only: use a 624x1304 portrait image without the 38 pt title strip"),
             Param("timeout", .number, optional: true, named: true, "seconds per visual wait, 0–30 (default 4)"),
             Param("background", .flag, "always enabled. Never uses the shared pointer")]) { a in
    let timeout = try a.optNum("timeout") ?? 4, words = a.list("steps")
    guard (0...30).contains(timeout), (1...20).contains(words.count) else { throw Fail("flow needs 1–20 steps and timeout 0–30") }
    let interactive = words == ["stdin"]
    if words.contains("shot") { throw Fail("bare shot requires flow stdin. Use shot:FILE for a PNG") }
    if interactive && mcpMode { throw Fail("flow stdin is CLI-only") }
    var options = a
    options.values["background"] = ["true"]
    guard let window = try BackgroundWindow(options) else { throw Fail("flow needs a background window") }
    if a.flag("phone"), NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier != "com.apple.ScreenContinuity" {
        throw Fail("--phone requires iPhone Mirroring")
    }
    let space = try FrameSpace(window.bounds, phone: a.flag("phone"))
    let steps = try interactive ? [] : words.map { try FlowStep($0, in: space) }
    _ = try steps.reduce(false) { try $1.holding(after: $0) } // validate before sending any input
    let end = interactive ? Date.distantFuture : Date().addingTimeInterval(waitLimit(60).seconds)
    var hold: FlowHold?
    defer { hold?.finish() }
    var reader: (() throws -> CGImage)?
    func checkWindow() throws {
        try hold?.check()
        guard Date() < end else { throw Fail("flow time limit") }
        guard !screenLocked(), let w = frontWindow(window.pid), w.id == window.id, w.bounds == window.bounds else {
            throw Fail("screen locked or target window changed")
        }
    }
    func captureFrame() throws -> CGImage {
        try checkWindow()
        if reader == nil { reader = try frameReader(window) }
        let result = try reader!()
        try checkWindow()
        return result
    }
    func frame() throws -> CGImage { try space.render(captureFrame(), window: window.bounds) }
    func lines(from shot: CGImage? = nil, region: CGRect? = nil) throws -> [(text: String, rect: CGRect)] {
        // Vision can take several seconds to start. Never aim using such an old reading.
        for _ in 0..<2 {
            let captured = try space.render(shot ?? captureFrame(), window: window.bounds, fullResolution: true)
            let start = ProcessInfo.processInfo.systemUptime
            let (image, covers) = try flowOCRInput(captured, in: space, region: region)
            let rows = try recognizeLines(VNImageRequestHandler(cgImage: image), in: covers)
            try checkWindow()
            if shot != nil || ProcessInfo.processInfo.systemUptime - start <= 2 { return rows }
        }
        throw Fail("OCR result too old")
    }
    func tap(_ point: CGPoint) throws {
        try checkWindow()
        try clickAt(space.global(point), "left", background: window)
        out("sent tap at \(Int(point.x)),\(Int(point.y))")
    }
    func poll(_ label: String, _ ready: () throws -> Bool) throws {
        let deadline = min(end, Date().addingTimeInterval(timeout))
        repeat {
            if try autoreleasepool(invoking: ready) { out("verified \(label)"); return }
            if Date() >= deadline { break }
            usleep(70_000)
        } while Date() < deadline
        throw Fail("timeout waiting for \(label)")
    }
    out("frame \(Int(space.size.width))x\(Int(space.size.height)) in window \(window.id)")
    var lastShot: CGImage? // Only an immediately following read-only OCR may reuse this capture.
    func execute(_ step: FlowStep, word: String, number: Int) throws {
        do {
            try autoreleasepool {
                let previous = lastShot
                lastShot = nil
                if word != "up" && (hold != nil || flowSendsInput(word)) { try claimDriver() }
                try checkWindow()
                try hold?.renew()
                switch step {
                case .down(let p):
                    let touch = FlowHold(window, at: try space.global(p))
                    hold = touch
                    try touch.down()
                case .move(let p):
                    guard let hold else { throw Fail("move requires down in this flow") }
                    try hold.move(to: space.global(p), interactive: interactive)
                case .up:
                    hold?.finish()
                    hold = nil
                case .tap(let p): try tap(p)
                case .drag(let p, let q): try dragAt(space.global(p), space.global(q), [], background: window)
                case .scroll(let dy, let p):
                    guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0)
                    else { throw Fail("could not create scroll") }
                    try window.post(.scrollWheel, at: space.global(p), clicks: 0, wheel: wheel)
                case .sleep(let seconds):
                    guard end.timeIntervalSinceNow > seconds else { throw Fail("flow time limit") }
                    Thread.sleep(forTimeInterval: seconds)
                case .raw:
                    guard interactive, isatty(STDOUT_FILENO) == 0 else { throw Fail("raw shot needs piped stdout. Use shot:FILE for a PNG") }
                    let pixels = try FramePixels(frame())
                    out("rgba \(pixels.width) \(pixels.height) \(pixels.bytes.count)")
                    fflush(stdout)
                    try FileHandle.standardOutput.write(contentsOf: Data(pixels.bytes))
                case .shot(let path):
                    let raw = try captureFrame()
                    let image = try space.render(raw, window: window.bounds)
                    guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                    else { throw Fail("cannot encode shot") }
                    try png.write(to: URL(fileURLWithPath: path), options: .atomic)
                    outImage(path)
                    lastShot = raw
                case .ocr(let region):
                    for line in try lines(from: previous, region: region) { out("\"\(line.text)\" " + rect(line.rect)) }
                case .text(let query):
                    let hits = try lines().filter { $0.text.caseInsensitiveCompare(query) == .orderedSame }
                    guard hits.count == 1 else { throw Fail("\(hits.count) exact OCR matches for \(query)") }
                    try tap(CGPoint(x: hits[0].rect.midX, y: hits[0].rect.midY))
                case .image(let patch, let origin):
                    try tap(FramePixels(frame()).locate(patch, near: origin))
                case .motion(let target, let send):
                    try followMotion(target, timeout: min(timeout, end.timeIntervalSinceNow),
                                     frame: frame, checkWindow: checkWindow) { point in
                        if send {
                            try clickAt(space.global(point), "left", background: window)
                            out("sent tap at \(Int(point.x)),\(Int(point.y))")
                        } else {
                            out("preview at \(Int(point.x)),\(Int(point.y)) (no tap)")
                        }
                    }
                case .live:
                    let first = try FramePixels(frame())
                    try poll("frame changed") { try FramePixels(frame()).changed(from: first) }
                case .wait(let query, let gone):
                    var misses = 0
                    try poll(word) {
                        let rows = try lines()
                        let found = rows.contains { $0.text.localizedCaseInsensitiveContains(query) }
                        if !gone { return found }
                        misses = rows.isEmpty || found ? 0 : misses + 1
                        return misses >= 2
                    }
                }
                try hold?.check()
            }
        } catch {
            throw Fail("flow step \(number) (\(word)): \(message(error)). Stopped. Check the window before retrying")
        }
    }
    if interactive {
        var number = 0
        while true {
            out("ready")
            fflush(stdout)
            guard let word = readLine() else { break }
            number += 1
            let step = try FlowStep(word, in: space)
            _ = try step.holding(after: hold != nil)
            try execute(step, word: word, number: number)
            if case .up = step { out("ready"); fflush(stdout); break }
        }
    } else {
        for (i, step) in steps.enumerated() { try execute(step, word: words[i], number: i+1) }
    }
}

let flowTests: [(String, () throws -> Void)] = [
    ("flow hold lifecycle", {
        let space = try FrameSpace(CGRect(x: 0, y: 0, width: 300, height: 240), phone: false)
        func held(_ words: [String]) throws -> Bool {
            try words.reduce(false) { try FlowStep($1, in: space).holding(after: $0) }
        }
        let path = ["down:80,120", "move:100,120", "sleep:0.1", "shot", "shot:frame.png", "live", "ocr", "move:100,140"]
        try check(try held(path), "hold survives observations")
        try check(try !held(path + ["up", "up"]), "idempotent release")
        for bad in [["move:1,2"], ["down:1,2", "up", "move:1,2"], ["down:1,2", "move:300,0"],
                    ["down:1,2", "down:2,3"], ["down:1,2", "tap:10,10"], ["down:1,2", "drag:1,2,3,4"]] {
            try check((try? held(bad)) == nil, "invalid hold sequence \(bad)")
        }
        try check(flowSendsInput(path[0]) && flowSendsInput(path[1]), "hold uses the driver lease")
    }),
    ("flow phone grid and bounds", {
        let space = try FrameSpace(CGRect(x: -500, y: -70, width: 313, height: 692), phone: true)
        try check(try space.global(.zero) == CGPoint(x: -500, y: -32), "title strip")
        try check(try space.global(CGPoint(x: 312, y: 652)) == CGPoint(x: -343.5, y: 295), "scaled center")
        try check((try? FrameSpace(CGRect(x: 0, y: 0, width: 692, height: 313), phone: true)) == nil, "landscape")
        for bad in ["tap:624,0", "tap:-1,1", "drag:1,2,3,1304", "scroll:1,2", "sleep:nan", "sleep:30.01", "sleep:-1",
                    "ocr:0,0,1", "ocr:-1,0,4,4", "ocr:1,2,0,4", "ocr:2,2,1,-1", "ocr:623,1303,2,2",
                    "text:", "wait: ", "image:1,1,5,5:missing", "click:1,2"] {
            try check((try? FlowStep(bad, in: space)) == nil, bad)
        }
        for good in ["tap:623,1303", "scroll:-5,0,0", "drag:0,0,10,20", "wait:Time: 9", "live", "sleep:0.3",
                     "sleep:12", "sleep:30", "ocr", "ocr:0,0,624,1304", "ocr:623,1303,1,1"] {
            _ = try FlowStep(good, in: space)
        }
    }),
    ("flow OCR region maps back to the phone grid", {
        let space = try FrameSpace(CGRect(x: 500, y: 70, width: 312, height: 690), phone: true)
        let ctx = CGContext(data: nil, width: 312, height: 652, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        let image = ctx.makeImage()!
        let (crop, covers) = try flowOCRInput(image, in: space, region: CGRect(x: 101, y: 201, width: 99, height: 39))
        try check(crop.width == 50 && crop.height == 20, "outward pixel rounding")
        let box = ocrRect(CGRect(x: 0.25, y: 0, width: 0.5, height: 0.5), in: covers)
        try check(box == CGRect(x: 125, y: 220, width: 50, height: 20), "flow coordinates")
        try check(try flowOCRInput(image, in: space, region: nil).1 == space.area, "plain ocr unchanged")
    }),
    ("flow input detection and MCP arguments", {
        let read = try parse(flowCommand, ["Example", "shot:sample.png", "ocr", "ocr:20,20,30,30", "wait:Ready", "track:0,0,80,90:ff0000"])
        try check(!acting(flowCommand, read), "read without driver lease")
        for step in ["text:Start", "tap:1,2", "scroll:-1", "image:0,0,12,12:f.png", "drag:1,2,3,4", "intercept:0,0,80,90:ff0000"] {
            let args = try validated(flowCommand, mcpArgs(flowCommand, ["app": "Example", "steps": ["ocr", step]]))
            try check(acting(flowCommand, args), "claim lease for \(step)")
        }
    }),
    ("flow image shift, missing and ambiguous targets", {
        func image(_ points: [CGPoint]) throws -> CGImage {
            guard let ctx = CGContext(data: nil, width: 80, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw Fail("test context") }
            ctx.setFillColor(CGColor.white)
            ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 64))
            ctx.setFillColor(CGColor.black)
            for point in points { ctx.fill(CGRect(x: point.x, y: 64-point.y-8, width: 8, height: 8)) }
            return ctx.makeImage()!
        }
        let a = CGPoint(x: 30, y: 20), b = CGPoint(x: 49, y: 11)
        let box = CGRect(x: 26, y: 16, width: 16, height: 16)
        let patch = try FramePixels(image([a]).cropping(to: box)!)
        let moved = try FramePixels(image([b])), both = try FramePixels(image([a,b]))
        let blank = try FramePixels(image([])), flat = try FramePixels(image([]).cropping(to: box)!)
        try check(try moved.locate(patch, near: box.origin) == CGPoint(x: 53, y: 15), "moved control")
        try check(moved.changed(from: blank) && !moved.changed(from: moved), "frame motion")
        for (frame, ref) in [(blank,patch), (both,patch), (moved,flat)] {
            try check((try? frame.locate(ref, near: box.origin)) == nil, "unsafe match")
        }
    }),
]
