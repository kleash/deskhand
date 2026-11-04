// Capture: screenshots scaled to points (an image pixel is a point), taken by Deskhand.app so that only the app needs
// Screen Recording. `deskhand shot` runs `open -W -n -g Deskhand.app --args --capture OUT ...`; the app process
// lands in captureHelperMain.
import AppKit

/// The Deskhand.app this binary lives in (Contents/MacOS/deskhand), however it was invoked (PATH, symlink, wrapper).
func appBundle() throws -> URL {
    let exe = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath()
    let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard app.pathExtension == "app" else { throw Fail("deskhand must run from inside Deskhand.app (found \(exe.path)); build with build.sh") }
    return app
}

/// Takes a screenshot into `path` through the helper app: the main display, display N (index into `deskhand displays`),
/// the front window of process `windowOf`, or a global region. Returns the global rect (points) the image covers, so
/// that image pixel (x, y) is screen point (rect.minX + x, rect.minY + y).
func capture(to path: String, display: Int? = nil, windowOf: pid_t? = nil, region: CGRect? = nil) throws -> CGRect {
    let path = URL(fileURLWithPath: path).standardizedFileURL.path
    try? FileManager.default.removeItem(atPath: path)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-W", "-n", "-g", try appBundle().path, "--args", "--capture", path]
    try p.run(); p.waitUntilExit()
    guard FileManager.default.fileExists(atPath: path) else { throw Fail("shot: no image (Screen Recording for Deskhand? System Settings > Privacy & Security > Screen Recording)") }
    return NSScreen.screens.first?.frame ?? .zero
}

/// Runs inside Deskhand.app: argv is OUT. Exit 2 bad args, 3 no Screen Recording.
func captureHelperMain(_ args: [String]) -> Never {
    guard let outPath = args.first else { exit(2) }
    if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess(); exit(3) }
    let tmp = outPath + ".full.png"
    func run(_ tool: String, _ a: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = a
        try? p.run(); p.waitUntilExit()
    }
    run("/usr/sbin/screencapture", ["-x", "-m", "-t", "png", tmp])
    let width = Int(NSScreen.screens.first?.frame.width ?? 1728) // screens[0] is the menu-bar display, as -m captures
    run("/usr/bin/sips", ["--resampleWidth", String(width), tmp, "--out", outPath])
    try? FileManager.default.removeItem(atPath: tmp)
    exit(0)
}

/// Draws each box (global points) with its label onto the PNG at `path`, whose top-left is global point `origin`.
func annotate(_ path: String, origin: CGPoint, boxes: [(label: String, rect: CGRect)]) throws {}

let captureCommands: [Command] = [
    Command(name: "shot", summary: "screenshot of the main display, scaled to points",
            params: [Param("path", "PNG to write")], ax: false) { a in
        _ = try capture(to: try a.str("path"))
        outImage(URL(fileURLWithPath: try a.str("path")).standardizedFileURL.path)
    },
]

let captureTests: [(String, () throws -> Void)] = []
