// CGEvent input and Accessibility window management. Coordinates are global points, top-left origin.
import AppKit
import ApplicationServices
import EvaAccessibility
import EvaCore

private let returnKey: UInt16 = 36
private let tabKey: UInt16 = 48
private let escapeKey: UInt16 = 53

/// Lets the target read the event before the pointer goes back to the user's position.
private let settleMs: UInt64 = 20

private func pause(_ ms: UInt64) {
    Thread.sleep(forTimeInterval: Double(ms) / 1000)
}

/// Events posted without access vanish silently, so refuse up front.
private func requireAccess() throws {
    if !AX.trusted() { throw EvaError(AX.accessHelp) }
    try requireControl()
}

/// Physical pointer position on the desktop.
public func cursorPos() -> (x: Int, y: Int)? {
    guard let at = CGEvent(source: nil)?.location else { return nil }
    return (pixelInt(at.x), pixelInt(at.y))
}

func setCursorPos(_ x: Int, _ y: Int) {
    CGWarpMouseCursorPosition(cgPoint(x, y))
}

private func cgPoint(_ x: Int, _ y: Int) -> CGPoint { CGPoint(x: x, y: y) }

/// A private source keeps keys the user is holding out of our events.
private func source() -> CGEventSource? { CGEventSource(stateID: .privateState) }

private func post(_ event: CGEvent?, _ flags: CGEventFlags) throws {
    guard let event else { throw EvaError("macOS could not create an input event") }
    // Keep built-in flags such as the function flag on arrow keys.
    event.flags = event.flags.union(flags)
    event.setIntegerValueField(.eventSourceUserData, value: evaEventStamp)
    event.post(tap: .cghidEventTap)
}

private extension MouseButton {
    var events: (button: CGMouseButton, down: CGEventType, up: CGEventType, dragged: CGEventType) {
        switch self {
        case .left: return (.left, .leftMouseDown, .leftMouseUp, .leftMouseDragged)
        case .right: return (.right, .rightMouseDown, .rightMouseUp, .rightMouseDragged)
        case .middle: return (.center, .otherMouseDown, .otherMouseUp, .otherMouseDragged)
        }
    }
}

private func mouse(_ kind: CGEventType, _ button: CGMouseButton, _ x: Int, _ y: Int, _ clicks: Int64, _ flags: CGEventFlags) throws {
    let event = CGEvent(mouseEventSource: source(), mouseType: kind, mouseCursorPosition: cgPoint(x, y), mouseButton: button)
    if clicks > 0 { event?.setIntegerValueField(.mouseEventClickState, value: clicks) }
    try post(event, flags)
}

private func moveTo(_ x: Int, _ y: Int) throws {
    try mouse(.mouseMoved, .left, x, y, 0, [])
}

/// Holds keys. The caller releases them with `defer`, even on an early return.
private final class HeldKeys {
    private(set) var keys: [UInt16] = []
    private(set) var flags: CGEventFlags = []

    func press(_ pressed: [UInt16]) throws {
        for key in pressed {
            flags.formUnion(modifierFlag(key) ?? [])
            keys.append(key)
            trackKeyDown(key)
            try keyEvent(key, true, flags)
        }
    }

    func release() {
        while let key = keys.popLast() {
            flags.subtract(modifierFlag(key) ?? [])
            untrackKey(key)
            try? keyEvent(key, false, flags)
        }
    }
}

/// Holds a mouse button, plus modifiers that are released after it.
private final class Held {
    private let button: MouseButton
    private var at = PixelPoint(0, 0)
    private var down = false
    private let keys = HeldKeys()

    init(_ button: MouseButton) { self.button = button }

    func press(_ x: Int, _ y: Int, _ modifiers: [UInt16]) throws {
        at = PixelPoint(x, y)
        try keys.press(modifiers)
        if !keys.keys.isEmpty { pause(16) }
        let events = button.events
        down = true
        trackButtonDown(button)
        try mouse(events.down, events.button, x, y, 1, keys.flags)
    }

    func drag(_ x: Int, _ y: Int) throws {
        let events = button.events
        let delta = PixelPoint(x - at.x, y - at.y)
        at = PixelPoint(x, y)
        try motion(events.dragged, events.button, at, delta, keys.flags)
    }

    func release() {
        if down {
            down = false
            let events = button.events
            untrackButton(button)
            try? mouse(events.up, events.button, at.x, at.y, 1, keys.flags)
        }
        keys.release()
    }
}

/// 3D viewports read the deltas, not the position.
private func motion(_ kind: CGEventType, _ button: CGMouseButton, _ at: PixelPoint, _ delta: PixelPoint, _ flags: CGEventFlags) throws {
    let event = CGEvent(mouseEventSource: source(), mouseType: kind, mouseCursorPosition: cgPoint(at.x, at.y), mouseButton: button)
    event?.setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.x))
    event?.setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.y))
    try post(event, flags)
}

func releaseInputs(_ keys: [UInt16], _ buttons: [MouseButton]) {
    let at = cursorPos() ?? (x: 0, y: 0)
    for button in buttons.reversed() {
        let events = button.events
        try? mouse(events.up, events.button, at.x, at.y, 1, [])
    }
    for key in keys.reversed() {
        try? keyEvent(key, false, [])
    }
}

/// Stops a held gesture on cancel, or when another app comes to the front.
private struct Watch {
    let app: pid_t?
    let cancelled: () -> Bool

    init(_ window: Int, _ cancelled: @escaping () -> Bool) {
        app = windowPid(window)
        self.cancelled = cancelled
    }

    func check(_ action: String) throws {
        if cancelled() { throw EvaError("\(action) cancelled by user") }
        try requireControl()
        if let app, let front = AX.focusedAppPid(), front != app {
            throw EvaError("Target app lost focus during \(action); released held inputs")
        }
    }
}

/// Puts the pointer back unless a surrounding batch will do it.
private struct RestorePointer {
    let point: (x: Int, y: Int)?
    let pointerGuard: SyntheticPointerGuard

    init() {
        let inBatch = InputState.shared.with { $0.batch != nil }
        point = inBatch ? nil : cursorPos()
        pointerGuard = .enter()
    }

    func restore() {
        if let point {
            pause(settleMs)
            setCursorPos(point.x, point.y)
        }
        pointerGuard.end()
    }
}

/// The point must hit the observed app, including its popups and menus.
private func checkTarget(_ expected: Int, _ x: Int, _ y: Int) throws {
    try requireAccess()
    guard let hit = windowAt(x, y) else { throw EvaError("Point (\(x),\(y)) is outside any visible window.") }
    if expected != 0 && hit.window != expected && windowPid(expected) != hit.pid {
        let bounds = windowInfo(expected).map { " [\($0.rect.left),\($0.rect.top)..\($0.rect.right),\($0.rect.bottom)]" } ?? ""
        throw EvaError("Point (\(x),\(y)) is outside the observed window\(bounds) or obscured. Use coordinates strictly inside the window bounds or refresh the UI.")
    }
}

private func focusIfGiven(_ window: Int) {
    if window != 0 { try? focusWindowByHwnd(window) }
}

/// macOS has no public touch injection, so a tap is a click that puts the pointer back.
public func windowTap(_ window: Int, _ x: Int, _ y: Int) throws {
    if window == 0 || foregroundHwnd() != window {
        throw EvaError("Target window changed before tap.")
    }
    try mouseClick(window, x, y, false, false)
}

/// Clicks at `(x, y)`, then returns the pointer to where the user left it.
public func mouseClick(_ window: Int, _ x: Int, _ y: Int, _ right: Bool, _ double: Bool) throws {
    try checkTarget(window, x, y)
    focusIfGiven(window)
    let restore = RestorePointer()
    defer { restore.restore() }
    let events = (right ? MouseButton.right : .left).events
    try moveTo(x, y)
    for click in 1...(double ? 2 : 1) {
        try mouse(events.down, events.button, x, y, Int64(click), [])
        pause(8)
        try mouse(events.up, events.button, x, y, Int64(click), [])
    }
}

public func hoverPoint(_ window: Int, _ x: Int, _ y: Int) throws {
    try checkTarget(window, x, y)
    focusIfGiven(window)
    try moveTo(x, y)
    pause(5)
}

/// Bounded, focus-monitored, cancellable drag gesture with tracked input cleanup.
public func mouseDragCancellable(
    _ window: Int, _ fx: Int, _ fy: Int, _ tx: Int, _ ty: Int, _ opts: DragOptions,
    _ cursor: CursorAnimator?, _ cancelled: @escaping () -> Bool
) throws {
    let button = opts.button ?? .left
    let relative = opts.relative || button == .middle
    try checkTarget(window, fx, fy)
    if !relative && button == .left {
        try checkTarget(window, tx, ty)
    }
    let modifiers = opts.modifiers?.trimmed() ?? ""
    let keys = modifiers.isEmpty ? [] : try parseKeys(modifiers)
    focusIfGiven(window)

    let slow = relative || button != .left || !keys.isEmpty
    let holdMs = min(max(opts.holdMs ?? (slow ? 36 : 14), 6), 500)
    let distance = hypot(Double(tx - fx), Double(ty - fy))
    let steps = min(max(opts.steps ?? min(max(pixelInt((distance / 12.0).rounded(.up)), 12), 48), 4), 120)
    let stepMs: UInt64
    if let total = opts.durationMs {
        stepMs = min(max(min(max(total, 20), 4000) / UInt64(steps), 2), 60)
    } else {
        stepMs = min(max(opts.stepMs ?? 8, 1), 50)
    }
    let watch = Watch(window, cancelled)

    let restore = RestorePointer()
    defer { restore.restore() }
    try moveTo(fx, fy)
    pause(18)
    let held = Held(button)
    defer { held.release() }
    try held.press(fx, fy, keys)
    pause(holdMs)
    var x = fx, y = fy
    for delta in computeEasedRelativeSteps(tx - fx, ty - fy, steps, opts.easing) {
        try watch.check("drag")
        x += delta.x
        y += delta.y
        try held.drag(x, y)
        cursor?.follow(x, y)
        pause(stepMs)
    }
    pause(24)
    held.release()
    pause(16)
}

/// Holds a key combination for `durationMs`, clamped to 20...5000. Returns the time held.
@discardableResult
public func holdKey(_ window: Int, _ combo: String, _ durationMs: UInt64, _ cancelled: @escaping () -> Bool) throws -> UInt64 {
    let keys = try parseKeys(combo)
    try requireAccess()
    focusIfGiven(window)
    let watch = Watch(window, cancelled)
    let clock = ContinuousClock()
    let started = clock.now
    let target = Duration.milliseconds(Int64(min(max(durationMs, 20), 5000)))
    let held = HeldKeys()
    defer { held.release() }
    try held.press(keys)
    while started.duration(to: clock.now) < target {
        try watch.check("hold_key")
        let left = max(target - started.duration(to: clock.now), .zero)
        Thread.sleep(forTimeInterval: min(left.seconds, 0.012))
    }
    return UInt64(started.duration(to: clock.now).seconds * 1000)
}

/// Moves the pointer by `(dx, dy)` without holding a button, for 3D look and hover.
public func relativeMove(
    _ window: Int, _ dx: Int, _ dy: Int, _ durationMs: UInt64, _ easing: EaseCurve, _ cancelled: @escaping () -> Bool
) throws {
    if dx == 0 && dy == 0 { return }
    try requireAccess()
    focusIfGiven(window)
    let watch = Watch(window, cancelled)
    let pointerGuard = SyntheticPointerGuard.enter()
    defer { pointerGuard.end() }
    let duration = min(max(durationMs, 16), 4000)
    let steps = min(max(Int(duration / 8), 4), 120)
    let stepMs = min(max(duration / UInt64(steps), 2), 40)
    guard var at = cursorPos() else { throw EvaError("macOS did not report the pointer position") }
    for delta in computeEasedRelativeSteps(dx, dy, steps, easing) {
        try watch.check("relative_move")
        at = (at.x + delta.x, at.y + delta.y)
        try motion(.mouseMoved, .left, PixelPoint(at.x, at.y), delta, [])
        pause(stepMs)
    }
}

/// Drags an item within one window or into another one, which is raised once the drag has begun.
public func mouseDragDropTracked(
    _ srcHwnd: Int, _ fx: Int, _ fy: Int, _ dstHwnd: Int?, _ tx: Int, _ ty: Int, _ cursor: CursorAnimator?
) throws {
    try checkTarget(srcHwnd, fx, fy)
    focusIfGiven(srcHwnd)
    let restore = RestorePointer()
    defer { restore.restore() }
    try moveTo(fx, fy)
    pause(18)
    let held = Held(.left)
    defer { held.release() }
    try held.press(fx, fy, [])
    pause(120)

    func glide(_ a: PixelPoint, _ b: PixelPoint, _ steps: Int, _ ms: UInt64) throws {
        for i in 1...steps {
            try requireControl()
            let x = a.x + (b.x - a.x) * i / steps
            let y = a.y + (b.y - a.y) * i / steps
            try held.drag(x, y)
            cursor?.follow(x, y)
            pause(ms)
        }
    }
    let distance = max(hypot(Double(tx - fx), Double(ty - fy)), 1.0)
    let kick = min(24.0 / distance, 0.5)
    let from = PixelPoint(fx, fy), to = PixelPoint(tx, ty)
    let start = PixelPoint(fx + pixelInt((Double(tx - fx) * kick).rounded(.towardZero)),
                           fy + pixelInt((Double(ty - fy) * kick).rounded(.towardZero)))
    try glide(from, start, 6, 10)
    if let window = dstHwnd, window != 0, window != srcHwnd {
        if let element = windowElement(window) {
            AX.setFlag(element, "AXMinimized", false)
            AX.perform(element, "AXRaise")
        }
        pause(80)
    }
    try glide(start, to, min(max(pixelInt((distance / 30.0).rounded(.up)), 20), 44), 8)
    // Drop zones appear only after the item rests over them.
    pause(200)
    try glide(to, PixelPoint(tx + 3, ty), 1, 40)
    held.release()
    pause(45)
}

@discardableResult
public func drawPaced(
    _ window: Int, _ strokes: [[PixelPoint]], _ smooth: Bool, _ cursor: CursorAnimator?, _ browser: Bool,
    _ cancelled: () -> Bool
) throws -> Int {
    if strokes.isEmpty { throw EvaError("draw_strokes requires at least one stroke") }
    focusIfGiven(window)
    let batch = BatchCursorScope.enter()
    defer { batch.end() }
    // Apps merge drag events that arrive within one frame, which would cut corners.
    let stepMs: UInt64 = browser ? 12 : 5
    var drawn = 0
    for raw in strokes where raw.count >= 2 {
        let dense = smooth && raw.count >= 3 ? catmullRomResample(raw, 14.0) : subdividePolyline(raw, 16.0)
        guard dense.count > 1, let first = dense.first else { continue }
        try checkTarget(window, first.x, first.y)
        try moveTo(first.x, first.y)
        pause(8)
        let held = Held(.left)
        defer { held.release() }
        try held.press(first.x, first.y, [])
        pause(8)
        for point in dense.dropFirst() {
            if cancelled() { throw EvaError("Drawing cancelled") }
            try requireControl()
            try held.drag(point.x, point.y)
            cursor?.follow(point.x, point.y)
            pause(stepMs)
        }
        held.release()
        pause(12)
        drawn += 1
    }
    if drawn == 0 { throw EvaError("no valid strokes (>= 2 points) to draw") }
    return drawn
}

public func mouseScroll(_ window: Int, _ at: (Int, Int), _ direction: String, _ ticks: Int) throws {
    let (x, y) = at
    // One Windows wheel tick scrolls three lines.
    let lines = Int32(min(max(ticks, 1), 100) * 3)
    let vertical: Int32, horizontal: Int32
    switch direction {
    case "up": (vertical, horizontal) = (lines, 0)
    case "down": (vertical, horizontal) = (-lines, 0)
    case "left": (vertical, horizontal) = (0, lines)
    case "right": (vertical, horizontal) = (0, -lines)
    default: throw EvaError("Invalid scroll direction")
    }
    try checkTarget(window, x, y)
    focusIfGiven(window)
    let restore = RestorePointer()
    defer { restore.restore() }
    try moveTo(x, y)
    pause(8)
    let event = CGEvent(scrollWheelEvent2Source: source(), units: .line, wheelCount: 2,
                        wheel1: vertical, wheel2: horizontal, wheel3: 0)
    event?.location = cgPoint(x, y)
    try post(event, [])
}

private func keyEvent(_ key: UInt16, _ down: Bool, _ flags: CGEventFlags) throws {
    try post(CGEvent(keyboardEventSource: source(), virtualKey: key, keyDown: down), flags)
}

/// Types any Unicode text, whatever the keyboard layout.
public func typeUnicodeText(_ text: String) throws {
    try requireAccess()
    for scalar in text.unicodeScalars {
        // Between characters, never inside one: a key that went down always comes up.
        try requireControl()
        let key: UInt16
        switch scalar {
        case "\r": continue
        case "\n": key = returnKey
        case "\t": key = tabKey
        default: key = 0
        }
        let units = Array(String(scalar).utf16)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source(), virtualKey: key, keyDown: down)
            if key == 0 {
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            try post(event, [])
        }
        pause(3)
    }
}

/// Volume and playback keys are system events with no virtual key code.
func mediaKey(_ name: String) -> Int? {
    switch name {
    case "volume_up", "vol_up": return 0
    case "volume_down", "vol_down": return 1
    case "volume_mute", "mute": return 7
    case "media_play_pause", "play_pause", "playpause": return 16
    case "media_next", "next_track": return 17
    case "media_prev", "prev_track", "previous_track": return 18
    default: return nil
    }
}

private func pressMediaKey(_ key: Int) throws {
    let auxControlButtons: Int16 = 8
    for state in [0xA, 0xB] {
        let event = NSEvent.otherEvent(
            with: .systemDefined, location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)), timestamp: 0, windowNumber: 0,
            context: nil, subtype: auxControlButtons, data1: key << 16 | (state << 8), data2: -1)
        guard let cg = event?.cgEvent else { throw EvaError("macOS could not create a media key event") }
        cg.setIntegerValueField(.eventSourceUserData, value: evaEventStamp)
        cg.post(tap: .cghidEventTap)
    }
}

public func sendHotkey(_ combo: String) throws {
    if let key = mediaKey(combo.trimmed().asciiLowercased()) {
        try requireAccess()
        try pressMediaKey(key)
        return
    }
    let keys = try parseKeys(combo)
    try requireAccess()
    let escape = keys.contains(escapeKey)
    if escape { holdSyntheticEscape(220) }
    guard let main = keys.last else { throw EvaError("empty hotkey") }
    let modifiers = keys.dropLast()
    var flags: CGEventFlags = []
    // Every release is still attempted after a failure. The first error is reported.
    var failure: Error?
    func attempt(_ body: () throws -> Void) {
        do { try body() } catch { if failure == nil { failure = error } }
    }
    for key in modifiers {
        flags.formUnion(modifierFlag(key) ?? [])
        attempt { try keyEvent(key, true, flags) }
    }
    if !modifiers.isEmpty { pause(10) }
    if failure == nil { attempt { try keyEvent(main, true, flags) } }
    pause(10)
    attempt { try keyEvent(main, false, flags) }
    for key in modifiers.reversed() {
        flags.subtract(modifierFlag(key) ?? [])
        attempt { try keyEvent(key, false, flags) }
    }
    if escape { holdSyntheticEscape(180) }
    if let failure { throw failure }
}

func parseKeys(_ combo: String) throws -> [UInt16] {
    try splitCombo(combo).map { part in
        guard let code = keyCode(part) else { throw EvaError("unknown key '\(part)'") }
        return code
    }
}

private func modifierFlag(_ key: UInt16) -> CGEventFlags? {
    switch key {
    case 55: return .maskCommand
    case 56: return .maskShift
    case 58: return .maskAlternate
    case 59: return .maskControl
    case 63: return .maskSecondaryFn
    default: return nil
    }
}

/// Virtual key codes of a US keyboard.
// shortcut: assumes QWERTY positions, translate through UCKeyTranslate to support AZERTY or Dvorak
private let keyCodes: [([String], UInt16)] = [
    (["cmd", "command", "win", "super", "meta", "lwin"], 55),
    (["shift"], 56),
    (["alt", "option", "opt", "menu"], 58),
    (["ctrl", "control"], 59),
    (["fn"], 63),
    (["enter", "return"], returnKey),
    (["tab"], tabKey),
    (["esc", "escape"], escapeKey),
    (["space"], 49),
    // The Mac key labelled "delete" erases backwards.
    (["backspace", "bksp", "delete"], 51),
    (["del", "forwarddelete"], 117),
    (["ins", "insert", "help"], 114),
    (["home"], 115),
    (["end"], 119),
    (["pageup", "pgup"], 116),
    (["pagedown", "pgdn"], 121),
    (["left"], 123),
    (["right"], 124),
    (["down"], 125),
    (["up"], 126),
    (["a"], 0), (["s"], 1), (["d"], 2), (["f"], 3), (["h"], 4), (["g"], 5), (["z"], 6), (["x"], 7),
    (["c"], 8), (["v"], 9), (["b"], 11), (["q"], 12), (["w"], 13), (["e"], 14), (["r"], 15), (["y"], 16),
    (["t"], 17), (["o"], 31), (["u"], 32), (["i"], 34), (["p"], 35), (["l"], 37), (["j"], 38), (["k"], 40),
    (["n"], 45), (["m"], 46),
    (["1"], 18), (["2"], 19), (["3"], 20), (["4"], 21), (["5"], 23), (["6"], 22), (["7"], 26), (["8"], 28),
    (["9"], 25), (["0"], 29),
    (["=", "equal", "equals", "+", "plus"], 24),
    (["-", "minus", "hyphen"], 27),
    (["]", "rbracket", "bracketright", "closing square bracket"], 30),
    (["[", "lbracket", "bracketleft", "opening square bracket"], 33),
    (["'", "quote", "apostrophe"], 39),
    ([";", "semicolon"], 41),
    (["\\", "backslash"], 42),
    ([",", "comma"], 43),
    (["/", "slash"], 44),
    ([".", "period", "dot", "full stop"], 47),
    (["`", "backtick", "grave", "~", "tilde"], 50),
    (["numpad.", "numpaddecimal", "decimal"], 65),
    (["numpad*", "numpadmultiply", "multiply"], 67),
    (["numpad+", "numpadadd", "add"], 69),
    (["numpad/", "numpaddivide", "divide"], 75),
    (["numpad-", "numpadsubtract", "subtract"], 78),
    (["numpad0", "num0"], 82), (["numpad1", "num1"], 83), (["numpad2", "num2"], 84),
    (["numpad3", "num3"], 85), (["numpad4", "num4"], 86), (["numpad5", "num5"], 87),
    (["numpad6", "num6"], 88), (["numpad7", "num7"], 89), (["numpad8", "num8"], 91),
    (["numpad9", "num9"], 92),
    (["f1"], 122), (["f2"], 120), (["f3"], 99), (["f4"], 118), (["f5"], 96), (["f6"], 97), (["f7"], 98),
    (["f8"], 100), (["f9"], 101), (["f10"], 109), (["f11"], 103), (["f12"], 111),
]

private let keyTable: [String: UInt16] = Dictionary(
    uniqueKeysWithValues: keyCodes.flatMap { names, code in names.map { ($0, code) } })

func keyCode(_ key: String) -> UInt16? { keyTable[key] }

/// The foreground window and its edges, when it is big enough to be useful.
public func foregroundWindowRect() -> (hwnd: Int, left: Int, top: Int, right: Int, bottom: Int)? {
    guard let win = foregroundWindow() else { return nil }
    let r = win.rect
    return r.width > 40 && r.height > 40 ? (win.hwnd, r.left, r.top, r.right, r.bottom) : nil
}

public func manageWindowHwnd(_ hwnd: Int, _ action: WindowAction) throws {
    if hwnd == 0 { throw EvaError("invalid window handle") }
    try requireAccess()
    if action == .focus && foregroundHwnd() == hwnd { return }
    guard let window = windowElement(hwnd) else { throw EvaError("window is no longer open") }
    switch action {
    case .minimize:
        AX.setFlag(window, "AXMinimized", true)
        return
    case .close:
        guard let button = AX.element(window, "AXCloseButton") else { throw EvaError("window has no close button") }
        AX.perform(button, "AXPress")
        return
    case .maximize:
        AX.setFlag(window, "AXMinimized", false)
        // Fill the screen, not full-screen mode, which would move the window to its own Space.
        let center = (windowInfo(hwnd)?.rect ?? Rect()).center
        let screen = usableScreenAt(center.x, center.y)
        var origin = cgPoint(screen.left, screen.top)
        var size = CGSize(width: screen.right - screen.left, height: screen.bottom - screen.top)
        if let value = AXValueCreate(.cgPoint, &origin) { AX.set(window, "AXPosition", value) }
        if let value = AXValueCreate(.cgSize, &size) { AX.set(window, "AXSize", value) }
    case .restore, .focus:
        if AX.flag(window, "AXMinimized") == true { AX.setFlag(window, "AXMinimized", false) }
    }
    AX.setFlag(window, "AXMain", true)
    AX.perform(window, "AXRaise")
    if let pid = windowPid(hwnd) { AX.setFlag(AX.app(pid), "AXFrontmost", true) }
    // Activation is asynchronous, and input sent too early lands in the previous app.
    let clock = ContinuousClock()
    let until = clock.now + .milliseconds(400)
    while foregroundHwnd() != hwnd && clock.now < until { pause(10) }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
