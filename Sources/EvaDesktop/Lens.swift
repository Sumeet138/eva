import EvaAccessibility
import EvaCore
import Foundation

public enum LensMode: String, Codable, Sendable {
    /// Circle or point at a control and ask what it does: a brief explanation, no click.
    case showMe = "show_me"
    /// Highlight the next control, wait for the user, advance when the screen changes.
    case assistMe = "assist_me"
    /// Structured selection input for an action. A gesture alone never grants authorization.
    case doIt = "do_it"
}

public indirect enum LensGesture: Codable, Equatable, Sendable {
    case point(x: Int, y: Int)
    case circle(cx: Int, cy: Int, rx: Int, ry: Int, bounds: Rect)
    case box(left: Int, top: Int, right: Int, bottom: Int)
    case arrow(from: PixelPoint, to: PixelPoint)
    case multiSelect(regions: [LensGesture])

    private enum Key: String, CodingKey { case kind, x, y, cx, cy, rx, ry, bounds, left, top, right, bottom, from, to, regions }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        func int(_ key: Key) throws -> Int { Int(try c.decode(Int32.self, forKey: key)) }
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "point": self = .point(x: try int(.x), y: try int(.y))
        case "circle":
            self = .circle(cx: try int(.cx), cy: try int(.cy), rx: try int(.rx), ry: try int(.ry),
                           bounds: try c.decode(RectTuple.self, forKey: .bounds).rect)
        case "box": self = .box(left: try int(.left), top: try int(.top), right: try int(.right), bottom: try int(.bottom))
        case "arrow":
            self = .arrow(from: try c.decode(PixelPoint.self, forKey: .from), to: try c.decode(PixelPoint.self, forKey: .to))
        case "multi_select": self = .multiSelect(regions: try c.decode([LensGesture].self, forKey: .regions))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown variant `\(kind)`")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case let .point(x, y):
            try c.encode("point", forKey: .kind)
            try c.encode(x, forKey: .x); try c.encode(y, forKey: .y)
        case let .circle(cx, cy, rx, ry, bounds):
            try c.encode("circle", forKey: .kind)
            try c.encode(cx, forKey: .cx); try c.encode(cy, forKey: .cy)
            try c.encode(rx, forKey: .rx); try c.encode(ry, forKey: .ry)
            try c.encode(RectTuple(bounds), forKey: .bounds)
        case let .box(left, top, right, bottom):
            try c.encode("box", forKey: .kind)
            try c.encode(left, forKey: .left); try c.encode(top, forKey: .top)
            try c.encode(right, forKey: .right); try c.encode(bottom, forKey: .bottom)
        case let .arrow(from, to):
            try c.encode("arrow", forKey: .kind)
            try c.encode(from, forKey: .from); try c.encode(to, forKey: .to)
        case let .multiSelect(regions):
            try c.encode("multi_select", forKey: .kind)
            try c.encode(regions, forKey: .regions)
        }
    }

    /// Bounding box enclosing this gesture (handles negative coordinates).
    public var physicalBounds: Rect {
        switch self {
        case let .point(x, y):
            return Rect(left: x - 16, top: y - 16, right: x + 16, bottom: y + 16)
        case let .circle(_, _, _, _, bounds):
            return bounds
        case let .box(left, top, right, bottom):
            return Rect(left: left, top: top, right: right, bottom: bottom)
        case let .arrow(from, to):
            return Rect(left: min(from.x, to.x) - 16, top: min(from.y, to.y) - 16,
                        right: max(from.x, to.x) + 16, bottom: max(from.y, to.y) + 16)
        case let .multiSelect(regions):
            let all = regions.map(\.physicalBounds)
            guard let l = all.map(\.left).min(), let t = all.map(\.top).min(),
                  let r = all.map(\.right).max(), let b = all.map(\.bottom).max()
            else { return Rect() }
            return Rect(left: l, top: t, right: r, bottom: b)
        }
    }

    /// Anchor used to resolve the display and target window.
    public var anchorPoint: PixelPoint {
        switch self {
        case let .point(x, y): return PixelPoint(x, y)
        case let .circle(cx, cy, _, _, _): return PixelPoint(cx, cy)
        case let .box(left, top, right, bottom): return PixelPoint((left + right) / 2, (top + bottom) / 2)
        case let .arrow(from, _): return from
        case let .multiSelect(regions): return regions.first?.anchorPoint ?? PixelPoint(0, 0)
        }
    }

    public func toPreviewAnnotations(_ color: String) -> [AnnotationItem] {
        switch self {
        case let .point(x, y):
            return [.circle(cx: x, cy: y, rx: 14, ry: 14, color: color, label: "Selected point")]
        case let .circle(cx, cy, rx, ry, _):
            return [.circle(cx: cx, cy: cy, rx: max(rx, 12), ry: max(ry, 12), color: color, label: "Eva Lens")]
        case let .box(left, top, right, bottom):
            return [.box(x: left, y: top, width: max(right - left, 12), height: max(bottom - top, 12),
                         color: color, label: "Eva Lens", fillAlpha: 24)]
        case let .arrow(from, to):
            return [
                .circle(cx: from.x, cy: from.y, rx: 10, ry: 10, color: color, label: "From"),
                .arrow(fromX: from.x, fromY: from.y, toX: to.x, toY: to.y, color: color, label: "To"),
            ]
        case let .multiSelect(regions):
            return regions.flatMap { $0.toPreviewAnnotations(color) }
        }
    }
}

public struct MonitorBinding: Codable, Equatable, Sendable {
    public var monitorId: Int
    public var dpiX: Int
    public var dpiY: Int
    public var scale: Float
    public var monitorRect: Rect

    public init(monitorId: Int, dpiX: Int, dpiY: Int, scale: Float, monitorRect: Rect) {
        self.monitorId = monitorId
        self.dpiX = dpiX
        self.dpiY = dpiY
        self.scale = scale
        self.monitorRect = monitorRect
    }

    private enum CodingKeys: String, CodingKey {
        case monitorId = "monitor_id", dpiX = "dpi_x", dpiY = "dpi_y", scale, monitorRect = "monitor_rect"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        monitorId = try c.decode(Int.self, forKey: .monitorId)
        dpiX = try c.decode(Int.self, forKey: .dpiX)
        dpiY = try c.decode(Int.self, forKey: .dpiY)
        scale = try c.decode(Float.self, forKey: .scale)
        monitorRect = try c.decode(RectTuple.self, forKey: .monitorRect).rect
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(monitorId, forKey: .monitorId)
        try c.encode(dpiX, forKey: .dpiX)
        try c.encode(dpiY, forKey: .dpiY)
        try c.encode(scale, forKey: .scale)
        try c.encode(RectTuple(monitorRect), forKey: .monitorRect)
    }

    /// The display under a point. Global points are already logical on macOS, so the scale is 1.
    public static func fromPhysicalPoint(_ x: Int, _ y: Int) -> MonitorBinding {
        let found = displayWithIdAt(x, y)
        return MonitorBinding(monitorId: Int(found?.id ?? 0), dpiX: 96, dpiY: 96, scale: 1.0,
                              monitorRect: found?.bounds ?? Rect(left: 0, top: 0, right: 1440, bottom: 900))
    }

    /// Converts a screen point to monitor-relative logical coordinates.
    public func toLogical(_ physX: Int, _ physY: Int) -> (x: Float, y: Float) {
        let s = max(scale, 0.5)
        return (Float(physX - monitorRect.left) / s, Float(physY - monitorRect.top) / s)
    }
}

private let nextLensId = Counter()

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func next() -> UInt64 {
        lock.withLock {
            value += 1
            return value
        }
    }
}

/// An Eva Lens selection bound to display, coordinates, window identity and screen revision.
public struct LensSelection: Codable, Equatable, Sendable {
    public var id: UInt64
    public var mode: LensMode
    public var gesture: LensGesture
    public var monitor: MonitorBinding
    public var windowHwnd: Int
    public var windowTitle: String
    /// The window edges when the selection was made.
    public var windowRectAtSelect: Rect
    public var screenRevision: UInt64
    /// Destination window when `gesture` is an arrow across windows.
    public var destWindowHwnd: Int?

    public init(
        id: UInt64, mode: LensMode, gesture: LensGesture, monitor: MonitorBinding, windowHwnd: Int,
        windowTitle: String, windowRectAtSelect: Rect, screenRevision: UInt64, destWindowHwnd: Int? = nil
    ) {
        self.id = id
        self.mode = mode
        self.gesture = gesture
        self.monitor = monitor
        self.windowHwnd = windowHwnd
        self.windowTitle = windowTitle
        self.windowRectAtSelect = windowRectAtSelect
        self.screenRevision = screenRevision
        self.destWindowHwnd = destWindowHwnd
    }

    private enum CodingKeys: String, CodingKey {
        case id, mode, gesture, monitor
        case windowHwnd = "window_hwnd", windowTitle = "window_title"
        case windowRectAtSelect = "window_rect_at_select", screenRevision = "screen_revision"
        case destWindowHwnd = "dest_window_hwnd"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UInt64.self, forKey: .id),
            mode: try c.decode(LensMode.self, forKey: .mode),
            gesture: try c.decode(LensGesture.self, forKey: .gesture),
            monitor: try c.decode(MonitorBinding.self, forKey: .monitor),
            windowHwnd: try c.decode(Int.self, forKey: .windowHwnd),
            windowTitle: try c.decode(String.self, forKey: .windowTitle),
            windowRectAtSelect: try c.decode(RectTuple.self, forKey: .windowRectAtSelect).rect,
            screenRevision: try c.decode(UInt64.self, forKey: .screenRevision),
            destWindowHwnd: try c.decodeIfPresent(Int.self, forKey: .destWindowHwnd))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(mode, forKey: .mode)
        try c.encode(gesture, forKey: .gesture)
        try c.encode(monitor, forKey: .monitor)
        try c.encode(windowHwnd, forKey: .windowHwnd)
        try c.encode(windowTitle, forKey: .windowTitle)
        try c.encode(RectTuple(windowRectAtSelect), forKey: .windowRectAtSelect)
        try c.encode(screenRevision, forKey: .screenRevision)
        try c.encodeIfPresent(destWindowHwnd, forKey: .destWindowHwnd)
    }

    public static func build(
        _ mode: LensMode, _ gesture: LensGesture, _ windowHwnd: Int, _ windowTitle: String,
        _ windowRect: Rect, _ screenRevision: UInt64
    ) -> LensSelection {
        let anchor = gesture.anchorPoint
        var dest: Int?
        if case let .arrow(_, to) = gesture { dest = windowAt(to.x, to.y)?.window }
        return LensSelection(
            id: nextLensId.next(), mode: mode, gesture: gesture,
            monitor: .fromPhysicalPoint(anchor.x, anchor.y), windowHwnd: windowHwnd,
            windowTitle: windowTitle, windowRectAtSelect: windowRect, screenRevision: screenRevision,
            destWindowHwnd: dest)
    }

    /// Whether the bound window stayed in place and active.
    public func isStillValid(_ currentWindowHwnd: Int, _ currentWindowRect: Rect, _ tolerancePx: Int) -> Bool {
        if windowHwnd != 0 && currentWindowHwnd != windowHwnd { return false }
        let a = windowRectAtSelect, b = currentWindowRect
        return abs(a.left - b.left) <= tolerancePx && abs(a.top - b.top) <= tolerancePx
            && abs(a.right - b.right) <= tolerancePx && abs(a.bottom - b.bottom) <= tolerancePx
    }

    /// Shows the click-through selection preview on screen.
    @discardableResult
    public func showPreview() throws -> Int {
        try showScreenAnnotations(gesture.toPreviewAnnotations("cyan"), 12_000, false)
    }

    /// Captures ONLY the selected region after hiding the annotation overlay, so Eva's own UI
    /// never contaminates the image. Call off the main thread so the hide can be drawn.
    public func captureCropHidingOverlay(_ resolution: ScreenResolution, _ padPx: Int, _ restorePreview: Bool) throws -> ScreenshotResult {
        clearScreenAnnotations()
        Thread.sleep(forTimeInterval: 0.028)

        let b = gesture.physicalBounds
        let pad = min(max(padPx, 0), 120)
        defer { if restorePreview { _ = try? showPreview() } }
        return try captureScreenshot(resolution, .region(
            left: b.left - pad, top: b.top - pad,
            width: max(b.right - b.left + pad * 2, 32), height: max(b.bottom - b.top + pad * 2, 32)))
    }
}

/// Classifies a freehand stroke into a point, circle, box or arrow.
public func classifyLensStroke(_ points: [PixelPoint]) throws -> LensGesture {
    guard let first = points.first, let last = points.last else { throw EvaError("Eva Lens stroke has no points") }
    var minX = first.x, minY = first.y, maxX = first.x, maxY = first.y
    var pathLen = 0.0
    for (a, b) in zip(points, points.dropFirst()) {
        minX = min(minX, b.x)
        minY = min(minY, b.y)
        maxX = max(maxX, b.x)
        maxY = max(maxY, b.y)
        pathLen += hypot(Double(b.x - a.x), Double(b.y - a.y))
    }

    let width = maxX - minX, height = maxY - minY
    let diag = hypot(Double(width), Double(height))
    if diag < 18.0 || pathLen < 22.0 {
        return .point(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
    }

    let endGap = hypot(Double(last.x - first.x), Double(last.y - first.y))
    let straightness = endGap / max(pathLen, 1.0)

    // Directional open stroke from source to destination.
    if straightness >= 0.58 && endGap >= 36.0 {
        return .arrow(from: first, to: last)
    }

    // Closed or looped lasso.
    if endGap <= diag * 0.55 || points.count >= 6 {
        return .circle(cx: (minX + maxX) / 2, cy: (minY + maxY) / 2, rx: max(width / 2, 12), ry: max(height / 2, 12),
                       bounds: Rect(left: minX, top: minY, right: maxX, bottom: maxY))
    }
    return .box(left: minX, top: minY, right: maxX, bottom: maxY)
}

/// Thread-safe holder for the current Eva Lens selection (multi-select and Esc clear).
public final class EvaLensStore: @unchecked Sendable {
    private let lock = NSLock()
    private var active: LensSelection?

    public init() {}

    public func set(_ selection: LensSelection) {
        lock.withLock { active = selection }
    }

    /// Appends another gesture to the selection, turning it into a multi-select.
    @discardableResult
    public func appendGesture(_ gesture: LensGesture, _ mode: LensMode, _ screenRevision: UInt64) -> LensSelection {
        lock.withLock {
            if var existing = active {
                if case var .multiSelect(regions) = existing.gesture {
                    regions.append(gesture)
                    existing.gesture = .multiSelect(regions: regions)
                } else {
                    existing.gesture = .multiSelect(regions: [existing.gesture, gesture])
                }
                existing.mode = mode
                existing.screenRevision = screenRevision
                active = existing
                return existing
            }
            let anchor = gesture.anchorPoint
            let hwnd = windowAt(anchor.x, anchor.y)?.window ?? 0
            // Stored as `(left, top, width, height)` for a new selection.
            let rect = windowArea(hwnd).map { Rect(left: $0.left, top: $0.top, right: $0.width, bottom: $0.height) } ?? Rect()
            let selection = LensSelection.build(mode, gesture, hwnd, "", rect, screenRevision)
            active = selection
            return selection
        }
    }

    public func current() -> LensSelection? {
        lock.withLock { active }
    }

    /// Esc clears the selection and hides the preview overlay.
    public func clear() {
        lock.withLock { active = nil }
        clearScreenAnnotations()
    }
}
