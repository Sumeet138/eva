// Stopping a task: from the notch, the menu and, always, the Esc key.
import EvaCore
import EvaDesktop
import Foundation

/// Decides which looks at the Esc key mean "stop". One press stops once.
struct EscStop {
    private var used = false

    /// `synthetic` is true while Eva itself presses Esc in an app. A key that is still held after that,
    /// or when a task starts, counts: the user is asking for a stop.
    mutating func poll(running: Bool, escDown: Bool, synthetic: Bool) -> Bool {
        guard escDown else {
            used = false
            return false
        }
        guard running, !synthetic, !used else { return false }
        used = true
        return true
    }
}

/// Everything a stop does, in order. Runs on any thread, so a busy main thread cannot delay it.
final class StopSequence: @unchecked Sendable {
    struct Steps: Sendable {
        var isRunning: @Sendable () -> Bool
        var releaseInputs: @Sendable () -> Void
        /// Also closes an open confirmation card, which watches the hub.
        var cancel: @Sendable () -> Void
        var stopListening: @Sendable () -> Void
        var clearLens: @Sendable () -> Void
        var setStatus: @Sendable (String) -> Void
    }

    private let steps: Steps
    private let lock = NSLock()
    private var last: Date?

    init(_ steps: Steps) { self.steps = steps }

    /// Words heard before this moment must not start another task.
    var lastStop: Date? { lock.withLock { last } }

    func perform() {
        lock.withLock { last = Date() }
        let running = steps.isRunning()
        steps.releaseInputs()
        steps.cancel()
        steps.stopListening()
        steps.clearLens()
        if running { steps.setStatus("Stopping…") }
    }
}

/// Looks at the Esc key between `begin` and `end` only, on its own thread.
final class EscMonitor: @unchecked Sendable {
    /// Short enough to catch a quick tap.
    private static let interval = DispatchTimeInterval.milliseconds(16)

    private let queue = DispatchQueue(label: "eva-esc-stop", qos: .userInteractive)
    private let isRunning: @Sendable () -> Bool
    private let onStop: @Sendable () -> Void
    /// Two presses stop, and the user's input pauses Eva. Off: one press stops.
    private let takeover: Bool
    /// Used on `queue` only.
    private var timer: DispatchSourceTimer?

    init(takeover: Bool = false, isRunning: @escaping @Sendable () -> Bool, onStop: @escaping @Sendable () -> Void) {
        self.takeover = takeover
        self.isRunning = isRunning
        self.onStop = onStop
    }

    func begin() {
        // Before the task's first input, so it starts with Eva in control.
        if takeover { InputOwnership.shared.beginRun() }
        queue.async { [self] in
            guard timer == nil else { return }
            var esc = EscStop()
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.schedule(deadline: .now(), repeating: Self.interval, leeway: .milliseconds(2))
            timer.setEventHandler { [isRunning, onStop, takeover] in
                let (down, synthetic) = (escapeDown(), isSyntheticEscapeActive())
                if takeover {
                    // The event tap reports the same presses. This look still works in a password
                    // field, where the tap sees no keys.
                    if InputOwnership.shared.escapePolled(down: down, synthetic: synthetic) == .stop { onStop() }
                } else if esc.poll(running: isRunning(), escDown: down, synthetic: synthetic) {
                    onStop()
                }
            }
            timer.resume()
            self.timer = timer
        }
    }

    func end() {
        if takeover { InputOwnership.shared.endRun() }
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }
}
