// ScreenCaptureKit capture. Bounds are global points, output is whatever pixel size is asked for.
import AppKit
import EvaAccessibility
import EvaCore
import ScreenCaptureKit

private let recordingHelp = "Screen Recording permission is off. Open System Settings > Privacy & Security > Screen & System Audio Recording, enable the app running Eva (your terminal when started from one), then restart it."
private let captureTimeout = DispatchTimeInterval.seconds(4)

public func canRecordScreen() -> Bool { CGPreflightScreenCaptureAccess() }

/// Shows the system permission prompt when access is missing.
@discardableResult
public func requestScreenRecording() -> Bool { CGRequestScreenCaptureAccess() }

private func ltrb(_ r: CGRect) -> Rect {
    let (l, t) = (pixelInt(r.origin.x.rounded(.towardZero)), pixelInt(r.origin.y.rounded(.towardZero)))
    return Rect(left: l, top: t, right: l + pixelInt(r.width.rounded(.towardZero)),
                bottom: t + pixelInt(r.height.rounded(.towardZero)))
}

/// Main display first.
private func displays() -> [(id: CGDirectDisplayID, bounds: Rect)] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &count)
    return ids.prefix(Int(count)).map { ($0, ltrb(CGDisplayBounds($0))) }
}

func distance(_ b: Rect, _ x: Int, _ y: Int) -> Int {
    let dx = max(b.left - x, x - (b.right - 1), 0)
    let dy = max(b.top - y, y - (b.bottom - 1), 0)
    return dx * dx + dy * dy
}

/// The display nearest to a point.
func displayAt(_ x: Int, _ y: Int) -> Rect? { displayWithIdAt(x, y)?.bounds }

func displayWithIdAt(_ x: Int, _ y: Int) -> (id: CGDirectDisplayID, bounds: Rect)? {
    displays().min { distance($0.bounds, x, y) < distance($1.bounds, x, y) }
}

/// Screen geometry is only read. Waiting for the main thread here could deadlock a blocked caller.
private func readingScreens<T>(_ body: @MainActor () -> T) -> T {
    withoutActuallyEscaping(body) { unsafeBitCast($0, to: (() -> T).self)() }
}

/// The display area left over by the menu bar and Dock.
func usableScreenAt(_ x: Int, _ y: Int) -> Rect {
    let full = displayAt(x, y) ?? Rect(left: 0, top: 0, right: 1440, bottom: 900)
    let mainHeight = CGDisplayBounds(CGMainDisplayID()).size.height
    let screens = readingScreens { NSScreen.screens.map { (frame: $0.frame, visible: $0.visibleFrame) } }
    for screen in screens
    where Int(screen.frame.origin.x) == full.left
        && Int(mainHeight - screen.frame.origin.y - screen.frame.size.height) == full.top {
        let v = screen.visible
        let top = Int(mainHeight - v.origin.y - v.size.height)
        let left = Int(v.origin.x)
        return Rect(left: left, top: top, right: left + Int(v.size.width), bottom: top + Int(v.size.height))
    }
    return full
}

func foregroundHwnd() -> Int? { foregroundWindow()?.hwnd }

/// `nil` for a window too small to be useful.
func windowArea(_ hwnd: Int) -> ScreenArea? {
    guard let r = windowInfo(hwnd)?.rect, r.width > 40, r.height > 40 else { return nil }
    return ScreenArea(left: r.left, top: r.top, width: r.width, height: r.height)
}

func primaryScreen() -> ScreenArea {
    let r = CGDisplayBounds(CGMainDisplayID())
    return ScreenArea(left: 0, top: 0, width: Int(r.width), height: Int(r.height))
}

func screenOf(_ hwnd: Int) -> ScreenArea? {
    guard let a = windowArea(hwnd), let d = displayAt(a.left + a.width / 2, a.top + a.height / 2) else { return nil }
    return ScreenArea(left: d.left, top: d.top, width: d.right - d.left, height: d.bottom - d.top)
}

/// Carries a completion handler's result back to the waiting thread.
private final class Reply<T>: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var result: Result<T, EvaError>?

    func finish(_ value: T?, _ error: Error?) {
        result = value.map { .success($0) } ?? .failure(EvaError(error?.localizedDescription ?? "unknown error"))
        done.signal()
    }

    func wait(_ timeoutMessage: String) throws -> T {
        guard done.wait(timeout: .now() + captureTimeout) == .success, let result else {
            throw EvaError(timeoutMessage)
        }
        switch result {
        case let .success(value): return value
        case let .failure(error): throw EvaError("Screen capture failed: \(error)")
        }
    }
}

/// Listing displays takes far longer than a capture, so keep one filter per display.
private final class Filters: @unchecked Sendable {
    static let shared = Filters()
    private let lock = NSLock()
    private var filters: [CGDirectDisplayID: (bounds: Rect, filter: SCContentFilter)] = [:]

    func filter(for display: CGDirectDisplayID, _ bounds: Rect) throws -> SCContentFilter {
        try lock.withLock {
            if let found = filters[display], found.bounds == bounds { return found.filter }
            let reply = Reply<SCShareableContent>()
            SCShareableContent.getWithCompletionHandler { reply.finish($0, $1) }
            let content = try reply.wait("macOS did not list the displays in time")
            guard let shared = content.displays.first(where: { $0.displayID == display }) else {
                throw EvaError("The display is no longer connected")
            }
            let filter = SCContentFilter(display: shared, excludingWindows: [])
            filters[display] = (bounds, filter)
            return filter
        }
    }

    func clear() { lock.withLock { filters = [:] } }
}

/// `(source rect inside the display, target rect inside the output)`. `nil` when they never meet.
func visiblePart(_ region: ScreenArea, _ display: Rect, _ out: (width: Int, height: Int)) -> (source: ScreenArea, target: ScreenArea)? {
    let (l, t) = (max(region.left, display.left), max(region.top, display.top))
    let r = min(region.left + region.width, display.right)
    let b = min(region.top + region.height, display.bottom)
    if r <= l || b <= t { return nil }
    func scale(_ v: Int, _ from: Int, _ to: Int) -> Int { Int((Double(v) * Double(to) / Double(from)).rounded()) }
    let x = scale(l - region.left, region.width, out.width), y = scale(t - region.top, region.height, out.height)
    let w = scale(r - region.left, region.width, out.width) - x
    let h = scale(b - region.top, region.height, out.height) - y
    return (ScreenArea(left: l - display.left, top: t - display.top, width: r - l, height: b - t),
            ScreenArea(left: x, top: y, width: max(w, 1), height: max(h, 1)))
}

/// Tightly packed top-down BGRA. Anything outside the display stays black.
// shortcut: a region across two displays shows only the larger part, composite both when that matters
func captureScaledBgra(_ targetHwnd: Int?, _ region: ScreenArea, _ outW: Int, _ outH: Int) throws -> [UInt8] {
    if !canRecordScreen() { throw EvaError(recordingHelp) }
    let parts = displays().compactMap { d in
        visiblePart(region, d.bounds, (outW, outH)).map { (display: d, part: $0) }
    }
    guard let best = parts.max(by: {
        $0.part.source.width * $0.part.source.height < $1.part.source.width * $1.part.source.height
    }) else { throw EvaError("Capture area is outside every display") }

    let filter = try Filters.shared.filter(for: best.display.id, best.display.bounds)
    let image: CGImage
    do {
        image = try capture(filter, best.part.source, best.part.target.width, best.part.target.height)
    } catch {
        Filters.shared.clear()
        throw error
    }

    let target = best.part.target
    var pixels = [UInt8](repeating: 0, count: outW * outH * 4)
    let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
        guard let context = CGContext(
            data: raw.baseAddress, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: outW * 4,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return false }
        context.draw(image, in: CGRect(x: target.left, y: outH - target.top - target.height,
                                       width: target.width, height: target.height))
        return true
    }
    if !drawn { throw EvaError("macOS could not allocate the screenshot") }
    return pixels
}

private func capture(_ filter: SCContentFilter, _ source: ScreenArea, _ w: Int, _ h: Int) throws -> CGImage {
    let config = SCStreamConfiguration()
    config.sourceRect = CGRect(x: source.left, y: source.top, width: source.width, height: source.height)
    config.width = w
    config.height = h
    config.scalesToFit = true
    config.showsCursor = false
    let reply = Reply<CGImage>()
    SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { reply.finish($0, $1) }
    return try reply.wait("macOS did not return a screenshot in time")
}
