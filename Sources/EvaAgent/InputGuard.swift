// Without this check for Eva's own confirmation popup, a planned click or keystroke could answer
// the question that is meant for the user. Every pointer and keyboard
// action of the agent goes through `GuardedInput`, which asks `ConfirmShield` first.

import AppKit
import EvaAccessibility
import EvaCore
import EvaDesktop
import Foundation

/// Decides whether synthetic input would land on the confirmation popup.
struct ConfirmShield: Sendable {
    struct Popup: Equatable, Sendable {
        var hwnd: Int
        /// `nil` when the popup is registered but its place on screen is unknown.
        var rect: Rect?
    }

    /// The popup that is waiting for the user, if any.
    var popup: @Sendable () -> Popup?
    /// Whether that window receives keyboard input.
    var hasFocus: @Sendable (_ hwnd: Int) -> Bool

    static let live = ConfirmShield(
        popup: {
            let hwnd = confirmDialogHwnd()
            return hwnd == 0 ? nil : Popup(hwnd: hwnd, rect: windowInfo(hwnd)?.rect)
        },
        hasFocus: { hwnd in
            // The popup is a panel that takes keys without activating Eva, so the front window alone can miss it.
            let isKey = {
                MainActor.assumeIsolated { NSApp?.keyWindow?.windowNumber == hwnd }
            }
            return (Thread.isMainThread ? isKey() : DispatchQueue.main.sync(execute: isKey))
                || foregroundWindow()?.hwnd == hwnd
        })

    /// `windows` are the windows the action is aimed at, 0 for none.
    func check(windows: [Int] = [], points: [PixelPoint] = [], keyboard: Bool = false) throws {
        guard let popup = popup() else { return }
        if windows.contains(popup.hwnd) {
            throw EvaError("Blocked: synthetic input cannot target Eva's active Confirm dialog.")
        }
        if !points.isEmpty {
            guard let rect = popup.rect else {
                throw EvaError("Blocked: Eva's Confirm dialog is open and its position is unknown, so pointer input is paused until the user answers it.")
            }
            if let hit = points.first(where: { rect.containsPoint($0.x, $0.y) }) {
                throw EvaError("Blocked: point (\(hit.x),\(hit.y)) is on Eva's active Confirm dialog, which only the user may answer.")
            }
        }
        if keyboard && hasFocus(popup.hwnd) {
            throw EvaError("Blocked: synthetic input paused while Eva's Confirm dialog is awaiting human approval.")
        }
    }
}

/// The calls that send events or move windows. Tests replace them so nothing reaches the desktop.
struct RawInput: Sendable {
    typealias Stop = () -> Bool

    var click: @Sendable (Int, Int, Int, Bool, Bool) throws -> Void = { try mouseClick($0, $1, $2, $3, $4) }
    var hover: @Sendable (Int, Int, Int) throws -> Void = { try hoverPoint($0, $1, $2) }
    var scroll: @Sendable (Int, PixelPoint, String, Int) throws -> Void = { try mouseScroll($0, ($1.x, $1.y), $2, $3) }
    var drag: @Sendable (Int, PixelPoint, PixelPoint, DragOptions, CursorAnimator?, @escaping Stop) throws -> Void = {
        try mouseDragCancellable($0, $1.x, $1.y, $2.x, $2.y, $3, $4, $5)
    }
    var dragDrop: @Sendable (Int, PixelPoint, Int?, PixelPoint, CursorAnimator?) throws -> Void = {
        try mouseDragDropTracked($0, $1.x, $1.y, $2, $3.x, $3.y, $4)
    }
    var draw: @Sendable (Int, [[PixelPoint]], Bool, CursorAnimator?, Bool, Stop) throws -> Int = {
        try drawPaced($0, $1, $2, $3, $4, $5)
    }
    var move: @Sendable (Int, Int, Int, UInt64, EaseCurve, @escaping Stop) throws -> Void = {
        try relativeMove($0, $1, $2, $3, $4, $5)
    }
    var hold: @Sendable (Int, String, UInt64, @escaping Stop) throws -> UInt64 = { try holdKey($0, $1, $2, $3) }
    var hotkey: @Sendable (String) throws -> Void = { try sendHotkey($0) }
    var type: @Sendable (String) throws -> Void = { try typeUnicodeText($0) }
    /// Puts the user's pointer back after the calls inside.
    var batch: @Sendable (() throws -> Void) throws -> Void = { try BatchCursorScope.run($0) }
    var window: @Sendable (Int, WindowAction) throws -> Void = { try manageWindowHwnd($0, $1) }
    var releaseAll: @Sendable () -> Void = { emergencyReleaseAllInputs() }
    /// Where the user's pointer is.
    var pointer: @Sendable () -> PixelPoint? = { cursorPos().map { PixelPoint($0.x, $0.y) } }
}

/// The only way the agent sends input. Every call blocks its thread: use it inside `offload`.
struct GuardedInput: Sendable {
    var raw = RawInput()
    var shield = ConfirmShield.live
    /// Asked last, right before each call that sends something.
    var permit: ActionPermit?

    static let live = GuardedInput()

    func click(_ window: Int, _ at: PixelPoint, right: Bool = false, double: Bool = false) throws {
        try shield.check(windows: [window], points: [at])
        try permit?.check()
        try raw.click(window, at.x, at.y, right, double)
        permit?.note { $0.clicks += 1 }
    }

    /// A failed click or hover is ignored here. A refusal by the shield still stops the action.
    func tryClick(_ window: Int, _ at: PixelPoint) throws {
        try shield.check(windows: [window], points: [at])
        try permit?.check()
        try? raw.click(window, at.x, at.y, false, false)
    }

    func tryHover(_ window: Int, _ at: PixelPoint) throws {
        try shield.check(windows: [window], points: [at])
        try permit?.check()
        try? raw.hover(window, at.x, at.y)
    }

    func scroll(_ window: Int, _ at: PixelPoint, _ direction: String, _ ticks: Int) throws {
        try shield.check(windows: [window], points: [at])
        try permit?.check()
        try raw.scroll(window, at, direction, ticks)
    }

    func drag(
        _ window: Int, _ from: PixelPoint, _ to: PixelPoint, _ opts: DragOptions, _ cursor: CursorAnimator?,
        _ stop: @escaping RawInput.Stop
    ) throws {
        // Modifiers are keystrokes.
        try shield.check(windows: [window], points: [from, to], keyboard: opts.modifiers?.trimmed().isEmpty == false)
        try permit?.check()
        permit?.note { $0.gestures += 1 }
        try releasingOnFailure { try raw.drag(window, from, to, opts, cursor, stop) }
    }

    func dragDrop(_ window: Int, _ from: PixelPoint, _ target: Int?, _ to: PixelPoint, _ cursor: CursorAnimator?) throws {
        try shield.check(windows: [window, target ?? 0], points: [from, to])
        try permit?.check()
        permit?.note { $0.gestures += 1 }
        try raw.dragDrop(window, from, target, to, cursor)
    }

    func draw(
        _ window: Int, _ strokes: [[PixelPoint]], smooth: Bool, _ cursor: CursorAnimator?, browser: Bool,
        _ stop: RawInput.Stop
    ) throws -> Int {
        try shield.check(windows: [window], points: strokes.flatMap { $0 })
        try permit?.check()
        permit?.note { $0.gestures += 1 }
        return try raw.draw(window, strokes, smooth, cursor, browser, stop)
    }

    func move(
        _ window: Int, _ dx: Int, _ dy: Int, _ durationMs: UInt64, _ easing: EaseCurve, _ stop: @escaping RawInput.Stop
    ) throws {
        let end = raw.pointer().map { PixelPoint($0.x + dx, $0.y + dy) }
        try shield.check(windows: [window], points: end.map { [$0] } ?? [])
        try permit?.check()
        try raw.move(window, dx, dy, durationMs, easing, stop)
    }

    func hold(_ window: Int, _ keys: String, _ durationMs: UInt64, _ stop: @escaping RawInput.Stop) throws -> UInt64 {
        try shield.check(windows: [window], keyboard: true)
        try permit?.check()
        permit?.note { $0.keys.append(keys) }
        return try releasingOnFailure { try raw.hold(window, keys, durationMs, stop) }
    }

    func hotkey(_ keys: String) throws {
        try shield.check(keyboard: true)
        try permit?.check()
        try raw.hotkey(keys)
        permit?.note { $0.keys.append(keys) }
    }

    /// The popup can take focus while a long text is typed, so this looks again every 16 characters.
    /// `stop` ends it between those checks. `resume` runs before it goes on after a pause in which the user spoke,
    /// because the keyboard may be somewhere else by then.
    func type(_ text: String, _ stop: RawInput.Stop = { false }, resume: () throws -> Void = {}) throws {
        var rest = text.unicodeScalars[...]
        while !rest.isEmpty {
            if stop() { throw EvaError("Cancelled by user") }
            try shield.check(keyboard: true)
            while try permit?.check() == true { try resume() }
            let part = String(rest.prefix(16))
            try raw.type(part)
            permit?.note { $0.typed += part }
            rest = rest.dropFirst(16)
        }
    }

    func window(_ hwnd: Int, _ action: WindowAction) throws {
        try shield.check(windows: [hwnd])
        try permit?.check()
        try raw.window(hwnd, action)
    }

    /// Brings `hwnd` to the front, if it can, to receive the keys that follow. Checks for the popup first, so
    /// this never takes focus away from it. Does nothing more for 0.
    func tryFocus(_ hwnd: Int) throws {
        try shield.check(windows: [hwnd], keyboard: true)
        if hwnd == 0 { return }
        try permit?.check()
        try? raw.window(hwnd, .focus)
    }

    private func releasingOnFailure<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch {
            raw.releaseAll()
            throw error
        }
    }
}

/// Runs blocking desktop work on its own thread, never on the main thread or the cooperative pool.
///
/// An interrupted action's task is cancelled: work that has not started throws. Work that is running completes, unless it
/// watches `stopped`.
func offload<T>(_ work: @escaping (_ stopped: AtomicFlag) throws -> T) async throws -> T {
    try Task.checkCancellation()
    let stopped = AtomicFlag()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work(stopped) })
            }
        }
    } onCancel: {
        stopped.store(true)
    }
}

func offload<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await offload { _ in try work() }
}

/// The result of async `work` for code that already blocks its own thread. Never call it from an async function.
func blocking<T: Sendable>(_ work: @escaping @Sendable () async -> T) -> T {
    let done = DispatchSemaphore(value: 0), result = Shared<T?>(nil)
    Task.detached {
        let value = await work()
        result.with { $0 = value }
        done.signal()
    }
    done.wait()
    return result.with { $0! }
}
