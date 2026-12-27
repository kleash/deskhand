// Track a colored object inside a caller-selected rectangle. No OCR, disk I/O or input during sampling.
import Foundation
import CoreGraphics

struct MotionTarget {
    let region: CGRect
    let rgb: Int, tolerance: Int, lead: Double

    init(_ spec: String, in area: CGRect) throws {
        let parts = spec.components(separatedBy: ":")
        let bad = Fail("expected X,Y,W,H:RRGGBB[,tolerance[,leadMs]] within the frame (tolerance 0–96, extra lead 0–200 ms)")
        guard parts.count == 2 else { throw bad }
        let box = parts[0].components(separatedBy: ",").map { Int32($0).map(Int.init) }
        let args = parts[1].components(separatedBy: ",")
        guard box.count == 4, let x = box[0], let y = box[1], let w = box[2], let h = box[3],
              w >= 12, h >= 12, w*h <= 4_000_000, args.count <= 3,
              args[0].count == 6, args[0].allSatisfy(\.isHexDigit), let color = Int(args[0], radix: 16),
              let tol = Int(args.count > 1 ? args[1] : "45"), (0...96).contains(tol),
              let ms = Int(args.count > 2 ? args[2] : "0"), (0...200).contains(ms) else { throw bad }
        region = CGRect(x: x, y: y, width: w, height: h)
        guard area.contains(region) else { throw bad }
        rgb = color; tolerance = tol; lead = Double(ms)/1000
    }

    // Coalesce small gaps in an animated sprite without joining distant matching controls.
    func objects(in frame: FramePixels) -> [MotionObject] {
        let x0 = Int(region.minX), x1 = Int(region.maxX), y0 = Int(region.minY), y1 = Int(region.maxY)
        guard x0 >= 0, y0 >= 0, x1 <= frame.width, y1 <= frame.height else { return [] }
        let cell = 6, stride = (x1-x0+cell-1)/cell + 2
        struct Cell { var n = 0, x = 0, y = 0 }
        var cells = [Cell](repeating: Cell(), count: stride*((y1-y0+cell-1)/cell+2))
        let r = rgb >> 16, g = (rgb >> 8) & 255, b = rgb & 255
        for y in y0..<y1 {
            let row = ((y-y0)/cell+1)*stride + 1
            for x in x0..<x1 {
                let p = (y*frame.width+x)*4
                if abs(Int(frame.bytes[p])-r) <= tolerance && abs(Int(frame.bytes[p+1])-g) <= tolerance &&
                    abs(Int(frame.bytes[p+2])-b) <= tolerance && frame.bytes[p+3] >= 240 {
                    let i = row+(x-x0)/cell
                    cells[i].n += 1; cells[i].x += x; cells[i].y += y
                }
            }
        }
        let offsets = [-stride-1,-stride,-stride+1,-1,1,stride-1,stride,stride+1]
        var objects: [MotionObject] = []
        for i in cells.indices where cells[i].n > 0 {
            var stack = [i], sum = Cell(), clipped = false
            while let j = stack.popLast() {
                let c = cells[j]
                if c.n == 0 { continue }
                cells[j].n = 0
                sum.n += c.n; sum.x += c.x; sum.y += c.y
                let x = (j%stride-1)*cell, y = (j/stride-1)*cell
                if x == 0 || y == 0 || x+cell >= x1-x0 || y+cell >= y1-y0 { clipped = true }
                for k in offsets where cells[j+k].n > 0 { stack.append(j+k) }
            }
            if !clipped && (96...24_000).contains(sum.n) {
                objects.append(MotionObject(point: CGPoint(x: Double(sum.x)/Double(sum.n)+0.5,
                                                           y: Double(sum.y)/Double(sum.n)+0.5), count: sum.n))
            }
        }
        return objects
    }
}

struct MotionObject {
    let point: CGPoint
    let count: Int
    func distance(_ other: MotionObject) -> Double { hypot(point.x-other.point.x, point.y-other.point.y) }
}

struct MotionSample {
    let time: Double
    let objects: [MotionObject]

    func nearest(_ obj: MotionObject) -> MotionObject? {
        objects.filter { max($0.count,obj.count) <= 2*min($0.count,obj.count) }
            .min { $0.distance(obj) < $1.distance(obj) }
    }
}

struct MotionTrack {
    let latest: CGPoint, velocity: CGPoint, time: Double, duration: Double
    func aim(_ target: MotionTarget, now: Double) -> CGPoint? {
        // clickAt sends a mouse move first, then down and up 15 ms apart.
        let age = now-time, horizon = age + 0.023 + target.lead
        let point = CGPoint(x: latest.x+velocity.x*horizon, y: latest.y+velocity.y*horizon)
        guard age >= 0, age <= 0.16, horizon <= duration, target.region.insetBy(dx: 3, dy: 3).contains(point)
        else { return nil }
        return point
    }

    static func find(_ samples: [MotionSample]) throws -> MotionTrack? {
        guard samples.count >= 3, let a = samples.first, let c = samples.last,
              samples.allSatisfy({ (1...64).contains($0.objects.count) }) else { return nil }
        let dt = c.time-a.time
        guard dt >= 0.15, dt <= 0.65 else { return nil }
        var result: MotionTrack?
        candidate: for last in c.objects {
            var path = [last]
            for i in (1..<samples.count).reversed() {
                let next = path.last!
                guard let obj = samples[i-1].nearest(next), samples[i].nearest(obj)?.point == next.point,
                      obj.distance(next) <= 80 else { continue candidate }
                path.append(obj)
            }
            let first = path.last!, travel = last.distance(first)
            guard travel >= 5, travel/dt <= 800, last.distance(path[1]) >= 0.5 else { continue }
            let v = CGPoint(x: (last.point.x-first.point.x)/dt, y: (last.point.y-first.point.y)/dt)
            for (sample, obj) in zip(samples, path.reversed()) {
                let error = hypot(obj.point.x-first.point.x-v.x*(sample.time-a.time),
                                  obj.point.y-first.point.y-v.y*(sample.time-a.time))
                guard error <= max(1.5, travel*0.14) else { continue candidate }
            }
            guard result == nil else { throw Fail("multiple moving targets. Narrow the search rectangle") }
            result = MotionTrack(latest: last.point, velocity: v, time: c.time, duration: dt)
        }
        return result
    }
}

func followMotion(_ target: MotionTarget, timeout: Double, frame: () throws -> CGImage,
                  checkWindow: () throws -> Void, act: (CGPoint) throws -> Void) throws {
    func now() -> Double { ProcessInfo.processInfo.systemUptime }
    let deadline = now() + timeout
    var samples: [MotionSample] = []
    while now() < deadline {
        let start = now()
        let sample = try autoreleasepool { () throws -> MotionSample in
            let image = try frame()
            let timestamp = (start+now())/2
            return MotionSample(time: timestamp, objects: target.objects(in: try FramePixels(image)))
        }
        // Keep a longer baseline for slower targets. Require a match in every frame.
        samples.append(sample)
        while samples.count > 5 || sample.time-samples[0].time > 0.65 { samples.removeFirst() }
        if sample.objects.isEmpty { samples.removeAll() }
        if let track = try MotionTrack.find(samples) {
            try checkWindow()
            if now() < deadline, let point = track.aim(target, now: now()) {
                try act(point)
                out("observed \(Int(track.latest.x)),\(Int(track.latest.y)) velocity \(Int(track.velocity.x)),\(Int(track.velocity.y)) px/s")
                return
            }
        }
        let delay = min(start+0.10, deadline)-now()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
    }
    throw Fail("no stable moving target inside the rectangle before timeout")
}

let motionTests: [(String, () throws -> Void)] = [
    ("motion region and color detection", {
        let area = CGRect(x: 0, y: 0, width: 100, height: 100)
        for bad in ["-1,0,50,50:FFFF00", "0,0,101,100:000000", "0,0,50,50:invalid",
                    "0,0,50,50:FF0000,97", "0,0,50,50:FF0000,50,210"] {
            try check((try? MotionTarget(bad, in: area)) == nil, bad)
        }
        let target = try MotionTarget("0,0,100,100:FF0000,80", in: area)
        guard let ctx = CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Fail("test context") }
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 20, y: 60, width: 20, height: 20))
        ctx.fill(CGRect(x: 65, y: 70, width: 6, height: 6)) // noise
        ctx.fill(CGRect(x: 0, y: 10, width: 20, height: 20)) // clipped
        let blobs = try target.objects(in: FramePixels(ctx.makeImage()!))
        try check(blobs.count == 1 && blobs[0].point == CGPoint(x: 30, y: 30), "color center in image coordinates")
    }),
    ("moving target prediction and rejection", {
        func path(_ positions: [Int], duplicate: Bool = false) -> [MotionSample] {
            positions.enumerated().map { i,x in
                let points = x < 0 ? [] : (duplicate ? [x, x+50] : [x])
                return MotionSample(time: Double(i)*0.1, objects: points.map { MotionObject(point: CGPoint(x: $0, y: 30), count: 300) })
            }
        }
        let target = try MotionTarget("0,0,100,100:FF0000,70,50", in: CGRect(x: 0, y: 0, width: 100, height: 100))
        let track = try MotionTrack.find(path([20,30,40]))
        try check(abs((track?.aim(target, now: 0.227)?.x ?? 0)-50) < 0.01, "latency compensation")
        try check(track?.aim(target, now: 0.5) == nil, "stale frame")
        try check(try MotionTrack.find(path([75,85,95]))?.aim(target, now: 0.21) == nil, "would leave region")
        try check(try MotionTrack.find(path([20,22,23,25,26])) != nil, "slow motion")
        for xs in [[10,10,10], [10,40,20], [10,20,-1,40,50], [0,95,190]] {
            try check(try MotionTrack.find(path(xs)) == nil, "stationary, reversing, missing or jumping")
        }
        do {
            _ = try MotionTrack.find(path([10,20,30], duplicate: true))
        } catch { return }
        throw Fail("ambiguous movement accepted")
    }),
]
