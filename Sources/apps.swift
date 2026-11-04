// Apps and windows: listing, activating, launching, quitting; window list and placement.
import AppKit

let appCommands: [Command] = [
    Command(name: "activate", summary: "bring APP to the front", params: [Param("app", "app name, bundle ID or PID")]) { a in
        try app(try a.str("app")).activate(options: [.activateAllWindows])
    },
    Command(name: "windows", summary: "APP's windows: title and frame", params: [Param("app", "app name, bundle ID or PID")]) { a in
        for w in windows(try appElement(try a.str("app"))) { out(describe(w)) }
    },
]

let appTests: [(String, () throws -> Void)] = []
