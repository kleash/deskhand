// MCP: `deskhand mcp` serves the command table over stdio: newline-delimited JSON-RPC 2.0, one tool per command.
import Foundation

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
        if p.kind == .flag { if (x as? Bool) == true { v[k] = ["true"] }; continue }
        v[k] = (x as? [Any])?.map(string) ?? [string(x)]
    }
    return Args(values: v)
}

/// The PNG's bytes, scaled to at most 1600 px when it's over ~1.5 MB so it fits clients' message limits.
func mcpImage(_ path: String) throws -> (data: Data, scaled: Bool) {
    let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    guard size > 1_500_000 else { return (try Data(contentsOf: URL(fileURLWithPath: path)), false) }
    let small = NSTemporaryDirectory() + "deskhand-mcp-\(getpid()).png"
    defer { try? FileManager.default.removeItem(atPath: small) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    p.arguments = ["-Z", "1600", path, "--out", small]
    p.standardOutput = FileHandle.standardError
    try p.run(); p.waitUntilExit()
    return (try Data(contentsOf: URL(fileURLWithPath: small)), true)
}

func mcpCall(_ params: [String: Any]) -> [String: Any] {
    let name = params["name"] as? String ?? ""
    mcpMode = true; outText = []; outImages = []
    do {
        guard let c = mcpTools.first(where: { toolName($0) == name }) else { throw Fail("unknown tool \(name)") }
        let a = try mcpArgs(c, params["arguments"] as? [String: Any] ?? [:])
        try validate(c, a)
        try run(c, a)
        var images: [[String: Any]] = []
        for path in outImages {
            let (data, scaled) = try mcpImage(path)
            if scaled { outText.append("(the image below is scaled down for transport, so its pixels aren't points; \(path) is full size)") }
            images.append(["type": "image", "data": data.base64EncodedString(), "mimeType": "image/png"])
        }
        return ["content": [["type": "text", "text": outText.isEmpty ? "ok" : outText.joined(separator: "\n")]] + images]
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
                "capabilities": ["tools": [String: Any]()], "serverInfo": ["name": "deskhand", "version": version]]
    case "ping": return [:]
    case "tools/list": return ["tools": mcpTools.map(toolDefinition)]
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
        try check(JSONSerialization.isValidJSONObject(["tools": mcpTools.map(toolDefinition)]), "tools/list is JSON")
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
    }),
]
