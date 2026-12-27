// One window per flow. Reuse a ScreenCaptureKit filter when the host already has
// permission. Otherwise use Deskhand.app's existing Screen Recording grant.
import AppKit
import ScreenCaptureKit

private func captureResult<T>(_ start: (@escaping (T?, Error?) -> Void) -> Void) throws -> T {
    var result: Result<T, Error>?
    let done = DispatchSemaphore(value: 0)
    start { value, error in
        if let value { result = .success(value) }
        else { result = .failure(error ?? Fail("empty window capture")) }
        done.signal()
    }
    guard done.wait(timeout: .now() + 5) == .success, let result else { throw Fail("window capture timed out") }
    return try result.get()
}

func frameReader(_ window: BackgroundWindow) throws -> () throws -> CGImage {
    if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess() {
        let shareable: SCShareableContent = try captureResult {
            SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true, completionHandler: $0)
        }
        guard let w = shareable.windows.first(where: {
            $0.windowID == window.id && $0.owningApplication?.processID == window.pid
        }) else { throw Fail("window unavailable for capture") }
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.width = Int((window.bounds.width * CGFloat(filter.pointPixelScale)).rounded())
        config.height = Int((window.bounds.height * CGFloat(filter.pointPixelScale)).rounded())
        return {
            try captureResult { SCScreenshotManager.captureImage(contentFilter: filter, configuration: config, completionHandler: $0) }
        }
    }
    return {
        let path = NSTemporaryDirectory() + "deskhand-flow-\(UUID().uuidString).png"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let r = try runHelper([path, "0", "-o", "-l", String(window.id)])
        if r.code == 3 { throw Fail(String(format: screenRecordingMessage, try appBundle().path)) }
        guard r.code == 0, let data = FileManager.default.contents(atPath: path), let image = NSBitmapImageRep(data: data)?.cgImage else {
            throw Fail("flow capture: \(r.message)")
        }
        return image
    }
}

/// One top-left coordinate space for capture, OCR, matching and input, regardless of display scale.
struct FrameSpace {
    let bounds: CGRect, size: CGSize
    init(_ window: CGRect, phone: Bool) throws {
        if phone {
            // The title strip stays fixed when the phone is resized.
            let content = CGRect(x: window.minX, y: window.minY + 38, width: window.width, height: window.height - 38)
            guard window.height > 38, content.width > 0, abs(content.height / content.width - 1304.0 / 624) < 0.02 else {
                throw Fail("flow --phone: unexpected portrait geometry. Use full window coordinates instead")
            }
            bounds = content
            size = CGSize(width: 624, height: 1304)
        } else {
            bounds = window
            size = CGSize(width: window.width.rounded(), height: window.height.rounded())
        }
    }
    var area: CGRect { CGRect(origin: .zero, size: size) }
    func global(_ local: CGPoint) throws -> CGPoint {
        guard area.contains(local) else { throw Fail("point outside frame \(rect(area))") }
        return CGPoint(x: bounds.minX + local.x * bounds.width / size.width,
                       y: bounds.minY + local.y * bounds.height / size.height)
    }
    func render(_ image: CGImage, window: CGRect, fullResolution: Bool = false) throws -> CGImage {
        let cut = ((bounds.minY - window.minY) * CGFloat(image.height) / window.height).rounded()
        guard abs(CGFloat(image.width) / window.width - CGFloat(image.height) / window.height) < 0.02,
              let crop = image.cropping(to: CGRect(x: 0, y: cut, width: CGFloat(image.width), height: CGFloat(image.height) - cut))
        else { throw Fail("captured window size changed") }
        if fullResolution || (crop.width == Int(size.width) && crop.height == Int(size.height)) { return crop }
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Fail("cannot allocate frame") }
        ctx.draw(crop, in: area)
        guard let scaled = ctx.makeImage() else { throw Fail("cannot scale frame") }
        return scaled
    }
}

/// Compare small controls in the same frame grid. Never widen the search to unrelated parts of the window.
struct FramePixels {
    let width: Int, height: Int, bytes: [UInt8]
    init(_ image: CGImage) throws {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 4*w,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { throw Fail("cannot read frame") }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        width = w; height = h
        bytes = Array(UnsafeRawBufferPointer(start: data, count: 4*w*h))
    }

    func changed(from previous: FramePixels) -> Bool {
        guard width == previous.width, height == previous.height else { return false }
        var changed = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            if abs(Int(bytes[i]) - Int(previous.bytes[i])) + abs(Int(bytes[i+1]) - Int(previous.bytes[i+1]))
                + abs(Int(bytes[i+2]) - Int(previous.bytes[i+2])) > 90 { changed += 1 }
            if changed >= max(8, width*height/10_000) { return true }
        }
        return false
    }

    func locate(_ patch: FramePixels, near origin: CGPoint) throws -> CGPoint {
        let w = patch.width, h = patch.height
        guard w <= width, h <= height, (0...CGFloat(width-w)).contains(origin.x),
              (0...CGFloat(height-h)).contains(origin.y) else { throw Fail("patch exceeds frame") }
        let x = Int(origin.x), y = Int(origin.y)
        let channels = (0..<3).map { c in
            stride(from: c, to: patch.bytes.count, by: 4).map { Int(patch.bytes[$0]) }
        }
        guard channels.contains(where: { $0.max()! - $0.min()! >= 48 }) else { throw Fail("reference region has too little contrast") }
        // A nearly blank reference must never match a plain background just because most pixels agree.
        var deviation = 0
        for channel in channels {
            let mean = channel.reduce(0, +) / channel.count
            for value in channel { deviation += abs(value - mean) }
        }
        guard deviation >= 6 * 3 * w * h else { throw Fail("reference region has too little detail") }
        let limit = min(12 * 3 * w * h, deviation / 3)
        var hits: [(point: CGPoint, error: Int)] = []
        for j in max(0,y-24)...min(height-h,y+24) {
            candidate: for i in max(0,x-24)...min(width-w,x+24) {
                var total = 0
                for row in 0..<h {
                    let base = ((row+j)*width+i)*4
                    for col in 0..<w {
                        let at = base+col*4, ref = (row*w+col)*4
                        for c in 0..<3 { total += abs(Int(bytes[at+c])-Int(patch.bytes[ref+c])) }
                    }
                    if total > limit { continue candidate }
                }
                hits.append((CGPoint(x: i, y: j), total))
            }
        }
        guard let best = hits.min(by: { $0.error < $1.error }) else { throw Fail("image target missing") }
        if hits.contains(where: { $0.error <= best.error + 3*w*h*3 &&
            (abs($0.point.x-best.point.x) > 3 || abs($0.point.y-best.point.y) > 3) }) {
            throw Fail("image target ambiguous")
        }
        return CGPoint(x: best.point.x + CGFloat(w)/2, y: best.point.y + CGFloat(h)/2)
    }
}
