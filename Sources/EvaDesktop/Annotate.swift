import AppKit
import EvaAccessibility
import EvaCore

public enum AnnotationItem: Codable, Equatable, Sendable {
    case box(x: Int, y: Int, width: Int, height: Int, color: String? = nil, label: String? = nil, fillAlpha: UInt8? = nil)
    case circle(cx: Int, cy: Int, rx: Int, ry: Int? = nil, color: String? = nil, label: String? = nil)
    case arrow(fromX: Int, fromY: Int, toX: Int, toY: Int, color: String? = nil, label: String? = nil)
    case line(points: [PixelPoint], color: String? = nil, width: Float? = nil)
    case label(x: Int, y: Int, text: String, color: String? = nil)

    private enum Key: String, CodingKey {
        case type, x, y, width, height, color, label, text, points, cx, cy, rx, ry
        case fillAlpha = "fill_alpha"
        case fromX = "from_x", fromY = "from_y", toX = "to_x", toY = "to_y"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        func int(_ key: Key) throws -> Int { Int(try c.decode(Int32.self, forKey: key)) }
        func string(_ key: Key) throws -> String? { try c.decodeIfPresent(String.self, forKey: key) }
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "box", "rect", "highlight":
            self = .box(x: try int(.x), y: try int(.y), width: try int(.width), height: try int(.height),
                        color: try string(.color), label: try string(.label),
                        fillAlpha: try c.decodeIfPresent(UInt8.self, forKey: .fillAlpha))
        case "circle", "oval", "ellipse":
            self = .circle(cx: try int(.cx), cy: try int(.cy), rx: try int(.rx),
                           ry: try c.decodeIfPresent(Int32.self, forKey: .ry).map(Int.init),
                           color: try string(.color), label: try string(.label))
        case "arrow":
            self = .arrow(fromX: try int(.fromX), fromY: try int(.fromY), toX: try int(.toX), toY: try int(.toY),
                          color: try string(.color), label: try string(.label))
        case "line", "polyline", "stroke", "freehand":
            self = .line(points: try c.decode([PixelPoint].self, forKey: .points), color: try string(.color),
                         width: try c.decodeIfPresent(Float.self, forKey: .width))
        case "label", "text", "callout":
            self = .label(x: try int(.x), y: try int(.y), text: try c.decode(String.self, forKey: .text),
                          color: try string(.color))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown variant `\(type)`")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        // Absent options are written as null.
        switch self {
        case let .box(x, y, width, height, color, label, fillAlpha):
            try c.encode("box", forKey: .type)
            try c.encode(x, forKey: .x); try c.encode(y, forKey: .y)
            try c.encode(width, forKey: .width); try c.encode(height, forKey: .height)
            try c.encode(color, forKey: .color); try c.encode(label, forKey: .label)
            try c.encode(fillAlpha, forKey: .fillAlpha)
        case let .circle(cx, cy, rx, ry, color, label):
            try c.encode("circle", forKey: .type)
            try c.encode(cx, forKey: .cx); try c.encode(cy, forKey: .cy)
            try c.encode(rx, forKey: .rx); try c.encode(ry, forKey: .ry)
            try c.encode(color, forKey: .color); try c.encode(label, forKey: .label)
        case let .arrow(fromX, fromY, toX, toY, color, label):
            try c.encode("arrow", forKey: .type)
            try c.encode(fromX, forKey: .fromX); try c.encode(fromY, forKey: .fromY)
            try c.encode(toX, forKey: .toX); try c.encode(toY, forKey: .toY)
            try c.encode(color, forKey: .color); try c.encode(label, forKey: .label)
        case let .line(points, color, width):
            try c.encode("line", forKey: .type)
            try c.encode(points, forKey: .points)
            try c.encode(color, forKey: .color); try c.encode(width, forKey: .width)
        case let .label(x, y, text, color):
            try c.encode("label", forKey: .type)
            try c.encode(x, forKey: .x); try c.encode(y, forKey: .y)
            try c.encode(text, forKey: .text); try c.encode(color, forKey: .color)
        }
    }
}

// MARK: - Layout

/// A callout laid out once in screen coordinates, before the transparent surface is sized.
struct Callout: Equatable {
    var x: Int
    var y: Int
    var width: Int
    var text: String
    var color: (r: Int, g: Int, b: Int)

    static func == (a: Callout, b: Callout) -> Bool {
        a.x == b.x && a.y == b.y && a.width == b.width && a.text == b.text && a.color == b.color
    }
}

/// The display `(left, top, right, bottom)` that holds a point.
typealias ScreenLookup = (Int, Int) -> Rect?

func callout(_ item: AnnotationItem, _ face: Typography.Face?, _ screenAt: ScreenLookup) -> Callout? {
    let x: Int, top: Int, bottom: Int, label: String, color: String?, standalone: Bool
    switch item {
    case let .box(bx, by, _, height, c, l, _):
        guard let l else { return nil }
        (x, top, bottom, label, color, standalone) = (bx, by, by + height, l, c, false)
    case let .circle(cx, cy, rx, ry, c, l):
        guard let l else { return nil }
        let r = abs(ry ?? rx)
        (x, top, bottom, label, color, standalone) = (cx - abs(rx), cy - r, cy + r, l, c, false)
    case let .arrow(fx, fy, _, _, c, l):
        guard let l else { return nil }
        (x, top, bottom, label, color, standalone) = (fx, fy, fy, l, c, false)
    case let .label(lx, ly, text, c):
        (x, top, bottom, label, color, standalone) = (lx, ly, ly, text, c, true)
    case .line:
        return nil
    }
    var text = label.splitWhitespace().joined(separator: " ")
    if text.isEmpty { return nil }
    text = Typography.fit(text, 14, face, 340)
    let width = Int(Typography.measureText(text, 14, face).rounded(.up)) + 24
    var pos = Callout(x: x, y: standalone ? top : top - 38, width: width, text: text, color: parseColor(color))
    if let screen = screenAt(x, top) {
        pos.x = min(max(x, screen.left + 6), max(screen.right - width - 6, screen.left + 6))
        if !standalone && pos.y < screen.top + 6 { pos.y = bottom + 8 }
        pos.y = min(max(pos.y, screen.top + 6), max(screen.bottom - 36, screen.top + 6))
    }
    return pos
}

/// The overlay surface `(x, y, width, height)` needed for `items`, callouts included.
public func computeBounds(_ items: [AnnotationItem]) -> ScreenArea? {
    let labels = items.compactMap { callout($0, Typography.inter(true), displayAt) }
    return bounds(items, labels)
}

func bounds(_ items: [AnnotationItem], _ labels: [Callout]) -> ScreenArea? {
    var l = Int.max, t = Int.max, r = Int.min, b = Int.min
    func include(_ x: Int, _ y: Int) {
        l = min(l, x)
        t = min(t, y)
        r = max(r, x)
        b = max(b, y)
    }
    for item in items {
        switch item {
        case let .box(x, y, width, height, _, _, _):
            include(x, y)
            include(x + max(width, 6), y + max(height, 6))
        case let .circle(cx, cy, rx, ry, _, _):
            let ry = max(abs(ry ?? rx), 6)
            include(cx - abs(rx), cy - ry)
            include(cx + abs(rx), cy + ry)
        case let .arrow(fx, fy, tx, ty, _, _):
            include(fx, fy)
            include(tx, ty)
        case let .line(points, _, _):
            for p in points { include(p.x, p.y) }
        case .label:
            break
        }
    }
    for label in labels {
        include(label.x, label.y)
        include(label.x + label.width, label.y + 30)
    }
    if l == Int.max { return nil }
    return ScreenArea(left: l - 20, top: t - 20, width: min(max(r - l + 40, 16), 3840), height: min(max(b - t + 40, 16), 2160))
}

/// Accent colour for an annotation: `#rrggbb` or a colour name.
public func parseColor(_ name: String?) -> (r: Int, g: Int, b: Int) {
    guard let raw = name?.trimmed(), !raw.isEmpty else { return (65, 124, 237) }
    if let hex = raw.strippingPrefix("#"), hex.utf8.count == 6, hex.allSatisfy(\.isASCII) {
        let digits = Array(hex.utf8).map { String(UnicodeScalar($0)) }
        if let r = UInt8(digits[0] + digits[1], radix: 16),
           let g = UInt8(digits[2] + digits[3], radix: 16),
           let b = UInt8(digits[4] + digits[5], radix: 16) {
            return (Int(r), Int(g), Int(b))
        }
    }
    switch raw.asciiLowercased() {
    case "green", "lime", "emerald": return (34, 197, 94)
    case "yellow", "amber", "gold": return (250, 204, 21)
    case "orange": return (251, 146, 60)
    case "red", "crimson": return (239, 68, 68)
    case "pink", "magenta", "rose": return (236, 72, 153)
    case "purple", "violet": return (168, 85, 247)
    case "white": return (248, 250, 252)
    case "blue", "cyan", "sky": return (56, 189, 248)
    default: return (56, 189, 248)
    }
}

// MARK: - Drawing

private func ellipsePath(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> CGPath {
    CGPath(ellipseIn: CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2), transform: nil)
}

/// Draws into a top-left context whose origin is the screen point `(ox, oy)`.
func drawAnnotations(_ context: CGContext, _ items: [AnnotationItem], _ labels: [Callout], _ ox: Int, _ oy: Int, _ face: Typography.Face?) {
    func point(_ x: Int, _ y: Int) -> CGPoint { CGPoint(x: x - ox, y: y - oy) }
    for item in items {
        switch item {
        case let .box(x, y, width, height, color, _, fillAlpha):
            let c = parseColor(color)
            let origin = point(x, y)
            // Translucent highlight fill + crisp accent outline
            let path = roundedRect(origin.x, origin.y, CGFloat(max(width, 6)), CGFloat(max(height, 6)), 7)
            context.fill(path, rgba(c.r, c.g, c.b, Int(fillAlpha ?? 18)))
            context.stroke(path, rgba(c.r, c.g, c.b, 245), width: 2)

        case let .circle(cx, cy, rx, ry, color, _):
            let c = parseColor(color)
            let center = point(cx, cy)
            let path = ellipsePath(center.x, center.y, CGFloat(max(abs(rx), 6)), CGFloat(max(abs(ry ?? rx), 6)))
            context.fill(path, rgba(c.r, c.g, c.b, 17))
            context.stroke(path, rgba(c.r, c.g, c.b, 245), width: 2)

        case let .arrow(fx, fy, tx, ty, color, _):
            let c = parseColor(color)
            let start = point(fx, fy), end = point(tx, ty)
            let dx = end.x - start.x, dy = end.y - start.y
            let len = max(hypot(dx, dy), 1)
            let ux = dx / len, uy = dy / len
            let headLen = min(13, len * 0.45)
            let headW: CGFloat = 6.5
            let shaft = CGMutablePath()
            shaft.move(to: start)
            shaft.addLine(to: CGPoint(x: end.x - ux * (headLen * 0.7), y: end.y - uy * (headLen * 0.7)))
            context.stroke(shaft, rgba(c.r, c.g, c.b, 250), width: 2.6, cap: .round)

            // Crisp filled arrowhead
            let bx = end.x - ux * headLen, by = end.y - uy * headLen
            let px = -uy * headW, py = ux * headW
            let head = CGMutablePath()
            head.move(to: end)
            head.addLine(to: CGPoint(x: bx + px, y: by + py))
            head.addLine(to: CGPoint(x: bx - px, y: by - py))
            head.closeSubpath()
            context.fill(head, rgba(c.r, c.g, c.b))

        case let .line(points, color, width):
            if points.count < 2 { continue }
            let c = parseColor(color)
            let path = CGMutablePath()
            path.addLines(between: points.map { point($0.x, $0.y) })
            context.stroke(path, rgba(c.r, c.g, c.b, 245), width: CGFloat(min(max(width ?? 4, 1.5), 24)),
                           cap: .round, join: .round)

        case .label:
            break
        }
    }
    for label in labels {
        let origin = point(label.x, label.y)
        let w = CGFloat(label.width)
        let layers: [(spread: CGFloat, dy: CGFloat, alpha: Int)] = [(4, 2, 12), (2, 1, 21), (1, 1, 32)]
        for layer in layers {
            let s = layer.spread
            context.fill(roundedRect(origin.x - s, origin.y + layer.dy - s, w + s * 2, 30 + s * 2, 8 + s),
                         rgba(0, 0, 0, layer.alpha))
        }
        let path = roundedRect(origin.x, origin.y, w, 30, 8)
        context.fill(path, rgba(15 + label.color.r / 24, 15 + label.color.g / 24, 15 + label.color.b / 24))
        context.stroke(path, rgba(255, 255, 255, 65), width: 1)
        if let face {
            Typography.drawText(in: context, face, label.text, 14, origin.x + 12, origin.y + 20, rgba(250, 250, 251))
        }
    }
}

/// Offscreen rendering, for previews and tests.
func renderAnnotations(_ items: [AnnotationItem], _ face: Typography.Face?, _ screenAt: ScreenLookup = displayAt) -> (x: Int, y: Int, pixmap: Pixmap)? {
    let labels = items.compactMap { callout($0, face, screenAt) }
    guard let area = bounds(items, labels), var pixmap = Pixmap(area.width, area.height) else { return nil }
    pixmap.draw { drawAnnotations($0, items, labels, area.left, area.top, face) }
    return (area.left, area.top, pixmap)
}

/// Writes a sample annotation to a PNG file.
public func previewAnnotations(_ path: String) throws {
    let item = AnnotationItem.box(x: 150, y: 180, width: 268, height: 36, label: "Quarterly report.pdf")
    guard let rendered = renderAnnotations([item], Typography.inter(true)) else { throw EvaError("No annotation") }
    try rendered.pixmap.pngData().write(to: URL(fileURLWithPath: path))
}

// MARK: - Overlay

@MainActor
private final class AnnotationOverlay {
    static let shared = AnnotationOverlay()
    private var panel: NSPanel?
    private var view: OverlayView?
    private var items: [AnnotationItem] = []
    private var expiry: DispatchWorkItem?

    func show(_ new: [AnnotationItem], _ durationMs: UInt64, _ append: Bool) {
        items = append ? items + new : new
        expiry?.cancel()
        expiry = nil
        if durationMs != 0 {
            let work = DispatchWorkItem { MainActor.assumeIsolated { AnnotationOverlay.shared.clear() } }
            expiry = work
            let ms = Int(min(max(durationMs, 500), 120_000))
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: work)
        }
        let face = Typography.inter(true)
        let shown = items
        let labels = shown.compactMap { callout($0, face, displayAt) }
        guard let area = bounds(shown, labels) else { return }
        if panel == nil { (panel, view) = newOverlayPanel("Eva Screen Annotations") }
        guard let panel, let view else { return }
        panel.setFrame(appkitRect(area.left, area.top, area.width, area.height), display: false)
        view.painter = { drawAnnotations($0, shown, labels, area.left, area.top, face) }
        view.needsDisplay = true
        panel.orderFrontRegardless()
    }

    func clear() {
        items = []
        expiry?.cancel()
        expiry = nil
        panel?.orderOut(nil)
    }
}

private let annotationOverlayUsed = AtomicFlag()

/// Draws click-through highlights, boxes, circles, arrows, freehand lines, and callout labels
/// over the desktop without stealing focus or blocking input.
///
/// `durationMs == 0` persists until `clearScreenAnnotations()` is called.
@discardableResult
public func showScreenAnnotations(_ items: [AnnotationItem], _ durationMs: UInt64, _ append: Bool) throws -> Int {
    if items.isEmpty { throw EvaError("annotate_screen requires at least one annotation item") }
    annotationOverlayUsed.store(true)
    onMain { AnnotationOverlay.shared.show(items, durationMs, append) }
    return items.count
}

/// Immediately hides and clears all active on-screen annotations.
public func clearScreenAnnotations() {
    if annotationOverlayUsed.load() {
        onMain { AnnotationOverlay.shared.clear() }
    }
}
