// MCP: `deskhand mcp` serves the command table over stdio: newline-delimited JSON-RPC 2.0, one tool per command.
import AppKit

let mcpVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"] // newest first

/// MCP-only tools: clients without a shell have no other way to wait between steps.
let mcpOnlyCommands: [Command] = [
    Command(name: "sleep", summary: "wait SECONDS (at most 30), e.g. for an app to finish opening",
            params: [Param("seconds", .number, "seconds to wait, 0-30")], ax: false) { a in
        let s = try a.num("seconds")
        guard (0...30).contains(s) else { throw Fail("sleep: seconds must be 0-30") }
        Thread.sleep(forTimeInterval: s)
    },
]
var mcpTools: [Command] { commands + mcpOnlyCommands }

func toolName(_ c: Command) -> String { c.name.replacingOccurrences(of: "-", with: "_") }

func toolDefinition(_ c: Command) -> [String: Any] {
    var props: [String: Any] = [:]
    for p in c.params {
        var s: [String: Any] = ["description": p.help]
        switch p.kind {
        case .number: s["type"] = "number"
        case .flag: s["type"] = "boolean"
        case .choice(let cs): s["type"] = "string"; s["enum"] = cs
        case .rest: s["type"] = "array"; s["items"] = ["type": "string"]
        default: s["type"] = "string"
        }
        props[p.name] = s
    }
    return ["name": toolName(c), "description": c.summary,
            "inputSchema": ["type": "object", "properties": props, "required": c.params.filter { !$0.optional }.map(\.name)]]
}

/// JSON arguments to the strings the CLI parser would produce. A single string for a rest param stays one item, so
/// `type` gets its text intact.
func mcpArgs(_ c: Command, _ json: [String: Any]) throws -> Args {
    func string(_ x: Any) -> String {
        if let n = x as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let d = n.doubleValue
            return d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d)
        }
        return "\(x)"
    }
    var v: [String: [String]] = [:]
    for (k, x) in json {
        guard let p = c.params.first(where: { $0.name == k }) else { throw Fail("\(c.name): unknown argument \(k)\n" + usage(c)) }
        if x is NSNull { continue }
        if p.kind == .flag {
            guard let b = x as? Bool else { throw Fail("\(c.name) \(k): boolean expected") }
            if b { v[k] = ["true"] }
            continue
        }
        v[k] = (x as? [Any])?.map(string) ?? [string(x)]
    }
    return Args(values: v)
}

/// The factor and size that fit an image within Claude's limits (2,576 px on the long edge, 4,784 visual tokens of
/// 28x28 px); within them an image arrives unscaled, so a pixel stays a point. 1 when it already fits.
func imageScale(_ w: Int, _ h: Int) -> (s: Double, w: Int, h: Int) {
    func fits(_ w: Int, _ h: Int) -> Bool { max(w, h) <= 2576 && ((w + 27) / 28) * ((h + 27) / 28) <= 4784 }
    if fits(w, h) { return (1, w, h) }
    var s = min(2576 / Double(max(w, h)), (4784 * 784 / Double(w * h)).squareRoot())
    while !fits(Int(Double(w) * s), Int(Double(h) * s)) { s *= 0.995 } // the 28-px rounding can push it just over
    return (s, Int(Double(w) * s), Int(Double(h) * s))
}

/// The image to send for a PNG: resized only when it exceeds the model's limits, and JPEG (same size) when it is over
/// ~1.5 MB so it fits clients' message limits. Returns its bytes, mime type and a note when scaled.
func mcpImage(_ path: String) throws -> (data: Data, mime: String, note: String?) {
    var data = try Data(contentsOf: URL(fileURLWithPath: path)), mime = "image/png", note: String?, src = path
    let tmp = NSTemporaryDirectory() + "deskhand-mcp-\(getpid())"
    defer { for x in [".png", ".jpg"] { try? FileManager.default.removeItem(atPath: tmp + x) } }
    func sips(_ args: [String], _ out: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
        p.arguments = args + [src, "--out", out]
        p.standardOutput = FileHandle.standardError
        try p.run(); p.waitUntilExit()
        data = try Data(contentsOf: URL(fileURLWithPath: out)); src = out
    }
    if let rep = NSBitmapImageRep(data: data) {
        let fit = imageScale(rep.pixelsWide, rep.pixelsHigh)
        if fit.s < 1 {
            try sips(["-z", String(fit.h), String(fit.w)], tmp + ".png")
            note = String(format: "image scaled by %.4f: screen point = origin + pixel / %.4f; \(path) is full size", fit.s, fit.s)
        }
    }
    if data.count > 1_500_000 { try sips(["-s", "format", "jpeg", "-s", "formatOptions", "70"], tmp + ".jpg"); mime = "image/jpeg" }
    return (data, mime, note)
}

let batchTool: [String: Any] = [
    "name": "batch",
    "description": "Run several deskhand commands in one call. Each step is the command's CLI words, e.g. [\"press\",\"TextEdit\",\"Save\"] (deskhand help CMD lists them); steps run in order and stop at the first failure or system prompt. End with see or shot to get the result, give keyboard steps (key, type, paste) --app APP (required), and put wait before a step that depends on something appearing.",
    "inputSchema": ["type": "object", "required": ["steps"], "properties": ["steps": [
        "type": "array", "minItems": 1, "maxItems": 20, "items": ["type": "array", "items": ["type": "string"]],
        "description": "1 to 20 steps, each an array of CLI words, e.g. [[\"type\",\"--app\",\"TextEdit\",\"hi\"],[\"see\",\"TextEdit\"]]"]]],
]

/// Runs a batch's steps in order; returns false when it stopped early (a step failed, a system prompt, the time limit).
func runBatch(_ json: [String: Any]) throws -> Bool {
    guard json.count == 1, let steps = json["steps"] as? [[String]], (1...20).contains(steps.count) else {
        throw Fail("batch: steps must be 1 to 20 arrays of strings, e.g. [[\"see\",\"TextEdit\"]]")
    }
    let n = steps.count
    let parsed = try steps.enumerated().map { k, words -> (Command, Args) in
        do {
            guard let c = mcpTools.first(where: { $0.name == words.first }) else { throw Fail("unknown command \"\(words.first ?? "")\"") }
            let a = try parse(c, Array(words.dropFirst()))
            // Between steps focus can move anywhere; without --app the keys would go to whatever is in front.
            if ["key", "type", "paste"].contains(c.name), !a.has("app") { throw Fail("\(c.name) needs --app APP in a batch") }
            return (c, a)
        } catch { throw Fail("step \(k + 1): \(message(error)); nothing was run") }
    }
    // System prompts belong to processes that are not regular apps; the app's own sheets and alerts may be a step's goal.
    func prompts() -> [AXUIElement] { dialogWindows().filter { NSRunningApplication(processIdentifier: $0.pid)?.activationPolicy != .regular }.map(\.el) }
    let end = Date().addingTimeInterval(90), before = prompts()
    batchEnd = end
    defer { batchEnd = nil }
    for (k, (c, a)) in parsed.enumerated() {
        if k > 0 {
            let why = Date() > end ? "batch time limit"
                : prompts().contains(where: { p in !before.contains { CFEqual($0, p) } }) ? "a system prompt appeared" : nil
            if let why { out("stopped before step \(k + 1): \(why); steps \(k + 1)..\(n) not run"); dialogHint().forEach(out); return false }
        }
        out("[\(k + 1)] " + steps[k].joined(separator: " "))
        do { try run(c, a) } catch {
            out("step \(k + 1) failed: \(message(error))" + (k + 1 < n ? "; steps \(k + 2)..\(n) not run" : ""))
            return false
        }
    }
    return true
}

let mcpInstructions = """
deskhand drives this Mac's GUI. Look with see APP (text) before shot; act on elements (press APP "Label", or --on ID) \
rather than coordinates; a screenshot pixel is a screen point. Send a known sequence as one batch call ending in see or \
shot; keyboard steps take --app APP. When the person may be using the Mac, use background=true (--background in batch) \
on press, click, move, scroll, drag, key and type. Target one app with --app and verify with see or shot --app. \
Prefer press and set-value. Never retry with foreground input without the person's agreement. Popups: the hint at the end of see and wait carries the buttons and IDs; dialogs \
lists them. Never answer password or Touch ID prompts or sign in; for prompts unrelated to the task press Don't Allow \
or Not Now; ask before deleting, paying or sending. The full unattended and safety rules are in the deskhand skill. \
For iPhone Mirroring and canvases, prefer flow for a short background sequence in one window. Use phone=true for \
the 624x1304 portrait grid in iPhone Mirroring. Flow taps and OCR use the flow image's own coordinates. \
For a moving color use track: to preview, then intercept: for one authorized tap. Verify with wait:TEXT, gone:TEXT \
or shot:FILE before continuing. Load flow, batch, see, press and shot together.
"""

func mcpCall(_ params: [String: Any]) -> [String: Any] {
    let name = params["name"] as? String ?? ""
    mcpMode = true; outText = []; outImages = []
    do {
        var ok = true
        if name == "batch" { ok = try runBatch(params["arguments"] as? [String: Any] ?? [:]) } else {
            guard let c = mcpTools.first(where: { toolName($0) == name }) else { throw Fail("unknown tool \(name)") }
            let a = try validated(c, mcpArgs(c, params["arguments"] as? [String: Any] ?? [:]))
            try run(c, a)
        }
        let result: [String: Any] = ["content": [["type": "text", "text": outText.isEmpty ? "ok" : outText.joined(separator: "\n")]] + outImages]
        return ok ? result : result.merging(["isError": true]) { $1 }
    } catch {
        return ["content": [["type": "text", "text": message(error)]], "isError": true]
    }
}

/// The result for a request, or nil for an unknown method.
func mcpHandle(_ method: String, _ params: [String: Any]) -> [String: Any]? {
    switch method {
    case "initialize":
        let asked = params["protocolVersion"] as? String ?? ""
        return ["protocolVersion": mcpVersions.contains(asked) ? asked : mcpVersions[0],
                "capabilities": ["tools": [String: Any]()], "serverInfo": ["name": "deskhand", "version": version],
                "instructions": mcpInstructions + (backgroundOnly ? "\nBackground mode enforced. Use --app for all input. Paste, menu selection, Dock, status item clicks, app/window changes and AXRaise are unavailable." : "")]
    case "ping": return [:]
    case "tools/list": return ["tools": mcpTools.map(toolDefinition) + [batchTool]]
    case "tools/call": return mcpCall(params)
    default: return nil
    }
}

func serveMCP() -> Never {
    // Protocol messages get their own copy of stdout; fd 1 then points at stderr, so a stray print can't corrupt the stream.
    let proto = FileHandle(fileDescriptor: dup(1))
    dup2(2, 1)
    func send(_ m: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: m, options: .withoutEscapingSlashes) else { return }
        d.append(10)
        proto.write(d) // unbuffered: each message goes out whole and at once
    }
    while let line = readLine() {
        if line.allSatisfy(\.isWhitespace) { continue }
        guard let msg = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "parse error"]]); continue
        }
        // Notifications (no id) and responses (no method) need no reply.
        guard let id = msg["id"], let method = msg["method"] as? String else { continue }
        if let result = mcpHandle(method, msg["params"] as? [String: Any] ?? [:]) {
            send(["jsonrpc": "2.0", "id": id, "result": result])
        } else {
            send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "method not found: \(method)"]])
        }
    }
    exit(0)
}

let mcpTests: [(String, () throws -> Void)] = [
    ("mcp schema", {
        let c = Command(name: "set-x", summary: "s", params: [Param("x", .number, "x"), Param("fast", .flag, "f"),
                                                             Param("mode", .choice(["a", "b"]), optional: true, "m"), Param("text", .rest, "t")]) { _ in }
        let d = toolDefinition(c), s = d["inputSchema"] as! [String: Any], p = s["properties"] as! [String: [String: Any]]
        try check(d["name"] as? String == "set_x", "tool name")
        try check(p["x"]?["type"] as? String == "number" && p["fast"]?["type"] as? String == "boolean"
                  && p["mode"]?["enum"] as? [String] == ["a", "b"] && p["text"]?["type"] as? String == "array", "types \(p)")
        try check(s["required"] as? [String] == ["x", "text"], "required \(s["required"]!)")
        try check(JSONSerialization.isValidJSONObject(mcpHandle("tools/list", [:])!), "tools/list is JSON")
    }),
    ("mcp args", {
        let c = Command(name: "t", summary: "", params: [Param("x", .number, "x"), Param("y", .number, "y"), Param("fast", .flag, "f"),
                                                         Param("slow", .flag, "s"), Param("text", .rest, "t"), Param("keys", .rest, "k")]) { _ in }
        let json = try JSONSerialization.jsonObject(with: Data(#"{"x":2.0,"y":2.5,"fast":true,"slow":false,"text":"hello world","keys":["cmd+a",1]}"#.utf8)) as! [String: Any]
        let a = try mcpArgs(c, json)
        try check(a.values == ["x": ["2"], "y": ["2.5"], "fast": ["true"], "text": ["hello world"], "keys": ["cmd+a", "1"]], "args \(a.values)")
        try check((try? mcpArgs(c, ["nope": 1])) == nil, "unknown argument")
    }),
    ("mcp initialize", {
        try check(mcpHandle("initialize", ["protocolVersion": "2024-11-05"])?["protocolVersion"] as? String == "2024-11-05", "known version")
        try check(mcpHandle("initialize", ["protocolVersion": "1999-01-01"])?["protocolVersion"] as? String == mcpVersions[0], "latest")
        try check(mcpHandle("nope", [:]) == nil, "unknown method")
        let i = mcpHandle("initialize", [:])?["instructions"] as? String ?? ""
        try check(!i.isEmpty && i.count < 4096, "instructions \(i.count) chars")
    }),
    ("image scale keeps pixel = point when it fits", {
        try check(imageScale(1728, 1117) == (1, 1728, 1117), "1728x1117 unscaled")
        for (w, h) in [(2560, 1600), (5120, 1440)] {
            let f = imageScale(w, h)
            try check(f.s < 1 && f.s > 0.9 * min(2576 / Double(max(w, h)), (4784 * 784 / Double(w * h)).squareRoot())
                      && max(f.w, f.h) <= 2576 && ((f.w + 27) / 28) * ((f.h + 27) / 28) <= 4784, "\(w)x\(h) -> \(f)")
        }
    }),
    ("mcp batch", {
        defer { mcpMode = false }
        func text(_ r: [String: Any]) -> String { ((r["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "" }
        func batch(_ steps: Any) -> [String: Any] { mcpCall(["name": "batch", "arguments": ["steps": steps]]) }
        let bad = batch([["sleep", "0"], ["nosuch"], ["sleep", "0"]])
        try check(bad["isError"] as? Bool == true && text(bad).hasPrefix("step 2: ") && text(bad).hasSuffix("nothing was run"), text(bad))
        let keys = batch([["type", "hi"], ["nosuch"]]) // the bad step 2 keeps anything from running even if the check broke
        try check(text(keys).hasPrefix("step 1: type needs --app"), text(keys))
        let failed = batch([["sleep", "0"], ["sleep", "99"], ["sleep", "0"]])
        try check(failed["isError"] as? Bool == true && text(failed).hasPrefix("[1] sleep 0\n[2] sleep 99\nstep 2 failed: ")
                  && text(failed).hasSuffix("steps 3..3 not run") && !text(failed).contains("[3]"), text(failed))
        let good = batch([["sleep", "0"], ["sleep", "0"]])
        try check(good["isError"] == nil && text(good) == "[1] sleep 0\n[2] sleep 0", text(good))
        for steps: Any in ["see", [], [["sleep", 1]], [[String]](repeating: ["sleep", "0"], count: 21)] {
            try check(batch(steps)["isError"] as? Bool == true, "malformed \(steps)")
        }
    }),
]
