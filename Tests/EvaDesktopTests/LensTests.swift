import EvaAccessibility
import Foundation
import Testing
@testable import EvaDesktop

private func p(_ x: Int, _ y: Int) -> PixelPoint { PixelPoint(x, y) }

@Test func classifiesPointCircleArrowAndMultiselectWithNegativeMonitorCoords() throws {
    // Point on an upper/left negative-coordinate monitor
    let pt = try classifyLensStroke([p(-1200, -640), p(-1196, -638)])
    #expect(pt == .point(x: -1198, y: -639))

    // Arrow from the negative monitor to the primary one
    let arrow = try classifyLensStroke([p(-800, -400), p(-500, -250), p(-200, -100), p(120, 80)])
    #expect(arrow == .arrow(from: p(-800, -400), to: p(120, 80)))

    // Closed circle lasso on the negative monitor
    let loop = (0...24).map { i -> PixelPoint in
        let theta = 2.0 * Double.pi * Double(i) / 24.0
        return p(Int((-900.0 + 70.0 * cos(theta)).rounded()), Int((-500.0 + 45.0 * sin(theta)).rounded()))
    }
    let circle = try classifyLensStroke(loop)
    if case let .circle(cx, cy, _, _, _) = circle {
        #expect(abs(cx + 900) <= 2 && abs(cy + 500) <= 2)
    } else {
        Issue.record("expected a circle, got \(circle)")
    }

    // Multi-select combines bounds
    let multi = LensGesture.multiSelect(regions: [pt, circle])
    let b = multi.physicalBounds
    #expect(b.left <= -1214 && b.top <= -655 && b.right >= -830 && b.bottom >= -455)
    #expect(multi.toPreviewAnnotations("cyan").count >= 2)
}

@Test func detectsMixedDpiScalingAndInvalidatesMovedWindowMidSelection() {
    let monitor = MonitorBinding(monitorId: 42, dpiX: 144, dpiY: 144, scale: 1.5,
                                 monitorRect: Rect(left: -1920, top: 0, right: 0, bottom: 1080))
    let logical = monitor.toLogical(-1620, 150)
    #expect(abs(logical.x - 200) < 0.01)
    #expect(abs(logical.y - 100) < 0.01)

    let window = Rect(left: 100, top: 100, right: 1500, bottom: 900)
    let selection = LensSelection(
        id: 1, mode: .showMe, gesture: .point(x: 400, y: 300), monitor: monitor, windowHwnd: 777,
        windowTitle: "Blender 5.3", windowRectAtSelect: window, screenRevision: 5)
    #expect(selection.isStillValid(777, window, 4))
    // Window moved by 40px mid-selection
    #expect(!selection.isStillValid(777, Rect(left: 140, top: 100, right: 1540, bottom: 900), 4))
    // Different window took focus
    #expect(!selection.isStillValid(888, window, 4))
}

@Test func lensStoreAccumulatesMultiselectAndClearsOnEscape() {
    let store = EvaLensStore()
    store.appendGesture(.point(x: 100, y: 120), .doIt, 1)
    let merged = store.appendGesture(.point(x: 240, y: 120), .doIt, 2)
    if case let .multiSelect(regions) = merged.gesture {
        #expect(regions.count == 2)
    } else {
        Issue.record("expected a multi-select")
    }
    store.clear()
    #expect(store.current() == nil)
}
