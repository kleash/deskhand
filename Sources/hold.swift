import AppKit

// One flow owns one hold. AppKit builds events on the calling thread. A separate
// queue can post the prepared release even while stdin, capture or Vision is blocked.
final class FlowHold {
    private let window: BackgroundWindow
    private let queue = DispatchQueue(label: "deskhand.hold")
    private let timer: DispatchSourceTimer
    private var signals: [(Int32, sig_t?, DispatchSourceSignal)] = []
    private var deadline = DispatchTime.distantFuture
    private var release: CGEvent?
    private var expired = false
    private var last: CGPoint

    init(_ window: BackgroundWindow, at point: CGPoint) {
        self.window = window
        last = point
        timer = DispatchSource.makeTimerSource(queue: queue)
        let cli = !mcpMode
        timer.setEventHandler { [weak self] in
            guard let self, self.release != nil, DispatchTime.now() >= self.deadline else { return }
            self.expired = true
            self.lift()
            if cli {
                FileHandle.standardError.write(Data("hold released after 2 seconds without a new step\n".utf8))
                _exit(1)
            }
        }
        timer.resume()
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGPIPE, SIGQUIT] {
            let previous = signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler { [weak self] in
                self?.lift()
                _exit(128 + sig)
            }
            source.resume()
            signals.append((sig, previous, source))
        }
    }

    // Only the serial queue reads or consumes the release. An interrupt cannot
    // interleave between posting a drag and updating the point for mouse-up.
    private func lift() {
        guard let event = release else { return }
        release = nil
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        event.postToPid(window.pid)
    }

    func finish() {
        queue.sync {
            lift()
            timer.cancel()
            for (sig, previous, source) in signals {
                source.cancel()
                signal(sig, previous)
            }
        }
    }

    func check() throws {
        if queue.sync(execute: { expired }) { throw Fail("hold released after 2 seconds without a new step") }
    }

    func renew() throws {
        try queue.sync {
            guard !expired, DispatchTime.now() < deadline else { throw Fail("hold expired") }
            deadline = .now() + .seconds(2)
            timer.schedule(deadline: deadline)
        }
    }

    private func send(_ type: CGEventType, at point: CGPoint) throws {
        let up = try window.event(.leftMouseUp, at: point)
        let event = try window.event(type, at: point)
        try queue.sync {
            guard !expired, DispatchTime.now() < deadline else { throw Fail("hold expired") }
            release = up
            event.postToPid(window.pid)
        }
        last = point
        usleep(20_000) // Leave a full 60 Hz frame between steering events.
    }

    func down() throws {
        try window.post(.mouseMoved, at: last)
        try renew()
        try send(.leftMouseDown, at: last)
    }

    func move(to point: CGPoint, interactive: Bool) throws {
        let start = last
        let dx = point.x-start.x, dy = point.y-start.y
        // Bound live steering to a midpoint and endpoint. Fixed paths still glide in small increments.
        let steps = min(interactive ? 2 : 30, max(1, Int(ceil(hypot(dx, dy)/5))))
        for i in 1...steps {
            let t = CGFloat(i)/CGFloat(steps)
            try send(.leftMouseDragged, at: CGPoint(x: start.x+dx*t, y: start.y+dy*t))
        }
    }
}
