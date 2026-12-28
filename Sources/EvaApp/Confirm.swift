// The dark confirmation popup with live voice Yes/No approval and a "Bypass all" button.
//
// - Registers `setConfirmDialogHwnd` with the panel's window number, so Eva's own synthetic input
//   is refused while the card is up
// - Listens to live local speech through `VoiceEngine.setConfirmIntercept`: "yes" / "allow" /
//   "go ahead" approves, "no" / "cancel" / "stop" denies, "bypass all" / "always allow" turns
//   future popups off
// - Also answers to clicks and the keyboard (`Y` allows, `N` / `Esc` denies)
import AppKit
import EvaCore
import EvaDesktop
import EvaVoice
import SwiftUI

let cardW: CGFloat = 432
let cardH: CGFloat = 164
/// Distance of the card from the top of the screen, below the notch.
private let cardTop: CGFloat = 78
private let pollInterval: TimeInterval = 0.035

public struct ConfirmRequest: Equatable, Sendable {
    public var action: String
    public var target: String
    public var detail: String

    public init(action: String, target: String, detail: String) {
        self.action = action
        self.target = target
        self.detail = detail
    }

    public func formatBody() -> String {
        var body = "Action: \(action.trimmed())\nTarget: \(target.trimmed().isEmpty ? "Active window" : target.trimmed())"
        if !detail.trimmed().isEmpty { body += "\nDetails: \(detail.trimmed())" }
        return body
    }
}

public enum ConfirmOutcome: Equatable, Sendable {
    case approved
    case denied
    /// Approves this action AND asks the caller to set `confirmDialogEnabled = false`.
    case bypassAll
}

public enum HitBtn: Equatable, Sendable {
    case none, allow, deny, bypassAll
}

/// Classifies a live spoken phrase heard while the confirmation card is active.
public func classifyVoiceApproval(_ transcript: String) -> ConfirmOutcome? {
    let norm = transcript.asciiLowercased().replacingText("’", with: "'").unicodeScalars.map { c -> Character in
        let kept = (c.isASCII && (c.properties.isAlphabetic || ("0"..."9").contains(c)))
            || c == "'" || c.properties.isWhitespace
        return kept ? Character(c) : " "
    }
    let tokens = String(norm).splitWhitespace()
    let clean = tokens.joined(separator: " ")
    if clean.isEmpty { return nil }

    let bypass = [
        "bypass all", "always allow", "bypass permissions", "bypass action", "bypass",
        "stop asking", "don't ask again", "do not ask again",
    ]
    if bypass.contains(where: { clean.containsText($0) }) { return .bypassAll }

    let deny: Set = ["no", "nope", "nah", "deny", "denied", "cancel", "stop", "abort", "reject", "don't"]
    if tokens.contains(where: deny.contains)
        || ["do not", "never mind", "nevermind"].contains(where: { clean.containsText($0) }) {
        return .denied
    }

    let allow: Set = [
        "yes", "yeah", "yep", "yup", "allow", "approve", "approved", "confirm", "confirmed", "okay", "ok",
        "sure", "continue",
    ]
    if tokens.contains(where: allow.contains)
        || ["go ahead", "do it", "send it", "post it", "submit it"].contains(where: { clean.containsText($0) }) {
        return .approved
    }
    return nil
}

/// Button frames in card coordinates, top-left origin.
func btnRects() -> (bypass: CGRect, deny: CGRect, allow: CGRect) {
    let y = cardH - 46
    return (
        CGRect(x: 18, y: y, width: 108, height: 30),
        CGRect(x: cardW - 186, y: y, width: 76, height: 30),
        CGRect(x: cardW - 100, y: y, width: 82, height: 30))
}

func hitTest(_ x: CGFloat, _ y: CGFloat) -> HitBtn {
    let rects = btnRects()
    func inside(_ r: CGRect) -> Bool { x >= r.minX && x <= r.maxX && y >= r.minY && y <= r.maxY }
    if inside(rects.allow) { return .allow }
    if inside(rects.deny) { return .deny }
    if inside(rects.bypass) { return .bypassAll }
    return .none
}

func outcomeFor(_ button: HitBtn) -> ConfirmOutcome? {
    switch button {
    case .allow: .approved
    case .deny: .denied
    case .bypassAll: .bypassAll
    case .none: nil
    }
}

/// `character` ignores modifiers. 53 is the Esc key.
func outcomeForKey(_ character: String?, keyCode: UInt16) -> ConfirmOutcome? {
    if keyCode == 53 { return .denied }
    switch character?.asciiLowercased() {
    case "y": return .approved
    case "n": return .denied
    default: return nil
    }
}

func truncateToWidth(_ text: String, _ maxWidth: CGFloat, _ size: CGFloat, _ face: Typography.Face?) -> String {
    if Typography.measureText(text, size, face) <= maxWidth { return text }
    var out = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        var next = out
        next.append(scalar)
        next.append("…")
        if Typography.measureText(String(next), size, face) > maxWidth { break }
        out.append(scalar)
    }
    out.append("…")
    return String(out)
}

// MARK: Drawing

private func rgb(_ r: Int, _ g: Int, _ b: Int, _ a: Int = 255) -> CGColor {
    CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: CGFloat(a) / 255)
}

private func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    let r = max(min(radius, rect.width / 2, rect.height / 2), 0)
    return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
}

private func paint(_ context: CGContext, _ path: CGPath, fill: CGColor? = nil, stroke: CGColor? = nil, width: CGFloat = 1) {
    if let fill {
        context.addPath(path)
        context.setFillColor(fill)
        context.fillPath()
    }
    if let stroke {
        context.addPath(path)
        context.setStrokeColor(stroke)
        context.setLineWidth(width)
        context.strokePath()
    }
}

private func write(
    _ context: CGContext, _ face: Typography.Face?, _ text: String, _ size: CGFloat,
    _ x: CGFloat, _ baseline: CGFloat, _ color: CGColor
) {
    guard let face else { return }
    Typography.drawText(in: context, face, text, size, x, baseline, color)
}

/// Draws the card into a context with a top-left origin, in card coordinates.
func drawConfirmCard(
    _ context: CGContext, _ request: ConfirmRequest, hover: HitBtn, voiceListening: Bool, heard: String
) {
    context.saveGState()
    defer { context.restoreGState() }
    context.setLineCap(.round)
    context.setLineJoin(.round)

    // Obsidian monotone card body + crisp hairline border
    paint(context, rounded(CGRect(x: 1, y: 1, width: cardW - 2, height: cardH - 2), 16),
          fill: rgb(11, 11, 13, 248), stroke: rgb(42, 42, 48))

    let regular = Typography.inter(false)
    let bold = Typography.inter(true)

    // Subtle monochrome shield glyph
    let (sx, sy): (CGFloat, CGFloat) = (24, 25)
    let shield = CGMutablePath()
    shield.move(to: CGPoint(x: sx, y: sy - 6.5))
    shield.addLine(to: CGPoint(x: sx + 5.5, y: sy - 4.2))
    shield.addLine(to: CGPoint(x: sx + 5, y: sy + 1.5))
    shield.addLine(to: CGPoint(x: sx, y: sy + 6.5))
    shield.addLine(to: CGPoint(x: sx - 5, y: sy + 1.5))
    shield.addLine(to: CGPoint(x: sx - 5.5, y: sy - 4.2))
    shield.closeSubpath()
    paint(context, shield, stroke: rgb(228, 228, 232, 230), width: 1.35)

    write(context, bold, "Confirm action", 14, 38, 29.5, rgb(244, 244, 246))

    // Right-side monochrome voice hint pill
    let hint = !heard.trimmed().isEmpty
        ? truncateToWidth("Heard: \"\(heard.trimmed())\"", 180, 10.5, regular)
        : voiceListening ? "Say \"Yes\" or \"No\"" : "Y = Allow · Esc = Deny"
    let hintW = min(Typography.measureText(hint, 10.5, regular) + 16, 196)
    let hintX = cardW - 16 - hintW
    paint(context, rounded(CGRect(x: hintX, y: 14, width: hintW, height: 21), 10.5),
          fill: rgb(24, 24, 28), stroke: rgb(48, 48, 56), width: 0.9)
    write(context, regular, hint, 10.5, hintX + 8, 28, voiceListening ? rgb(212, 212, 220) : rgb(148, 148, 158))

    paint(context, rounded(CGRect(x: 16, y: 44, width: cardW - 32, height: 1), 0.5), fill: rgb(32, 32, 38))

    // Action + Target lines
    let action = request.action.trimmed().isEmpty ? "Consequential action" : request.action.trimmed()
    let target = request.target.trimmed().isEmpty ? "Active window" : request.target.trimmed()
    write(context, bold, truncateToWidth(action, cardW - 36, 13.2, bold), 13.2, 18, 69, rgb(238, 238, 242))
    write(context, regular, truncateToWidth(target, cardW - 36, 11.6, regular), 11.6, 18, 91, rgb(146, 146, 156))

    // Buttons row: [Bypass all]               [Deny]  [Allow]
    let rects = btnRects()
    func label(_ text: String, _ size: CGFloat, _ face: Typography.Face?, _ rect: CGRect, _ dy: CGFloat, _ color: CGColor) {
        write(context, face, text, size, rect.minX + (rect.width - Typography.measureText(text, size, face)) / 2,
              rect.minY + dy, color)
    }
    let overBypass = hover == .bypassAll
    paint(context, rounded(rects.bypass, 9), fill: overBypass ? rgb(34, 34, 40) : rgb(20, 20, 24), stroke: rgb(44, 44, 52))
    label("Bypass all", 11.5, regular, rects.bypass, 19, overBypass ? rgb(236, 236, 240) : rgb(152, 152, 162))
    paint(context, rounded(rects.deny, 9), fill: hover == .deny ? rgb(46, 46, 54) : rgb(28, 28, 34), stroke: rgb(64, 64, 74))
    label("Deny", 12, bold, rects.deny, 19.5, rgb(236, 236, 240))
    paint(context, rounded(rects.allow, 9), fill: hover == .allow ? rgb(255, 255, 255) : rgb(236, 236, 240))
    label("Allow", 12, bold, rects.allow, 19.5, rgb(11, 11, 13))
}

/// Renders the card off screen, for previews and tests.
public func renderConfirmCard(
    _ request: ConfirmRequest, scale: CGFloat, hover: HitBtn, voiceListening: Bool, heard: String
) -> CGImage? {
    let width = max((cardW * scale).rounded(), 1)
    let height = max((cardH * scale).rounded(), 1)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
        data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.translateBy(x: 0, y: height)
    context.scaleBy(x: scale, y: -scale)
    drawConfirmCard(context, request, hover: hover, voiceListening: voiceListening, heard: heard)
    return context.makeImage()
}

// MARK: Decision

/// What the card needs from the voice engine.
protocol ConfirmVoice: AnyObject {
    var isListening: Bool { get }
    var isReady: Bool { get }
    var confirmTranscript: String { get }
    func setConfirmIntercept(_ active: Bool)
    func startListening()
    func stopListening()
}

extension VoiceEngine: ConfirmVoice {
    var isReady: Bool { uiState.ready }
}

/// Undoes what showing the card changed, when it is released.
final class ConfirmGuard {
    let voice: (any ConfirmVoice)?
    let startedMicTemporarily: Bool

    init(voice: (any ConfirmVoice)?, startedMicTemporarily: Bool) {
        self.voice = voice
        self.startedMicTemporarily = startedMicTemporarily
    }

    deinit {
        setConfirmDialogHwnd(0)
        voice?.setConfirmIntercept(false)
        if startedMicTemporarily { voice?.stopListening() }
    }
}

/// The state of one prompt, independent of any window.
final class ConfirmState: ObservableObject {
    let request: ConfirmRequest
    let voiceListening: Bool
    @Published private(set) var hover = HitBtn.none
    @Published private(set) var heard = ""
    private(set) var outcome: ConfirmOutcome?
    private let voice: (any ConfirmVoice)?
    private let hub: SteeringHub?
    /// A Stop that a new run has already cleared from `isCancelled` still closes this card.
    private let stopEpoch: UInt64?
    private var guardian: ConfirmGuard?

    init(_ request: ConfirmRequest, voice: (any ConfirmVoice)?, hub: SteeringHub?) {
        self.request = request
        self.voice = voice
        self.hub = hub
        stopEpoch = hub?.cancelEpoch
        var listening = false
        var started = false
        if let voice {
            voice.setConfirmIntercept(true)
            if voice.isListening {
                listening = true
            } else if voice.isReady {
                voice.startListening()
                started = true
                listening = true
            }
        }
        voiceListening = listening
        guardian = ConfirmGuard(voice: voice, startedMicTemporarily: started)
    }

    /// The first decision wins.
    func decide(_ decision: ConfirmOutcome) {
        if outcome == nil { outcome = decision }
    }

    func moved(_ x: CGFloat, _ y: CGFloat) {
        let next = hitTest(x, y)
        if next != hover { hover = next }
    }

    func clicked(_ x: CGFloat, _ y: CGFloat) {
        if let decision = outcomeFor(hitTest(x, y)) { decide(decision) }
    }

    /// Runs every 35 ms while the card is up.
    func tick(escDown: Bool) {
        if outcome != nil { return }
        if escDown || hub?.isCancelled == true || hub?.cancelEpoch != stopEpoch {
            decide(.denied)
        } else if let voice {
            let transcript = voice.confirmTranscript
            if transcript != heard { heard = transcript }
            if let decision = classifyVoiceApproval(transcript) { decide(decision) }
        }
    }

    /// Releases the window guard and the microphone.
    func close() { guardian = nil }
}

// MARK: Window

private struct ConfirmCard: View {
    @ObservedObject var state: ConfirmState

    var body: some View {
        Canvas { context, _ in
            let (request, hover, listening, heard) = (state.request, state.hover, state.voiceListening, state.heard)
            context.withCGContext { cg in
                drawConfirmCard(cg, request, hover: hover, voiceListening: listening, heard: heard)
            }
        }
        .frame(width: cardW, height: cardH)
        .accessibilityLabel("Confirm action. \(state.request.formatBody())")
    }
}

private final class ConfirmPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class ConfirmHostingView: NSHostingView<ConfirmCard> {
    private var state: ConfirmState { rootView.state }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    private func point(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
    }

    override func mouseMoved(with event: NSEvent) {
        let p = point(event)
        state.moved(p.x, p.y)
        (state.hover == .none ? NSCursor.arrow : NSCursor.pointingHand).set()
    }

    override func mouseExited(with event: NSEvent) {
        state.moved(-1, -1)
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
    }

    override func mouseUp(with event: NSEvent) {
        let p = point(event)
        state.clicked(p.x, p.y)
    }

    override func keyDown(with event: NSEvent) {
        if let decision = outcomeForKey(event.charactersIgnoringModifiers, keyCode: event.keyCode) {
            state.decide(decision)
        }
    }
}

@MainActor
private func showPanel(_ state: ConfirmState) -> NSPanel? {
    _ = NSApplication.shared
    guard let screen = NSScreen.screens.first else { return nil }
    let frame = NSRect(
        x: screen.frame.midX - cardW / 2, y: screen.frame.maxY - cardTop - cardH, width: cardW, height: cardH)
    let panel = ConfirmPanel(
        contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.title = "Eva — Confirm"
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.acceptsMouseMovedEvents = true
    // The highest level `foregroundWindow` still reports, so a focused card is recognized.
    panel.level = .modalPanel
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    let view = ConfirmHostingView(rootView: ConfirmCard(state: state))
    panel.contentView = view
    panel.makeFirstResponder(view)
    // On macOS the window id EvaDesktop compares against is the CGWindowID, which is `windowNumber`.
    if panel.windowNumber > 0 { setConfirmDialogHwnd(panel.windowNumber) }
    panel.orderFrontRegardless()
    return panel
}

private func escapeIsDown() -> Bool {
    CGEventSource.keyState(.combinedSessionState, key: 53)
}

/// Runs a nested event loop on the main thread until the card is answered.
@MainActor
private func runOnMainThread(_ state: ConfirmState) -> ConfirmOutcome {
    defer { state.close() }
    guard let panel = showPanel(state) else { return .denied }
    defer { panel.orderOut(nil); panel.close() }
    while state.outcome == nil {
        if let event = NSApp.nextEvent(
            matching: .any, until: Date(timeIntervalSinceNow: pollInterval), inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
        state.tick(escDown: escapeIsDown())
    }
    return state.outcome ?? .denied
}

private final class Handoff: @unchecked Sendable {
    let lock = NSLock()
    var started = false
    var abandoned = false
    var outcome = ConfirmOutcome.denied
    let began = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
}

@MainActor
private func poll(_ state: ConfirmState, _ panel: NSPanel, _ handoff: Handoff) {
    state.tick(escDown: escapeIsDown())
    if let outcome = state.outcome {
        panel.orderOut(nil)
        panel.close()
        state.close()
        handoff.lock.withLock { handoff.outcome = outcome }
        handoff.done.signal()
    } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            MainActor.assumeIsolated { poll(state, panel, handoff) }
        }
    }
}

private let oneAtATime = NSLock()
@MainActor private var mainThreadPromptActive = false

/// Shows the popup without voice or hub context (MCP, CLI).
public func requestHumanConfirmation(_ request: ConfirmRequest) -> ConfirmOutcome {
    requestHumanConfirmationLive(request, voice: nil, hub: nil)
}

/// Shows the popup with spoken Yes/No approval, Stop/Esc cancellation and "Bypass all", and blocks
/// until it is answered. Off the main thread this needs a running main run loop, and denies if the
/// main thread does not respond. Anything that goes wrong denies.
public func requestHumanConfirmationLive(
    _ request: ConfirmRequest, voice: VoiceEngine?, hub: SteeringHub?
) -> ConfirmOutcome {
    if Thread.isMainThread {
        return MainActor.assumeIsolated {
            if mainThreadPromptActive { return .denied }
            mainThreadPromptActive = true
            defer { mainThreadPromptActive = false }
            return runOnMainThread(ConfirmState(request, voice: voice, hub: hub))
        }
    }
    oneAtATime.lock()
    defer { oneAtATime.unlock() }
    let handoff = Handoff()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            let proceed = handoff.lock.withLock { () -> Bool in
                if handoff.abandoned { return false }
                handoff.started = true
                return true
            }
            guard proceed else { return }
            handoff.began.signal()
            let state = ConfirmState(request, voice: voice, hub: hub)
            guard let panel = showPanel(state) else {
                state.close()
                handoff.done.signal()
                return
            }
            poll(state, panel, handoff)
        }
    }
    if handoff.began.wait(timeout: .now() + 10) == .timedOut {
        let started = handoff.lock.withLock { () -> Bool in
            if !handoff.started { handoff.abandoned = true }
            return handoff.started
        }
        if !started { return .denied }
    }
    handoff.done.wait()
    return handoff.lock.withLock { handoff.outcome }
}
