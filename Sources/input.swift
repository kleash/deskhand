// Input: synthetic mouse, keyboard and text events posted to the HID event tap (they go to whatever is under the
// pointer or in front, exactly like a person's).
import AppKit

func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap); usleep(15_000) }

func mouse(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton = .left, clicks: Int64 = 1) {
    let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button)
    e?.setIntegerValueField(.mouseEventClickState, value: clicks)
    post(e)
}

/// kind: left, right or double.
func clickAt(_ p: CGPoint, _ kind: String) {
    mouse(.mouseMoved, p)
    switch kind {
    case "right": mouse(.rightMouseDown, p, .right); mouse(.rightMouseUp, p, .right)
    case "double": mouse(.leftMouseDown, p); mouse(.leftMouseUp, p); mouse(.leftMouseDown, p, clicks: 2); mouse(.leftMouseUp, p, clicks: 2)
    default: mouse(.leftMouseDown, p); mouse(.leftMouseUp, p)
    }
}

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
    "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "equal": 24, "9": 25, "7": 26,
    "minus": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "l": 37, "j": 38,
    "'": 39, "k": 40, ";": 41, "\\": 42, "comma": 43, "/": 44, "slash": 44, "n": 45, "m": 46, "period": 47, ".": 47,
    "tab": 48, "space": 49, "`": 50, "delete": 51, "esc": 53, "escape": 53, "f5": 96, "f3": 99, "f2": 120, "f1": 122,
    "f4": 118, "f6": 97, "f7": 98, "f8": 100, "home": 115, "pageup": 116, "forwarddelete": 117, "end": 119,
    "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126, "enter": 76,
]

/// combo: e.g. cmd+shift+period, return, f5
func pressCombo(_ combo: String) throws {
    var parts = combo.lowercased().split(separator: "+").map(String.init)
    guard let key = parts.popLast() else { throw Fail("key: empty combo") }
    var flags = CGEventFlags()
    for m in parts {
        switch m {
        case "cmd", "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "alt", "opt", "option": flags.insert(.maskAlternate)
        case "ctrl", "control": flags.insert(.maskControl)
        case "fn": flags.insert(.maskSecondaryFn)
        default: throw Fail("key: unknown modifier \(m)")
        }
    }
    guard let code = keyCodes[key] else { throw Fail("key: unknown key \(key)") }
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        e?.flags = flags
        post(e)
    }
}

func typeText(_ s: String) {
    for ch in s {
        let u = Array(String(ch).utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
            post(e)
        }
    }
}

let inputCommands: [Command] = [
    Command(name: "key", summary: "press key combos in turn: cmd+n, cmd+shift+period, return, esc, tab, down, f5",
            params: [Param("combo", .rest, "one or more combos")]) { a in
        guard !a.list("combo").isEmpty else { throw Fail("key: missing combo") }
        for c in a.list("combo") { try pressCombo(c) }
    },
    Command(name: "type", summary: "type TEXT as Unicode (any keyboard layout)", params: [Param("text", .rest, "the text")]) { a in
        typeText(a.list("text").joined(separator: " "))
    },
    Command(name: "scroll", summary: "scroll by DY lines (negative = down), optionally at X Y",
            params: [Param("dy", .number, "lines; negative scrolls down"), Param("x", .number, optional: true, "screen x"),
                     Param("y", .number, optional: true, "screen y")]) { a in
        if let x = try a.optNum("x"), let y = try a.optNum("y") { mouse(.mouseMoved, CGPoint(x: x, y: y)) }
        post(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(try a.num("dy")), wheel2: 0, wheel3: 0))
    },
    Command(name: "drag", summary: "press at X1 Y1, move, release at X2 Y2",
            params: [Param("x1", .number, "from x"), Param("y1", .number, "from y"), Param("x2", .number, "to x"), Param("y2", .number, "to y")]) { a in
        let p = CGPoint(x: try a.num("x1"), y: try a.num("y1")), q = CGPoint(x: try a.num("x2"), y: try a.num("y2"))
        mouse(.mouseMoved, p); mouse(.leftMouseDown, p)
        for i in 1...20 {
            let t = Double(i) / 20
            mouse(.leftMouseDragged, CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)); usleep(20_000)
        }
        usleep(300_000); mouse(.leftMouseUp, q)
    },
]

let inputTests: [(String, () throws -> Void)] = [
    ("unknown key rejected", { try check((try? pressCombo("cmd+nosuchkey")) == nil, "unknown key") }),
]
