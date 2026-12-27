// deskhand: drives a Mac's GUI for AI agents and scripts: screenshots, the accessibility tree, clicks, keys, text,
// menus, apps and windows. One command table serves both the CLI (`deskhand CMD ...`) and the MCP server (`deskhand mcp`).
// Needs Accessibility for the process that runs it (the terminal or agent host) and Screen Recording for Deskhand.app,
// the bundle this binary lives in: screenshots go through `open Deskhand.app --args --capture ...` so that only the
// app, not every terminal, needs Screen Recording.
import AppKit

let version = "0.4.0"

struct Fail: Error { let message: String; init(_ m: String) { message = m } }
func message(_ e: Error) -> String { (e as? Fail)?.message ?? "\(e)" }

enum Kind: Equatable { case string, number, flag, rest, choice([String]) }

/// A command parameter. Non-flag params are positional in declaration order unless `named`; any param can also be
/// given as `--name VALUE` (`--name` alone for a flag). A `.rest` param takes every remaining positional token.
struct Param {
    let name: String, kind: Kind, optional: Bool, named: Bool, help: String
    init(_ name: String, _ kind: Kind = .string, optional: Bool = false, named: Bool = false, _ help: String) {
        self.name = name; self.kind = kind; self.optional = optional || kind == .flag; self.named = named; self.help = help
    }
    init(_ name: String, optional: Bool = false, named: Bool = false, _ help: String) {
        self.init(name, .string, optional: optional, named: named, help)
    }
    var positional: Bool { kind != .flag && !named }
}

struct Command {
    let name: String, summary: String, params: [Param]
    /// false for commands that work without Accessibility (screenshots, displays, clipboard, ...)
    var ax = true
    let run: (Args) throws -> Void
}

struct Args {
    var values: [String: [String]]
    func has(_ n: String) -> Bool { values[n] != nil }
    func opt(_ n: String) -> String? { values[n]?.first }
    func str(_ n: String) throws -> String { guard let v = opt(n) else { throw Fail("missing \(n)") }; return v }
    func optNum(_ n: String) throws -> Double? {
        guard let s = opt(n) else { return nil }
        guard let v = Double(s) else { throw Fail("\(n): number expected, got \"\(s)\"") }
        return v
    }
    func num(_ n: String) throws -> Double { guard let v = try optNum(n) else { throw Fail("missing \(n)") }; return v }
    func flag(_ n: String) -> Bool { values[n] != nil }
    func list(_ n: String) -> [String] { values[n] ?? [] }
}

var backgroundOnly = ProcessInfo.processInfo.environment["DESKHAND_BACKGROUND"] == "1"

// Output: printed by the CLI, collected (text and image paths) by the MCP server.
var mcpMode = false
var outText: [String] = []
var outImages: [[String: Any]] = []
var batchEnd: Date? // while an MCP batch runs: its time limit
func out(_ s: String) { if mcpMode { outText.append(s) } else { print(s) } }
/// A PNG the caller should see: its path is printed, and the MCP server also returns the image itself, encoded now
/// because a later batch step may write the same path.
func outImage(_ path: String) {
    out(path)
    guard mcpMode else { return }
    do {
        let img = try mcpImage(path)
        img.note.map(out)
        outImages.append(["type": "image", "data": img.data.base64EncodedString(), "mimeType": img.mime])
    } catch { out("image not attached: \(message(error))") }
}
/// A wait's seconds and what its timeout error adds: MCP waits stop at 60 s (in a batch, at its time limit) so a tool
/// call can't outlast the client's timeout.
func waitLimit(_ asked: Double) -> (seconds: Double, note: String) {
    let cap = min(60, batchEnd.map { max(0, $0.timeIntervalSinceNow) } ?? 60)
    return mcpMode && asked > cap ? (cap, "; MCP waits stop at 60 s, in a batch at its 90 s limit (wait again, or run \"deskhand wait\" in a background shell)") : (asked, "")
}

let commands: [Command] = axCommands + inputCommands + appCommands + captureCommands + [flowCommand]

/// Shared by the CLI parser and the MCP server: required params present, numbers parse, choices valid.
func validated(_ c: Command, _ a: Args) throws -> Args {
    for p in c.params {
        guard let vs = a.values[p.name] else {
            if !p.optional { throw Fail("\(c.name): missing \(p.name)\n" + usage(c)) }
            continue
        }
        switch p.kind {
        case .number: for v in vs where Double(v) == nil { throw Fail("\(c.name) \(p.name): number expected, got \"\(v)\"") }
        case .choice(let cs): for v in vs where !cs.contains(v) { throw Fail("\(c.name) \(p.name): one of \(cs.joined(separator: "|")), got \"\(v)\"") }
        default: break
        }
    }
    return try backgroundArgs(c, a, required: backgroundOnly)
}

func parse(_ c: Command, _ argv: [String]) throws -> Args {
    var v: [String: [String]] = [:]
    let positional = c.params.filter(\.positional)
    var pi = 0, i = 0, onlyPositional = false
    while i < argv.count {
        let t = argv[i]
        if !onlyPositional, t == "--" { onlyPositional = true; i += 1; continue }
        if !onlyPositional, t.hasPrefix("--"), t.count > 2 {
            guard let p = c.params.first(where: { "--" + $0.name == t }) else { throw Fail("\(c.name): unknown option \(t)\n" + usage(c)) }
            if p.kind == .flag { v[p.name] = ["true"] } else {
                guard i + 1 < argv.count else { throw Fail("\(c.name): \(t) needs a value") }
                i += 1
                v[p.name, default: []].append(argv[i])
            }
        } else {
            while pi < positional.count, positional[pi].kind != .rest, v[positional[pi].name] != nil { pi += 1 }
            guard pi < positional.count else { throw Fail("\(c.name): unexpected argument \"\(t)\"\n" + usage(c)) }
            v[positional[pi].name, default: []].append(t)
            if positional[pi].kind != .rest { pi += 1 }
        }
        i += 1
    }
    return try validated(c, Args(values: v))
}

func usage(_ c: Command) -> String {
    var s = "deskhand " + c.name
    for p in c.params {
        let shown: String
        switch p.kind {
        case .flag: shown = "--\(p.name)"
        case .choice(let cs) where p.positional: shown = cs.joined(separator: "|")
        case .rest: shown = p.name.uppercased() + "..."
        default: shown = p.positional ? p.name.uppercased() : "--\(p.name) \(p.name.uppercased())"
        }
        s += p.optional ? " [\(shown)]" : " \(shown)"
    }
    return s
}

func help() -> String {
    let lines = commands.map { c -> String in
        let u = usage(c)
        return u.count < 52 ? u.padding(toLength: 52, withPad: " ", startingAt: 0) + c.summary : u + "\n" + String(repeating: " ", count: 52) + c.summary
    }
    return """
    deskhand \(version): drive this Mac's GUI. Points are global screen points, top-left origin. Flow uses its own screenshot pixels.
    Element IDs (like w0/3/1~a3f9: a path plus a fingerprint) come from see, find and tree.

    \(lines.joined(separator: "\n"))
    deskhand mcp [--background]                         serve over MCP (stdio), optionally restrict to background input
    DESKHAND_BACKGROUND=1                               enforce background mode for CLI or MCP
    deskhand help CMD                                   one command's parameters
    """
}

let axMessage = "deskhand: no Accessibility permission for the process running it (System Settings > Privacy & Security > Accessibility: turn on the terminal or agent app)"

// One driver at a time: several agent sessions can share this Mac, and two of them moving the mouse corrupt both.
// An acting command takes a lease (owner, time) in a shared file and waits while another session's is under 30 s old;
// reads (see, find, shot...) never wait. shortcut: check-then-write is not atomic, so two claims in the same few ms can both
// win; upgrade to flock if that ever bites. DESKHAND_NO_LOCK=1 turns it off.
let leaseFile = NSTemporaryDirectory() + "deskhand-driver.lease", leaseSeconds = 30.0
let sessionId = ProcessInfo.processInfo.environment["CLAUDE_CODE_BRIDGE_SESSION_ID"] ?? "pid\(getpid())"
/// Seconds until the lease text ("owner\ntime") is free for `me`, 0 if it is already.
func leaseWait(_ text: String?, me: String, now: Double) -> Double {
    let f = text?.split(separator: "\n").map(String.init) ?? []
    guard f.count == 2, f[0] != me, let t = Double(f[1]) else { return 0 }
    return max(0, t + leaseSeconds - now)
}
func acting(_ c: Command, _ a: Args) -> Bool {
    switch c.name {
    case "press", "click", "key", "type", "paste", "drag", "scroll", "move", "action", "set-value": return true
    case "flow": return a.list("steps").contains { flowSendsInput($0) }
    case "menu": return a.opt("path") != nil && !a.flag("list")
    case "app", "window", "menubar", "dock": return a.opt("action").map { $0 != "list" } ?? false
    default: return false
    }
}
func claimDriver() throws {
    guard ProcessInfo.processInfo.environment["DESKHAND_NO_LOCK"] == nil else { return }
    let deadline = Date().addingTimeInterval(10)
    while true {
        let text = try? String(contentsOfFile: leaseFile, encoding: .utf8), left = leaseWait(text, me: sessionId, now: Date().timeIntervalSince1970)
        if left == 0 { try? "\(sessionId)\n\(Date().timeIntervalSince1970)".write(toFile: leaseFile, atomically: true, encoding: .utf8); return }
        guard Date() < deadline else {
            throw Fail("another deskhand session (\(text!.split(separator: "\n")[0])) is driving this Mac; its lease ends in \(Int(left)) s. Wait and retry, or work on something else meanwhile")
        }
        Thread.sleep(forTimeInterval: 0.5)
    }
}

func run(_ c: Command, _ a: Args) throws {
    if c.ax && !AXIsProcessTrusted() { throw Fail(axMessage) }
    if c.ax && screenLocked() { throw Fail("screen is locked: deskhand can't act on or unlock it; someone must unlock the Mac") }
    if acting(c, a) { try claimDriver() }
    defer { keyPid = nil } // a long-lived MCP server: --background must never outlive its command
    try c.run(a)
}

// selftest: pure checks, no permissions needed (CI runs it). Each source file contributes its own list.
func check(_ ok: Bool, _ what: String) throws { if !ok { throw Fail("selftest failed: \(what)") } }
let mainTests: [(String, () throws -> Void)] = [
    ("parse positional, named, flag, rest", {
        let c = Command(name: "t", summary: "", params: [Param("x", .number, "x"), Param("mode", .choice(["a", "b"]), optional: true, "m"),
                                                          Param("on", named: true, "id"), Param("fast", .flag, "f")]) { _ in }
        let a = try parse(c, ["1", "--on", "w0/1", "b", "--fast"])
        try check(a.opt("x") == "1" && a.opt("mode") == "b" && a.opt("on") == "w0/1" && a.flag("fast"), "parse \(a.values)")
        try check((try? parse(c, ["x"])) == nil, "number validated")
        try check((try? parse(c, ["1", "c"])) == nil, "choice validated")
        let r = Command(name: "r", summary: "", params: [Param("text", .rest, "t")]) { _ in }
        try check(try parse(r, ["--", "--a", "b"]).list("text") == ["--a", "b"], "rest after --")
        let type = commands.first { $0.name == "type" }!, t = try parse(type, ["--app", "TextEdit", "hi", "there"])
        try check(t.opt("app") == "TextEdit" && t.list("text") == ["hi", "there"], "type --app \(t.values)")
        try check(try parse(type, ["--", "--app", "x"]).values == ["text": ["--app", "x"]], "--app after -- is text")
    }),
    ("driver lease", {
        try check(leaseWait(nil, me: "a", now: 100) == 0 && leaseWait("a\n95", me: "a", now: 100) == 0, "free / mine")
        try check(leaseWait("b\n95", me: "a", now: 100) == 25 && leaseWait("b\n60", me: "a", now: 100) == 0, "other's, fresh / stale")
        try check(leaseWait("garbage", me: "a", now: 100) == 0, "garbage is free")
        let k = commands.first { $0.name == "key" }!, w = commands.first { $0.name == "window" }!
        try check(acting(k, Args(values: [:])) && !acting(w, try parse(w, ["list", "X"])) && acting(w, try parse(w, ["close", "X"])), "acting")
    }),
    ("MCP waits capped at 60 s", {
        defer { mcpMode = false }
        try check(waitLimit(300).seconds == 300 && waitLimit(300).note.isEmpty, "CLI unchanged")
        mcpMode = true
        try check(waitLimit(300).seconds == 60 && !waitLimit(300).note.isEmpty && waitLimit(10) == (10, ""), "MCP capped")
        batchEnd = Date().addingTimeInterval(5)
        defer { batchEnd = nil }
        try check(waitLimit(30).seconds <= 5 && !waitLimit(30).note.isEmpty, "batch: capped at its time left")
    }),
]

let argv = Array(CommandLine.arguments.dropFirst())
if argv.first == "--capture" { captureHelperMain(Array(argv.dropFirst())) }
switch argv.first {
case nil, "help", "--help", "-h":
    if argv.count > 1, let c = commands.first(where: { $0.name == argv[1] }) {
        print(usage(c) + "\n  " + c.summary)
        for p in c.params { print("  \(p.name): \(p.help)") }
    } else { print(help()) }
case "--version", "version": print(version)
case "mcp":
    if argv.dropFirst() == ["--background"] { backgroundOnly = true }
    else if argv.count > 1 { FileHandle.standardError.write(Data("usage: deskhand mcp [--background]\n".utf8)); exit(2) }
    serveMCP()
case "selftest":
    backgroundOnly = false
    let tests: [(String, () throws -> Void)] = mainTests + axTests + backgroundTests + inputTests + appTests + captureTests + flowTests + motionTests + mcpTests
    for (name, t) in tests {
        do { try t() } catch { FileHandle.standardError.write((name + ": " + message(error) + "\n").data(using: .utf8)!); exit(1) }
    }
    print("selftest: \(tests.count) passed")
default:
    guard let c = commands.first(where: { $0.name == argv[0] }) else {
        FileHandle.standardError.write("deskhand: unknown command \(argv[0]) (deskhand help)\n".data(using: .utf8)!); exit(2)
    }
    do { try run(c, try parse(c, Array(argv.dropFirst()))) } catch {
        FileHandle.standardError.write((message(error) + "\n").data(using: .utf8)!); exit(1)
    }
}
