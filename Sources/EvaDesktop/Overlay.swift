import AppKit
import EvaCore

private let canvasW = 340
private let canvasH = 120
private let cursorTipX = 40
private let cursorTipY = 40
private let frameInterval = DispatchTimeInterval.milliseconds(14)

public struct CursorState: Sendable {
    public var x: Int
    public var y: Int
    public var label: String
    public var visible: Bool

    public init(x: Int, y: Int, label: String, visible: Bool) {
        self.x = x
        self.y = y
        self.label = label
        self.visible = visible
    }
}

/// One glide of the overlay pointer.
struct Motion {
    var start: ContinuousClock.Instant
    var from: (x: Float, y: Float)
    var to: (x: Float, y: Float)
    var duration: Float
    var label: String
    var ripple: Bool
    var tracking: Bool

    func sample(_ now: ContinuousClock.Instant) -> (pos: (x: Float, y: Float), pulse: Float, alpha: Float) {
        let ms = Float(max(start.duration(to: now), .zero).seconds * 1000)
        let t = min(ms / duration, 1)
        let rest = 1 - t
        let u = 1 - rest * rest * rest
        let (dx, dy) = (to.x - from.x, to.y - from.y)
        let arc: Float = tracking ? 0 : 4 * u * (1 - u) * min(0.085, 48 / max(hypot(dx, dy), 1))
        let pos = (x: from.x + dx * u - dy * arc, y: from.y + dy * u + dx * arc)
        let arrival = ms - duration
        let pulse: Float = ripple ? min(max(arrival / 320, 0), 1) : 0
        let alpha = min(max((820 - arrival) / 190, 0), 1)
        return (pos, pulse, alpha)
    }
}

/// The animation state, free of any window.
struct CursorTimeline {
    var motion: Motion?
    private var pending: (x: Float, y: Float)?

    mutating func glide(_ x: Int, _ y: Int, _ durationMs: UInt64, _ label: String, _ ripple: Bool, at now: ContinuousClock.Instant) {
        let to = (x: Float(x), y: Float(y))
        let from = motion.map { $0.sample(now).pos } ?? (x: to.x - 76, y: to.y + 40)
        motion = Motion(start: now, from: from, to: to, duration: Float(min(max(durationMs, 85), 340)),
                        label: label, ripple: ripple, tracking: false)
        pending = nil
    }

    mutating func follow(_ x: Int, _ y: Int) { pending = (Float(x), Float(y)) }

    mutating func clear() {
        motion = nil
        pending = nil
    }

    /// The frame to show now, or `nil` once the pointer has faded out.
    mutating func tick(_ now: ContinuousClock.Instant) -> (x: Int, y: Int, label: String, pulse: Float, alpha: Float)? {
        guard var m = motion else { return nil }
        let (pos, pulse, alpha) = m.sample(now)
        if let target = pending {
            pending = nil
            m.from = pos
            m.to = target
            m.start = now
            m.duration = 47
            m.ripple = false
            m.tracking = true
        }
        guard alpha > 0 else {
            motion = nil
            return nil
        }
        motion = m
        return (Int(pos.x.rounded()), Int(pos.y.rounded()), m.label, pulse, alpha)
    }
}

/// Where the pointer tip sits inside the canvas, flipping near the right and bottom edges.
func cursorLayout(_ tipX: Int, _ tipY: Int, _ screen: (right: Int, bottom: Int)?) -> (left: Bool, above: Bool, tx: Int, ty: Int) {
    let left = screen.map { tipX > $0.right - 278 } ?? false
    let above = screen.map { tipY > $0.bottom - 58 } ?? false
    return (left, above, left ? canvasW - cursorTipX : cursorTipX, above ? canvasH - cursorTipY : cursorTipY)
}

struct CursorLook: Equatable {
    var label: String
    var pulse: Float
    var left: Bool
    var above: Bool
    var tx: Int
    var ty: Int
}

func drawCursor(_ context: CGContext, _ look: CursorLook) {
    let tx = CGFloat(look.tx), ty = CGFloat(look.ty)

    // 1. Expanding click ripple ring
    if look.pulse > 0.01 {
        let t = CGFloat(look.pulse)
        let radius = 8 + t * 28
        let alpha = min(max((1 - t) * 0.85, 0), 1)
        let circle = CGPath(ellipseIn: CGRect(x: tx - radius, y: ty - radius, width: radius * 2, height: radius * 2), transform: nil)
        context.stroke(circle, CGColor(srgbRed: 0.92, green: 0.92, blue: 0.95, alpha: alpha), width: 2.6 * (1 - t * 0.5))
    }

    // A fine contrasting edge keeps the pointer visible on light and dark surfaces.
    let arrow = CGMutablePath()
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: tx + x, y: ty + y) }
    arrow.move(to: p(0, 2))
    arrow.addQuadCurve(to: p(2.5, 0.8), control: p(0, -1))
    arrow.addLine(to: p(22, 15))
    arrow.addQuadCurve(to: p(20.5, 17.2), control: p(24, 17))
    arrow.addLine(to: p(13, 18))
    arrow.addQuadCurve(to: p(10, 20), control: p(11, 18))
    arrow.addLine(to: p(5.5, 26))
    arrow.addQuadCurve(to: p(2.8, 25), control: p(3, 29))
    arrow.closeSubpath()
    context.stroke(arrow, rgba(12, 12, 14, 235), width: 3)
    context.saveGState()
    context.addPath(arrow)
    context.clip()
    let colors = [rgba(255, 255, 255), rgba(249, 249, 250), rgba(194, 196, 202)] as CFArray
    if let gradient = CGGradient(colorsSpace: sRGB, colors: colors, locations: [0, 0.49, 1]) {
        context.drawLinearGradient(gradient, start: p(0, 0), end: p(4, 27),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    context.restoreGState()

    if look.label.trimmed().isEmpty { return }
    let face = Typography.inter(true)
    let size: CGFloat = 13.5
    let text = Typography.fit(look.label, size, face, 230)
    let pillW = (Typography.measureText(text, size, face) + 22).rounded(.up)
    let pillX = look.left ? tx - pillW - 14 : tx + 22
    let pillY = look.above ? ty - 37 : ty + 16
    let pill = roundedRect(pillX, pillY, pillW, 26, 8)
    context.fill(pill, rgba(22, 22, 24))
    context.stroke(pill, rgba(255, 255, 255, 58), width: 1.2)
    if let face {
        Typography.drawText(in: context, face, text, size, (pillX + 11).rounded(),
                            (pillY + 17.5).rounded(.towardZero), rgba(248, 248, 248))
    }
}

/// Owns the panel. Runs on the main thread and only ticks while the pointer is on screen.
@MainActor
private final class CursorPresenter {
    private var timeline = CursorTimeline()
    private var panel: NSPanel?
    private var view: OverlayView?
    private var timer: DispatchSourceTimer?
    private var look: CursorLook?
    private let hub: SteeringHub

    init(_ hub: SteeringHub) { self.hub = hub }

    func glide(_ x: Int, _ y: Int, _ durationMs: UInt64, _ label: String, _ ripple: Bool) {
        timeline.glide(x, y, durationMs, label, ripple, at: ContinuousClock().now)
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: frameInterval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        timer.resume()
        self.timer = timer
    }

    func follow(_ x: Int, _ y: Int) { timeline.follow(x, y) }

    func stop() {
        timeline.clear()
        timer?.cancel()
        timer = nil
        panel?.orderOut(nil)
    }

    func close() {
        stop()
        panel?.close()
        panel = nil
        view = nil
    }

    private func tick() {
        if panel?.isVisible == true && !isSyntheticEscapeActive() && escapeDown() { hub.requestCancel() }
        if hub.isCancelled { return stop() }
        guard let frame = timeline.tick(ContinuousClock().now) else { return stop() }
        if panel == nil { (panel, view) = newOverlayPanel("Eva Cursor") }
        guard let panel, let view else { return }
        let screen = displayAt(frame.x, frame.y).map { (right: $0.right, bottom: $0.bottom) }
        let at = cursorLayout(frame.x, frame.y, screen)
        let next = CursorLook(label: frame.label, pulse: frame.pulse, left: at.left, above: at.above, tx: at.tx, ty: at.ty)
        panel.setFrame(appkitRect(frame.x - at.tx, frame.y - at.ty, canvasW, canvasH), display: false)
        panel.alphaValue = CGFloat(frame.alpha)
        // Moving the panel is enough while the picture itself is unchanged.
        if look != next {
            look = next
            view.painter = { drawCursor($0, next) }
            view.needsDisplay = true
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}

/// The animated overlay pointer: smooth curved glide, click ripple, floating action pill, and
/// Escape to stop. Presentation runs independently and never delays input.
public final class CursorAnimator: @unchecked Sendable {
    private let hub: SteeringHub
    /// Touched on the main thread only.
    private var presenter: CursorPresenter?

    private init(_ hub: SteeringHub) { self.hub = hub }

    /// No window is made until the first glide.
    public static func start(hub: SteeringHub, humanOverride: Bool) -> CursorAnimator {
        CursorAnimator(hub)
    }

    private func onPresenter(_ work: @escaping @MainActor (CursorPresenter) -> Void) {
        onMain { [self] in
            if presenter == nil { presenter = CursorPresenter(hub) }
            work(presenter!)
        }
    }

    @discardableResult
    public func glideTo(_ x: Int, _ y: Int, _ durationMs: UInt64, _ label: String, _ ripple: Bool) -> Bool {
        if hub.isCancelled || (!isSyntheticEscapeActive() && escapeDown()) {
            hub.requestCancel()
            return false
        }
        onPresenter { $0.glide(x, y, durationMs, label, ripple) }
        return true
    }

    /// Track submitted gesture samples. The renderer coalesces them at frame rate.
    public func follow(_ x: Int, _ y: Int) {
        onPresenter { $0.follow(x, y) }
    }

    public func setLabel(_ label: String) {
        glideTo(96, 144, 165, label, false)
    }

    public func hide() {
        onPresenter { $0.stop() }
    }

    public func shutdown() {
        onPresenter { $0.close() }
    }

    deinit {
        if let presenter {
            onMain { presenter.close() }
        }
    }
}
