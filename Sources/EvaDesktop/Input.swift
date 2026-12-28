import EvaAccessibility
import EvaCore
import Foundation

// MARK: - Shared state

final class InputState: @unchecked Sendable {
    let lock = NSLock()
    var syntheticPointerActive = false
    var syntheticEscapeUntilMs: UInt64 = 0
    var confirmDialog = 0
    /// `(depth, saved pointer)` of the surrounding cursor-preserving batch.
    var batch: (depth: Int, point: PixelPoint?)?
    /// Every key and mouse button currently held by Eva, so emergency Stop, Esc, focus loss,
    /// timeout, or errors can release ALL physical inputs at once.
    var heldKeys: [UInt16] = []
    var heldButtons: [MouseButton] = []

    static let shared = InputState()

    func with<T>(_ body: (InputState) -> T) -> T { lock.withLock { body(self) } }
}

func trackKeyDown(_ key: UInt16) {
    InputState.shared.with { if !$0.heldKeys.contains(key) { $0.heldKeys.append(key) } }
}

func untrackKey(_ key: UInt16) {
    InputState.shared.with { $0.heldKeys.removeAll { $0 == key } }
}

func trackButtonDown(_ button: MouseButton) {
    InputState.shared.with { if !$0.heldButtons.contains(button) { $0.heldButtons.append(button) } }
}

func untrackButton(_ button: MouseButton) {
    InputState.shared.with { $0.heldButtons.removeAll { $0 == button } }
}

/// Returns the keys and mouse buttons currently tracked as pressed by Eva.
public func heldInputsCount() -> (keys: Int, buttons: Int) {
    InputState.shared.with { ($0.heldKeys.count, $0.heldButtons.count) }
}

/// Registers or clears the active native Confirm dialog window. While non-zero,
/// `ensureNotConfirmDialog` rejects input aimed at it or sent while it holds focus.
public func setConfirmDialogHwnd(_ hwnd: Int) {
    InputState.shared.with { $0.confirmDialog = hwnd }
}

public func confirmDialogHwnd() -> Int {
    InputState.shared.with { $0.confirmDialog }
}

public func isConfirmDialogProtected(_ hwnd: Int) -> Bool {
    let active = confirmDialogHwnd()
    return active != 0 && hwnd == active
}

public func ensureNotConfirmDialog(_ targetHwnd: Int) throws {
    let active = confirmDialogHwnd()
    if active == 0 { return }
    if targetHwnd != 0 && targetHwnd == active {
        throw EvaError("Blocked: synthetic input cannot target Eva's active Confirm dialog.")
    }
    if foregroundHwnd() == active {
        throw EvaError("Blocked: synthetic input paused while Eva's Confirm dialog is awaiting human approval.")
    }
}

/// Immediately releases EVERY key and mouse button Eva currently holds (never blocked by cursor
/// animation). Safe to call from Stop, Esc, focus-loss, timeout, or drop paths.
@discardableResult
public func emergencyReleaseAllInputs() -> (keys: Int, buttons: Int) {
    emergencyReleaseAllInputs(release: releaseInputs)
}

/// `release` posts the key-up and button-up events. Tests replace it so nothing is posted.
@discardableResult
func emergencyReleaseAllInputs(release: ([UInt16], [MouseButton]) -> Void) -> (keys: Int, buttons: Int) {
    let (keys, buttons) = InputState.shared.with { s -> ([UInt16], [MouseButton]) in
        defer {
            s.heldKeys = []
            s.heldButtons = []
        }
        return (s.heldKeys, s.heldButtons)
    }
    release(keys, buttons)
    return (keys.count, buttons.count)
}

public enum EaseCurve: Sendable, Equatable {
    case linear
    case easeInOut

    public static func fromStrLoose(_ s: String) -> EaseCurve {
        switch s.trimmed().asciiLowercased() {
        case "ease_in_out", "ease-in-out", "smooth", "cubic": return .easeInOut
        default: return .linear
        }
    }

    public func eval(_ t: Double) -> Double {
        let t = min(max(t, 0), 1)
        switch self {
        case .linear: return t
        case .easeInOut:
            if t < 0.5 { return 4.0 * t * t * t }
            let u = -2.0 * t + 2.0
            return 1.0 - (u * u * u) / 2.0
        }
    }
}

/// Never silently moves the user's physical mouse when pointer-independent mode is enabled.
public func ensureForegroundPointerAllowed(_ pointerIndependentMode: Bool, _ action: String) throws {
    if pointerIndependentMode {
        throw EvaError("Pointer-independent mode is enabled: '\(action)' requires moving the real pointer. Enable foreground pointer gestures in Settings to allow it.")
    }
}

private func nowEpochMs() -> UInt64 { UInt64(max(Date().timeIntervalSince1970 * 1000, 0)) }

func holdSyntheticEscape(_ ms: UInt64) {
    let until = nowEpochMs() &+ ms
    InputState.shared.with { $0.syntheticEscapeUntilMs = until }
}

/// `true` while Eva itself is sending a synthetic `Escape` (plus a 180ms settle window), so the
/// emergency-cancel Escape pollers never self-cancel runs.
public func isSyntheticEscapeActive() -> Bool {
    nowEpochMs() <= InputState.shared.with { $0.syntheticEscapeUntilMs }
}

/// `true` during synthetic save-restore pointer batches.
public func isSyntheticPointerActive() -> Bool {
    InputState.shared.with { $0.syntheticPointerActive }
}

/// Scoped cursor preservation across a multi-step batch. Saves the user's pointer ONCE when
/// entered and restores it when the outermost scope ends. Swift does not promise when a
/// deinit runs, so use `BatchCursorScope.run` or `defer { scope.end() }`.
public final class BatchCursorScope {
    private var active = true

    private init() {}

    public static func enter() -> BatchCursorScope {
        let outer = InputState.shared.with { s -> Bool in
            guard s.batch != nil else { return true }
            s.batch!.depth += 1
            return false
        }
        if outer {
            let point = cursorPos().map { PixelPoint($0.x, $0.y) }
            InputState.shared.with {
                $0.syntheticPointerActive = true
                $0.batch = (1, point)
            }
        }
        return BatchCursorScope()
    }

    public static func run<T>(_ body: () throws -> T) rethrows -> T {
        let scope = enter()
        defer { scope.end() }
        return try body()
    }

    public func end() {
        guard active else { return }
        active = false
        let restore = InputState.shared.with { s -> PixelPoint? in
            guard let batch = s.batch else { return nil }
            if batch.depth > 1 {
                s.batch!.depth -= 1
                return nil
            }
            s.batch = nil
            s.syntheticPointerActive = false
            return batch.point
        }
        if let restore { setCursorPos(restore.x, restore.y) }
    }

    deinit { end() }
}

/// Marks the pointer as synthetically driven until `end()`.
struct SyntheticPointerGuard {
    static func enter() -> SyntheticPointerGuard {
        InputState.shared.with { $0.syntheticPointerActive = true }
        return SyntheticPointerGuard()
    }

    func end() {
        InputState.shared.with { if $0.batch == nil { $0.syntheticPointerActive = false } }
    }
}

public enum WindowAction: Sendable, Equatable {
    case focus, minimize, maximize, restore, close
}

public enum MouseButton: Sendable, Equatable {
    case left, middle, right

    public static func fromStrLoose(_ s: String) -> MouseButton {
        switch s.trimmed().asciiLowercased() {
        case "middle", "mid", "mmb", "wheel", "center": return .middle
        case "right", "rmb": return .right
        default: return .left
        }
    }

    public var label: String {
        switch self {
        case .left: return "left"
        case .middle: return "middle"
        case .right: return "right"
        }
    }
}

public struct DragOptions: Sendable {
    public var button: MouseButton?
    public var modifiers: String?
    public var holdMs: UInt64?
    public var stepMs: UInt64?
    public var steps: Int?
    /// Optional total timed duration (ms) for bounded eased drags.
    public var durationMs: UInt64?
    /// Easing curve for timed drags.
    public var easing: EaseCurve
    /// Pure relative motion while the button is held (3D viewport orbit, pan, zoom).
    public var relative: Bool

    public init(
        button: MouseButton? = nil, modifiers: String? = nil, holdMs: UInt64? = nil, stepMs: UInt64? = nil,
        steps: Int? = nil, durationMs: UInt64? = nil, easing: EaseCurve = .linear, relative: Bool = false
    ) {
        self.button = button
        self.modifiers = modifiers
        self.holdMs = holdMs
        self.stepMs = stepMs
        self.steps = steps
        self.durationMs = durationMs
        self.easing = easing
        self.relative = relative
    }
}

// MARK: - Path maths

private func roundInt(_ v: Double) -> Int { pixelInt(v) }

/// Splits a total `(dx, dy)` drag into `steps` integer relative deltas whose exact sum is `(dx, dy)`.
public func computeRelativeDragSteps(_ totalDx: Int, _ totalDy: Int, _ steps: Int) -> [PixelPoint] {
    computeEasedRelativeSteps(totalDx, totalDy, steps, .linear)
}

/// Splits `(totalDx, totalDy)` along `easing` while preserving the EXACT integer total sum.
public func computeEasedRelativeSteps(_ totalDx: Int, _ totalDy: Int, _ steps: Int, _ easing: EaseCurve) -> [PixelPoint] {
    let n = max(steps, 1)
    var out: [PixelPoint] = []
    out.reserveCapacity(n)
    var accX = 0, accY = 0
    for i in 1...n {
        let u = easing.eval(Double(i) / Double(n))
        let targetX = i == n ? totalDx : roundInt(Double(totalDx) * u)
        let targetY = i == n ? totalDy : roundInt(Double(totalDy) * u)
        out.append(PixelPoint(targetX - accX, targetY - accY))
        accX = targetX
        accY = targetY
    }
    return out
}

/// Subdivides a polyline so consecutive points are spaced at most `maxStepPx` apart.
public func subdividePolyline(_ pts: [PixelPoint], _ maxStepPx: Double) -> [PixelPoint] {
    if pts.count < 2 { return pts }
    let stepPx = max(maxStepPx, 4.0)
    var out = [pts[0]]
    for i in 0..<(pts.count - 1) {
        let a = pts[i], b = pts[i + 1]
        let dist = hypot(Double(b.x - a.x), Double(b.y - a.y))
        let n = min(max(roundInt((dist / stepPx).rounded(.up)), 1), 80)
        for s in 1...n {
            let t = Double(s) / Double(n)
            let p = PixelPoint(
                roundInt(Double(a.x) + Double(b.x - a.x) * t),
                roundInt(Double(a.y) + Double(b.y - a.y) * t))
            if out.last != p { out.append(p) }
        }
    }
    return out
}

/// Smooth Catmull-Rom spline resampling for organic canvas strokes.
public func catmullRomResample(_ pts: [PixelPoint], _ spacingPx: Double) -> [PixelPoint] {
    if pts.count < 3 { return subdividePolyline(pts, spacingPx) }
    let stepPx = max(spacingPx, 4.0)
    var out = [pts[0]]
    let n = pts.count
    for i in 0..<(n - 1) {
        let p0 = i == 0 ? pts[0] : pts[i - 1]
        let p1 = pts[i]
        let p2 = pts[i + 1]
        let p3 = i + 2 >= n ? pts[n - 1] : pts[i + 2]
        let chord = hypot(Double(p2.x - p1.x), Double(p2.y - p1.y))
        let segs = min(max(roundInt((chord / stepPx).rounded(.up)), 4), 32)
        for s in 1...segs {
            let t = Double(s) / Double(segs)
            let t2 = t * t
            let t3 = t2 * t
            func eval(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> Int {
                let a = Double(a), b = Double(b), c = Double(c), d = Double(d)
                let linear: Double = (-a + c) * t
                let square: Double = (2.0 * a - 5.0 * b + 4.0 * c - d) * t2
                let cube: Double = (-a + 3.0 * b - 3.0 * c + d) * t3
                return roundInt(0.5 * ((2.0 * b) + linear + square + cube))
            }
            let p = PixelPoint(eval(p0.x, p1.x, p2.x, p3.x), eval(p0.y, p1.y, p2.y, p3.y))
            if out.last != p { out.append(p) }
        }
    }
    return out
}

private func ellipsePoint(_ cx: Int, _ cy: Int, _ rx: Int, _ ry: Int, _ theta: Double) -> PixelPoint {
    PixelPoint(roundInt(Double(cx) + Double(rx) * cos(theta)), roundInt(Double(cy) + Double(ry) * sin(theta)))
}

/// A closed smooth circle/ellipse polyline around `(cx, cy)`.
public func generateEllipsePoints(_ cx: Int, _ cy: Int, _ rx: Int, _ ry: Int, _ segments: Int) -> [PixelPoint] {
    let segs = min(max(segments, 12), 96)
    return (0...segs).map { ellipsePoint(cx, cy, rx, ry, 2.0 * Double.pi * Double($0) / Double(segs)) }
}

/// An arc polyline from `startDeg` to `endDeg` (0° = right, 90° = down, -90° = up).
public func generateArcPoints(
    _ cx: Int, _ cy: Int, _ rx: Int, _ ry: Int, _ startDeg: Double, _ endDeg: Double, _ segments: Int
) -> [PixelPoint] {
    let segs = min(max(segments, 6), 72)
    let a0 = startDeg * (Double.pi / 180), a1 = endDeg * (Double.pi / 180)
    return (0...segs).map { ellipsePoint(cx, cy, rx, ry, a0 + (a1 - a0) * Double($0) / Double(segs)) }
}

/// A closed N-pointed star polyline around `(cx, cy)`.
public func generateStarPoints(_ cx: Int, _ cy: Int, _ rOuter: Int, _ rInner: Int, _ tips: Int) -> [PixelPoint] {
    let n = min(max(tips, 3), 16)
    return (0...(n * 2)).map { i in
        let r = i % 2 == 0 ? rOuter : rInner
        return ellipsePoint(cx, cy, r, r, -Double.pi / 2 + Double.pi * Double(i) / Double(n))
    }
}

/// Splits `"ctrl+shift+["` or `"ctrl++"` into lowercase key names.
func splitCombo(_ combo: String) throws -> [String] {
    let trimmed = combo.trimmed()
    if trimmed.isEmpty { throw EvaError("empty hotkey") }
    func names(_ s: some StringProtocol) -> [String] {
        s.unicodeScalars.split(separator: "+", omittingEmptySubsequences: true)
            .map { String(String.UnicodeScalarView($0)).trimmed().asciiLowercased() }
            .filter { !$0.isEmpty }
    }
    var parts: [String]
    if trimmed == "+" {
        parts = ["+"]
    } else if trimmed.endsWith("++"), let prefix = trimmed.strippingSuffix("++") {
        parts = names(prefix) + ["+"]
    } else {
        parts = names(trimmed)
    }
    if parts.isEmpty { throw EvaError("empty hotkey") }
    return parts
}

// MARK: - Convenience entry points

public func focusWindowByHwnd(_ hwnd: Int) throws {
    try manageWindowHwnd(hwnd, .focus)
}

public func mouseDrag(_ window: Int, _ fx: Int, _ fy: Int, _ tx: Int, _ ty: Int) throws {
    try mouseDragExt(window, fx, fy, tx, ty, DragOptions())
}

/// Hold-and-drag with Left/Middle/Right buttons, modifiers, paced holds and relative motion.
public func mouseDragExt(_ window: Int, _ fx: Int, _ fy: Int, _ tx: Int, _ ty: Int, _ opts: DragOptions) throws {
    try mouseDragExtTracked(window, fx, fy, tx, ty, opts, nil)
}

public func mouseDragExtTracked(
    _ window: Int, _ fx: Int, _ fy: Int, _ tx: Int, _ ty: Int, _ opts: DragOptions, _ cursor: CursorAnimator?
) throws {
    try mouseDragCancellable(window, fx, fy, tx, ty, opts, cursor, { false })
}

/// Drag-and-drop within one window or across two.
public func mouseDragDrop(_ srcHwnd: Int, _ fx: Int, _ fy: Int, _ dstHwnd: Int?, _ tx: Int, _ ty: Int) throws {
    try mouseDragDropTracked(srcHwnd, fx, fy, dstHwnd, tx, ty, nil)
}

/// Draws multi-point strokes or smooth curves inside one cursor-preserving batch.
@discardableResult
public func mouseDrawStrokes(_ window: Int, _ strokes: [[PixelPoint]], _ smooth: Bool) throws -> Int {
    try mouseDrawStrokesTracked(window, strokes, smooth, nil)
}

@discardableResult
public func mouseDrawStrokesTracked(
    _ window: Int, _ strokes: [[PixelPoint]], _ smooth: Bool, _ cursor: CursorAnimator?
) throws -> Int {
    try drawPaced(window, strokes, smooth, cursor, false, { false })
}
