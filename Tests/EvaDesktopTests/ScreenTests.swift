import EvaAccessibility
import Foundation
import Testing
@testable import EvaDesktop

@Test func parsesSub480pResolutionsAndPreservesAspectRatio() {
    #expect(ScreenResolution.fromStrLoose("96p") == .p96)
    #expect(ScreenResolution.fromStrLoose("144p") == .p144)
    #expect(ScreenResolution.fromStrLoose("120") == .p144)
    #expect(ScreenResolution.fromStrLoose("240p") == .p240)
    #expect(ScreenResolution.fromStrLoose("360p") == .p360)
    #expect(ScreenResolution.fromStrLoose("480p") == .p480)
    #expect(ScreenResolution.fromStrLoose("720p") == .p720)

    let (w, h) = fitDimensions(3862, 2110, 256, 144)
    #expect(w <= 256 && h <= 144 && w >= 240)
}

@Test func cropsAWindowHangingOffADisplayToTheLeft() throws {
    let display = Rect(left: -1000, top: 0, right: 0, bottom: 800)
    // Half of the window is past the left edge of that display.
    let part = try #require(visiblePart(ScreenArea(left: -1100, top: 100, width: 200, height: 100), display, (100, 50)))
    #expect(part.source == ScreenArea(left: 0, top: 100, width: 100, height: 100))
    #expect(part.target == ScreenArea(left: 50, top: 0, width: 50, height: 50))
    #expect(visiblePart(ScreenArea(left: 10, top: 10, width: 50, height: 50), display, (50, 50)) == nil)
}

@Test func nearestDisplayOwnsPointsOutsideEveryScreen() {
    #expect(distance(Rect(left: 0, top: 0, right: 100, bottom: 100), 50, 50) == 0)
    #expect(distance(Rect(left: 0, top: 0, right: 100, bottom: 100), 130, 50)
        < distance(Rect(left: -100, top: 0, right: 0, bottom: 100), 130, 50))
}

@Test func flipsToAppkitCoordinatesOnAnyDisplay() {
    func at(_ x: Int, _ y: Int) -> CGPoint { flip(x, y, 100, 50, 1080.0).origin }
    #expect(at(0, 0) == CGPoint(x: 0, y: 1030))
    #expect(at(0, 1030).y == 0)
    // A display above the main one has negative top-left coordinates.
    #expect(at(-300, -900).y == 1930)
}

@Test func glideReachesTargetBeforePulseAndFadesEvenWithoutHide() {
    let start = ContinuousClock().now
    let m = Motion(start: start, from: (10, 20), to: (-600, 90), duration: 180,
                   label: "Test", ripple: true, tracking: false)
    #expect(m.sample(start).pos == m.from)
    #expect(m.sample(start + .milliseconds(180)).pos == m.to)
    #expect(m.sample(start + .milliseconds(250)).pulse > 0)
    #expect(m.sample(start + .milliseconds(1100)).alpha == 0)
}

@Test func bundledFacesAndTrackedTruncation() throws {
    for bold in [false, true] {
        let face = try #require(Typography.inter(bold))
        let line = Typography.fit("Résumé — detailed project notes.pdf", 14, face, 110)
        #expect(line.hasSuffix("…"))
        #expect(Typography.measureText(line, 14, face) <= 110)
        #expect(abs(Typography.advance(10, 20) - 8.8) < 0.0001)
    }
}

@Test func computesTightOverlayBoundsAndRendersAllPrimitives() throws {
    let items: [AnnotationItem] = [
        .box(x: 400, y: 300, width: 240, height: 36, color: "green", label: "setup.exe is right here"),
        .arrow(fromX: 320, fromY: 250, toX: 400, toY: 315, color: "#FF6B6B"),
        .circle(cx: 520, cy: 318, rx: 40, ry: 22, color: "yellow"),
    ]
    let area = try #require(computeBounds(items))
    #expect(area.left < 320 && area.top < 250 && area.width > 240 && area.height > 80)
    let rendered = try #require(renderAnnotations(items, nil))
    #expect(rendered.pixmap.data.contains { $0 > 0 })
    #expect(parseColor("#FF6B6B") == (255, 107, 107))
    #expect(parseColor("green") == (34, 197, 94))
}
