import CoreGraphics
import EvaAccessibility
import Foundation
import Testing
@testable import EvaDesktop

@Test func detectsLocalizedPopupChangeAndIgnoresIdenticalFrames() {
    let bounds = ScreenArea(left: 0, top: 0, width: 1920, height: 1080)
    let flat = [UInt8](repeating: 20, count: cvW * cvH)
    let base = LumaFrame.fromLuma(100, bounds, flat)
    let same = LumaFrame.fromLuma(100, bounds, flat)
    let d0 = same.diff(base)
    #expect(!d0.isVisualChange)
    #expect(d0.isSettled)

    // A small dropdown menu opening in 4 tiles (24x18 px on the 96x54 grid)
    var popup = flat
    for y in 10..<28 {
        for x in 24..<48 { popup[y * cvW + x] = 220 }
    }
    let changed = LumaFrame.fromLuma(100, bounds, popup)
    let d1 = changed.diff(base)
    #expect(d1.isVisualChange, "expected localized popup to trigger visual change: \(d1)")
    #expect(d1.changedTiles >= 2)
    // Once the popup stops animating, consecutive frames report settled.
    #expect(changed.diff(changed).isSettled)
}

@Test func stampsNumberedBadgesOntoJpegAndAssignsSequentialIds() throws {
    var blank = try #require(Pixmap(320, 180))
    for i in blank.data.indices { blank.data[i] = i % 4 == 3 ? 255 : 240 }
    let rawJpeg = try blank.jpegData(quality: 80)

    let candidates = [
        SomCandidate(elementId: "e1", name: "Play", role: "btn", rect: Rect(left: 20, top: 20, right: 100, bottom: 60)),
        SomCandidate(elementId: "e2", name: "Share", role: "btn", rect: Rect(left: 140, top: 20, right: 220, bottom: 60)),
    ]

    let (stamped, kept) = try stampSetOfMarkJpeg(rawJpeg, PixelPoint(0, 0), (320, 180), candidates, 80)
    #expect(kept.count == 2)
    #expect(kept.first?.index == 1)
    #expect(kept.last?.index == 2)
    #expect(stamped != rawJpeg, "badges should modify the screenshot pixels")
    let decoded = try #require(Pixmap.decode(stamped))
    #expect(decoded.width == 320)
    #expect(decoded.height == 180)

    #expect(candidatesToNumberAnnotations(kept).count == 2)

    var shot = ScreenshotResult(
        mimeType: "image/jpeg", base64Data: rawJpeg.base64EncodedString(), resolution: "240p",
        imgWidth: 320, imgHeight: 180, origLeft: 0, origTop: 0, origWidth: 320, origHeight: 180,
        sizeBytes: rawJpeg.count)
    let applied = try applySetOfMark(&shot, candidates, 78)
    #expect(applied.count == 2)
    let legend = formatSomLegend(applied)
    #expect(legend.contains("#1=e1 \"Play\""))
    #expect(legend.contains("#2=e2 \"Share\""))
}

@Test func fastCatalogIndexesBuiltinsAndResolvesKnownFolders() {
    let catalog = AppCatalog()
    var launched: [String] = []
    catalog.launcher = { target, _ in launched.append(target) }
    catalog.refreshFast()
    let calc = catalog.search("calc", 3)
    #expect(!calc.isEmpty)
    #expect(calc.first?.name == "Calculator")

    let desktop = AppCatalog.resolveKnownPath("Desktop")
    #expect(desktop.hasSuffix("/Desktop"))
    #expect(isSelfAppName("Eva"))
    #expect(isSelfAppName("eva.exe"))
    #expect(throws: (any Error).self) { try catalog.launchApp("Eva", nil) }
    #expect(launched.isEmpty)
}

// MARK: - Swift-only: coordinate order, pixel order and file formats

@Test func pixmapKeepsRowsTopDownThroughDrawingAndDecoding() throws {
    var pixmap = try #require(Pixmap(8, 8))
    pixmap.draw { $0.fill(CGPath(rect: CGRect(x: 0, y: 0, width: 8, height: 2), transform: nil), rgba(255, 0, 0)) }
    #expect(pixmap.rgb(3, 0) == (255, 0, 0))
    #expect(pixmap.rgb(3, 7) == (0, 0, 0))
    let decoded = try #require(Pixmap.decode(try pixmap.pngData()))
    #expect(decoded.rgb(3, 0) == (255, 0, 0))
    #expect(decoded.rgb(3, 7) == (0, 0, 0))
}

@Test func encodesBgraFramesAndFindsBlankPaper() throws {
    // A dark window with a white page in it, given as BGRA.
    let (w, h) = (200, 120)
    var bgra = [UInt8](repeating: 40, count: w * h * 4)
    for y in 30..<100 {
        for x in 40..<160 {
            for c in 0..<3 { bgra[(y * w + x) * 4 + c] = 255 }
        }
    }
    let area = ScreenArea(left: 1000, top: 500, width: w, height: h)
    let shot = try encodeScreenshot(bgra, w, h, area, .p240, [], []).screenshot
    #expect(shot.imgWidth == w && shot.resolution == "240p")
    let page = try #require(shot.blankPaper())
    #expect(abs(page.left - 1043) <= 2 && abs(page.top - 533) <= 2)
    #expect(abs(page.right - 1156) <= 2 && abs(page.bottom - 596) <= 2)
    #expect(shot.paintedCanvas() == page)
}

@Test func keepsTheJsonShapes() throws {
    let decoder = JSONDecoder()
    let items = try decoder.decode([AnnotationItem].self, from: Data(#"""
    [{"type":"highlight","x":1,"y":2,"width":3,"height":4},
     {"type":"freehand","points":[[1,2],[3,4]],"width":6},
     {"type":"callout","x":5,"y":6,"text":"hi"}]
    """#.utf8))
    #expect(items == [
        .box(x: 1, y: 2, width: 3, height: 4),
        .line(points: [PixelPoint(1, 2), PixelPoint(3, 4)], width: 6),
        .label(x: 5, y: 6, text: "hi"),
    ])
    let gesture = LensGesture.multiSelect(regions: [
        .circle(cx: 1, cy: 2, rx: 3, ry: 4, bounds: Rect(left: 5, top: 6, right: 7, bottom: 8)),
        .arrow(from: PixelPoint(1, 2), to: PixelPoint(3, 4)),
    ])
    let data = try JSONEncoder().encode(gesture)
    #expect(String(decoding: data, as: UTF8.self).contains(#""kind":"multi_select""#))
    #expect(try decoder.decode(LensGesture.self, from: data) == gesture)
    #expect(try decoder.decode(ScreenshotScope.self, from: Data(#""window""#.utf8)) == .window)
    let region = ScreenshotScope.region(left: 1, top: 2, width: 3, height: 4)
    #expect(try decoder.decode(ScreenshotScope.self, from: JSONEncoder().encode(region)) == region)
}

@Test func visibleFrameIsReadableOffTheMainThread() {
    // Only reads display geometry.
    let area = usableScreenAt(0, 0)
    #expect(area.width > 0 && area.height > 0)
}

@Test func openArgumentsKeepTargetsAndArgumentsApart() {
    #expect(openArguments("https://example.com", nil) == ["https://example.com"])
    #expect(openArguments("Google Chrome", "https://example.com") == ["-a", "Google Chrome", "https://example.com"])
    #expect(openArguments("Terminal", "  -e  ls ") == ["-a", "Terminal", "--args", "-e", "ls"])
}

@Test func followRetargetsTheGlideAndFadedPointerStops() {
    var timeline = CursorTimeline()
    let start = ContinuousClock().now
    timeline.glide(500, 400, 10, "Selecting", false, at: start)
    #expect(timeline.tick(start)?.x == 424)
    timeline.follow(600, 400)
    #expect(timeline.tick(start + .milliseconds(85))?.x == 500)
    #expect(timeline.tick(start + .milliseconds(132))?.x == 600)
    #expect(timeline.tick(start + .milliseconds(2000)) == nil)
    #expect(timeline.motion == nil)
}

@Test func transitionWaitReportsChangeThenSettle() {
    let bounds = ScreenArea(left: 0, top: 0, width: 96, height: 54)
    let base = LumaFrame.fromLuma(1, bounds, [UInt8](repeating: 0, count: cvW * cvH))
    let changed = LumaFrame.fromLuma(1, bounds, [UInt8](repeating: 200, count: cvW * cvH))
    let report = waitForVisualTransition(base, 500, 500, 16, { false }, { changed })
    #expect(report.changed && report.settled && report.framesSampled == 2 && report.changedTiles == totalTiles)
    let quiet = waitForVisualTransition(base, 20, 500, 16, { false }, { base })
    #expect(!quiet.changed && quiet.settled)
    #expect(quiet.summaryTag.hasPrefix("[CV: no visual screen change in "))
}
