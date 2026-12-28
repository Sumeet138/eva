// Who has the mouse and keyboard: Eva or the person at the Mac. The person always wins.
import EvaCore
import Foundation

/// Every event Eva posts carries this, so Eva's input can be told from a person's.
public let evaEventStamp: Int64 = 0x4556_4131

/// Starts every error raised because the person took the mouse and keyboard.
public let userTookControlMessage = "The user took control of the mouse and keyboard"

// MARK: - Double Esc

/// Two presses of Esc within a second stop Eva. The first press freezes Eva's input at once, so the
/// stop is not delayed by waiting for the second.
public struct DoubleEsc: Equatable, Sendable {
    public enum Verdict: Equatable, Sendable {
        case none
        /// The first press: Eva sends nothing until the window ends.
        case freeze
        /// The second press.
        case stop
    }

    /// How long after the first press a second one stops Eva.
    public static let windowMs: UInt64 = 1000
    /// Two reports closer than this are the same press, seen by the tap and by the key poll.
    static let samePressMs: UInt64 = 40

    private var firstAt: UInt64?
    private var lastDownAt: UInt64?
    private var isDown = false

    public init() {}

    /// `isRepeat` is the repeat of a held key. `synthetic` is Eva pressing Esc in an app.
    public mutating func keyDown(nowMs: UInt64, isRepeat: Bool = false, synthetic: Bool = false) -> Verdict {
        if synthetic || isRepeat || isDown { return .none }
        isDown = true
        if let last = lastDownAt, nowMs &- last < Self.samePressMs { return .none }
        lastDownAt = nowMs
        if let first = firstAt, nowMs &- first <= Self.windowMs {
            firstAt = nil
            return .stop
        }
        firstAt = nowMs
        return .freeze
    }

    public mutating func keyUp() { isDown = false }

    /// True from the first press until the window ends or the second press arrives.
    public func isFrozen(nowMs: UInt64) -> Bool {
        firstAt.map { nowMs &- $0 <= Self.windowMs } ?? false
    }

    public mutating func reset() { self = DoubleEsc() }
}

// MARK: - Arbiter

/// Decides from the person's input whether Eva may send its own.
public struct InputArbiter: Equatable, Sendable {
    public enum Owner: Equatable, Sendable { case agent, user }

    public enum Action: String, Equatable, Sendable { case click, key, scroll }

    public enum Transition: Equatable, Sendable {
        case none
        case userTookControl(reason: String)
        case agentResumed(reason: String)
    }

    /// Why the person has control, which decides how Eva gets it back.
    private enum Hold: Equatable {
        /// The pointer moved: Eva continues after a quiet moment.
        case movement
        /// A click, key or scroll: Eva waits to be handed control.
        case action(Action)
    }

    /// A bumped desk moves the pointer less than this.
    public static let jitterPoints = 12.0
    public static let jitterWindowMs: UInt64 = 150
    /// Without input for this long after pointer movement, Eva continues.
    public static let quietMs: UInt64 = 700

    private var hold: Hold?
    private var lastUserMs: UInt64 = 0
    private var movedSinceMs: UInt64 = 0
    private var moved = 0.0

    public init() {}

    public var owner: Owner { hold == nil ? .agent : .user }

    /// `exempt` is input meant for Eva itself: on its own windows, or while its Confirm card is open.
    public mutating func mouseMoved(dx: Double, dy: Double, nowMs: UInt64, exempt: Bool = false) -> Transition {
        if exempt { return .none }
        if hold != nil {
            lastUserMs = nowMs
            return .none
        }
        if nowMs &- movedSinceMs > Self.jitterWindowMs {
            movedSinceMs = nowMs
            moved = 0
        }
        moved += (dx * dx + dy * dy).squareRoot()
        guard moved >= Self.jitterPoints else { return .none }
        moved = 0
        hold = .movement
        lastUserMs = nowMs
        return .userTookControl(reason: "pointer moved")
    }

    public mutating func acted(_ action: Action, nowMs: UInt64, exempt: Bool = false) -> Transition {
        if exempt { return .none }
        let had = hold
        hold = .action(action)
        lastUserMs = nowMs
        return had == nil ? .userTookControl(reason: action.rawValue) : .none
    }

    /// The person hands control back.
    public mutating func resume() -> Transition {
        guard hold != nil else { return .none }
        hold = nil
        moved = 0
        return .agentResumed(reason: "handed back")
    }

    /// Ends a hold that pointer movement began, once the pointer has rested.
    public mutating func settle(nowMs: UInt64) -> Transition {
        guard hold == .movement, nowMs &- lastUserMs >= Self.quietMs else { return .none }
        hold = nil
        moved = 0
        return .agentResumed(reason: "pointer at rest")
    }

    /// Whether Eva may send input now, and why not.
    public func mayPost(nowMs: UInt64) -> (allowed: Bool, reason: String) {
        switch hold {
        case nil: return (true, "")
        case .movement:
            return nowMs &- lastUserMs >= Self.quietMs ? (true, "") : (false, "the pointer is moving")
        case .action(let action):
            return (false, "the user's \(action.rawValue) took control until it is handed back")
        }
    }
}

// MARK: - Shared state

/// One input seen from the person, as the event tap reports it.
public enum UserInput: Equatable, Sendable {
    case moved(dx: Double, dy: Double)
    case click
    case scroll
    case key(code: Int64, isRepeat: Bool)
    case keyUp(code: Int64)
    /// The shortcut that opens Eva: pressing it hands control back.
    case handBack
}

/// The arbiter and the Esc recognizer behind one lock. The event tap and the key poll write to it,
/// the input functions and the agent read it. While it is disabled Eva may always send input.
public final class InputOwnership: @unchecked Sendable {
    public static let shared = InputOwnership()

    private static let escape: Int64 = 53

    private let lock = NSLock()
    private var enabled = false
    private var running = false
    private var arbiter = InputArbiter()
    private var esc = DoubleEsc()
    private var observer: (@Sendable (InputArbiter.Transition) -> Void)?

    init() {}

    public static func nowMs() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    public var isEnabled: Bool { lock.withLock { enabled } }

    public func setEnabled(_ on: Bool) {
        lock.withLock {
            enabled = on
            if !on {
                arbiter = InputArbiter()
                esc.reset()
            }
        }
    }

    /// Hears each change of owner, on the thread that caused it.
    public func observe(_ observer: (@Sendable (InputArbiter.Transition) -> Void)?) {
        lock.withLock { self.observer = observer }
    }

    /// A task starts with Eva in control.
    public func beginRun() {
        lock.withLock {
            running = true
            arbiter = InputArbiter()
            esc.reset()
        }
    }

    public func endRun() {
        lock.withLock {
            running = false
            arbiter = InputArbiter()
            esc.reset()
        }
    }

    /// Takes one input of the person's. Returns `.stop` on the second Esc.
    @discardableResult
    public func note(_ input: UserInput, exempt: Bool = false, nowMs: UInt64 = InputOwnership.nowMs()) -> DoubleEsc.Verdict {
        var verdict = DoubleEsc.Verdict.none
        var change = InputArbiter.Transition.none
        let hears: (@Sendable (InputArbiter.Transition) -> Void)? = lock.withLock {
            guard enabled, running else { return nil }
            switch input {
            case .moved(let dx, let dy): change = arbiter.mouseMoved(dx: dx, dy: dy, nowMs: nowMs, exempt: exempt)
            case .click: change = arbiter.acted(.click, nowMs: nowMs, exempt: exempt)
            case .scroll: change = arbiter.acted(.scroll, nowMs: nowMs, exempt: exempt)
            case .key(let code, let isRepeat):
                if code == Self.escape { verdict = esc.keyDown(nowMs: nowMs, isRepeat: isRepeat) }
                if !isRepeat { change = arbiter.acted(.key, nowMs: nowMs, exempt: exempt) }
            case .keyUp(let code):
                if code == Self.escape { esc.keyUp() }
            case .handBack: change = arbiter.resume()
            }
            return observer
        }
        if change != .none { hears?(change) }
        return verdict
    }

    /// The key poll's look at Esc, for when the tap cannot see keys. It cannot tell who pressed the key,
    /// so `synthetic` says whether Eva is pressing it.
    public func escapePolled(down: Bool, synthetic: Bool, nowMs: UInt64 = InputOwnership.nowMs()) -> DoubleEsc.Verdict {
        lock.withLock {
            guard enabled, running else { return .none }
            if !down {
                esc.keyUp()
                return .none
            }
            return esc.keyDown(nowMs: nowMs, synthetic: synthetic)
        }
    }

    /// The person hands control back to Eva.
    public func resume() { note(.handBack) }

    /// Whether Eva may send input now. Always true while disabled or between tasks.
    public func mayPost(nowMs: UInt64 = InputOwnership.nowMs()) -> (allowed: Bool, reason: String) {
        var change = InputArbiter.Transition.none
        let (answer, hears): ((Bool, String), (@Sendable (InputArbiter.Transition) -> Void)?) = lock.withLock {
            guard enabled, running else { return ((true, ""), nil) }
            if esc.isFrozen(nowMs: nowMs) { return ((false, "Esc was pressed"), nil) }
            change = arbiter.settle(nowMs: nowMs)
            let verdict = arbiter.mayPost(nowMs: nowMs)
            return ((verdict.allowed, verdict.reason), observer)
        }
        if change != .none { hears?(change) }
        return answer
    }
}

/// Refuses new input while the person has the mouse and keyboard. Releases never come through here,
/// so a held key or button is always let go.
func requireControl() throws {
    let (allowed, reason) = InputOwnership.shared.mayPost()
    if !allowed { throw EvaError("\(userTookControlMessage): \(reason). Eva sent nothing further.") }
}

/// True when a single Esc should stop Eva. With takeover on, only two presses do.
public func escapeRequestsStop() -> Bool {
    !InputOwnership.shared.isEnabled && !isSyntheticEscapeActive() && escapeDown()
}
