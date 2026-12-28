import EvaAccessibility
import EvaCore
import EvaDesktop
import Testing
@testable import EvaAgent

@Suite struct LensFlowTests {
    @Test func formatsShowMeAssistMeAndDoItPromptsWithoutImplicitAuthorization() {
        let screen = Rect(left: 0, top: 0, right: 2560, bottom: 1440)
        var sel = LensSelection(
            id: 7, mode: .showMe,
            gesture: .circle(cx: 420, cy: 260, rx: 48, ry: 32, bounds: Rect(left: 372, top: 228, right: 468, bottom: 292)),
            monitor: MonitorBinding(monitorId: 1, dpiX: 144, dpiY: 144, scale: 1.5, monitorRect: screen),
            windowHwnd: 100, windowTitle: "Blender 5.3", windowRectAtSelect: screen, screenRevision: 3)
        let show = formatLensPrompt(sel, sourceNodes: [], destNodes: [], hasCrop: true)
        #expect(show.containsText("MODE=SHOW_ME"))
        #expect(show.containsText("WITHOUT clicking"))
        #expect(show.containsText("150%"))
        #expect(show.containsText("tight visual crop"))

        sel.mode = .doIt
        sel.gesture = .arrow(from: PixelPoint(200, 300), to: PixelPoint(900, 450))
        let act = formatLensPrompt(sel, sourceNodes: [], destNodes: [], hasCrop: false)
        #expect(act.containsText("MODE=DO_IT"))
        #expect(act.containsText("NEVER grants authorization"))
        #expect(act.containsText("source_to_dest_arrow"))
    }
}
