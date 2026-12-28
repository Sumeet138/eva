import ApplicationServices
import EvaCore
import Foundation

/// Subscribe-before-dispatch screen-revision signal.
/// Callers subscribe before dispatching an action, inspect once after dispatch, and wake on
/// the exact revision bump when a relevant foreground/focus/DOM transition is seen.
/// Share one instance.
public final class UiaChangeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private var nextWaiter: UInt64 = 0
    private var waiters: [UInt64: CheckedContinuation<UInt64, Error>] = [:]

    public init() {}

    public var current: UInt64 { lock.withLock { revision } }

    public func subscribe() -> UiaChangeReceiver { UiaChangeReceiver(self, seen: current) }

    @discardableResult
    public func notifyChange() -> UInt64 {
        let (next, waiting) = lock.withLock {
            revision += 1
            defer { waiters.removeAll() }
            return (revision, waiters.values)
        }
        for w in waiting { w.resume(returning: next) }
        return next
    }

    /// The first revision after `seen`.
    fileprivate func change(after seen: UInt64) async throws -> UInt64 {
        let id = lock.withLock { () -> UInt64 in
            nextWaiter += 1
            return nextWaiter
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready: Result<UInt64, Error>? = lock.withLock {
                    if revision != seen { return .success(revision) }
                    // A cancel after this check waits for the lock and then finds the waiter.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters[id] = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            lock.withLock { waiters.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }
}

/// Sees the latest value only. Use from one task at a time.
public final class UiaChangeReceiver: @unchecked Sendable {
    private let signal: UiaChangeSignal
    private let lock = NSLock()
    private var seen: UInt64

    fileprivate init(_ signal: UiaChangeSignal, seen: UInt64) {
        self.signal = signal
        self.seen = seen
    }

    /// The latest revision, without marking it as seen (`*rx.borrow()`).
    public var current: UInt64 { signal.current }

    /// Returns at once if the revision moved since the last call, else waits for the next bump.
    /// Throws only `CancellationError`.
    @discardableResult
    public func changed() async throws -> UInt64 {
        let next = try await signal.change(after: lock.withLock { seen })
        lock.withLock { seen = next }
        return next
    }
}

/// Real-time screen-change watcher. It reads the screen ONLY while an agent task is running.
/// Releasing it stops the watcher.
public final class UiaEventWatcher: Sendable {
    /// Turns live DOM-change steering on and off.
    public let activeFlag = AtomicFlag()
    public let changeSignal = UiaChangeSignal()
    private let poller: DispatchSourceTimer
    private let debouncer: Task<Void, Never>

    public static func start(uia: UiaEngine, hub: SteeringHub, debounceMs: UInt64) -> UiaEventWatcher {
        UiaEventWatcher(uia: uia, hub: hub, debounceMs: debounceMs)
    }

    private init(uia: UiaEngine, hub: SteeringHub, debounceMs: UInt64) {
        let focus = FocusPoller()
        // Holds at most the newest signal: a burst needs one snapshot.
        let (signals, continuation) = AsyncStream.makeStream(of: UInt64.self, bufferingPolicy: .bufferingNewest(1))
        poller = Self.startPolling(focus, active: activeFlag, into: continuation)
        debouncer = Self.startDebouncer(
            signals, focus: focus, uia: uia, hub: hub, active: activeFlag, signal: changeSignal,
            debounce: .milliseconds(Int(min(max(debounceMs, 80), 350))))
    }

    deinit {
        activeFlag.store(false)
        poller.cancel()
        debouncer.cancel()
    }

    /// Enable or disable live DOM-change steering.
    public func setTaskActive(_ active: Bool) { activeFlag.store(active) }

    /// Polls focus while a task runs. Observers would need a run loop per watched app.
    private static func startPolling(
        _ focus: FocusPoller, active: AtomicFlag, into signals: AsyncStream<UInt64>.Continuation
    ) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "eva-focus-watcher", qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(120), repeating: .milliseconds(120), leeway: .milliseconds(20))
        timer.setEventHandler {
            if !active.load() || !AX.trusted() {
                focus.reset()
            } else if let count = focus.poll() {
                signals.yield(count)
            }
        }
        timer.setCancelHandler { signals.finish() }
        timer.resume()
        return timer
    }

    /// Turns bursts of focus signals into structural snapshot diffs on the steering hub.
    private static func startDebouncer(
        _ signals: AsyncStream<UInt64>, focus: FocusPoller, uia: UiaEngine, hub: SteeringHub, active: AtomicFlag,
        signal: UiaChangeSignal, debounce: Duration
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            var last: UiSnapshot?
            var handled: UInt64 = 0
            for await count in signals where count > handled {
                // Wake subscribe-before-dispatch waiters immediately.
                signal.notifyChange()
                if !active.load() {
                    last = nil
                    continue
                }
                // Coalesce the burst: signals up to here are covered by the snapshot below.
                try? await Task.sleep(for: debounce)
                handled = focus.signalCount
                if Task.isCancelled { return }
                if !active.load() { continue }

                // Take a bounded foreground snapshot and emit only meaningful structural diffs
                // (ignore our own Companion UI updates so we never self-steer!).
                guard let snap = try? await uia.captureForeground(maxNodes: 55, observeOnly: true),
                      !isSelfProcess(snap.window.processName)
                else { continue }
                if snap.isExcludedWindow {
                    last = nil
                    continue
                }
                let diff = last.flatMap { snap.diff(from: $0) }
                last = snap
                if let diff {
                    signal.notifyChange()
                    hub.send(.domChange(diff))
                }
            }
        }
    }
}

/// Notices when the focused window or control changes. `poll` and `reset` run on the timer queue only.
private final class FocusPoller: @unchecked Sendable {
    private var lastWindow: (pid: pid_t, window: Int?)?
    private var lastFocus: AXUIElement?
    private let lock = NSLock()
    private var count: UInt64 = 0

    /// Changes seen so far.
    var signalCount: UInt64 { lock.withLock { count } }

    func reset() {
        lastWindow = nil
        lastFocus = nil
    }

    /// The new count when something changed since the last poll.
    func poll() -> UInt64? {
        guard let pid = AX.focusedAppPid(), pid != getpid() else { return nil }
        let app = AX.app(pid)
        let window = AX.element(app, "AXFocusedWindow").flatMap(AX.windowId)
        let focus = AX.element(app, "AXFocusedUIElement")
        let changed = lastWindow.map { $0 != (pid, window) || lastFocus != focus } ?? false
        lastWindow = (pid, window)
        lastFocus = focus
        guard changed else { return nil }
        return lock.withLock {
            count += 1
            return count
        }
    }
}
