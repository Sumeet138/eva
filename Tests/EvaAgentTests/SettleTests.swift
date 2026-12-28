import EvaAccessibility
import Testing
@testable import EvaAgent

@Suite struct SettleTests {
    @Test func clockFilterIgnoresTimestampsAndKeepsRealText() {
        for clock in ["12:34", "12:34:56", "1:05 PM", "04:19 / 12:00", "00:01"] {
            #expect(isClockLikeText(clock), "expected clock: \(clock)")
        }
        for real in ["Save", "Meeting at 3:00", "213x62", "Display is 42", "Error 404"] {
            #expect(!isClockLikeText(real), "unexpected clock: \(real)")
        }
    }

    @Test func meaningfulUiChangeIgnoresClockTicksButDetectsRealUpdates() {
        let base = UiSnapshot(
            window: WindowInfo(hwnd: 1, title: "Player"),
            nodes: [
                UiNode(id: "e1", role: "text", name: "01:23"),
                UiNode(id: "e2", role: "btn", name: "Pause", actions: [.invoke], isEnabled: true),
            ])

        var clockTick = base
        clockTick.nodes[0].name = "01:24"
        #expect(!hasMeaningfulUiChange(base, clockTick))

        var realChange = base
        realChange.nodes[1].name = "Play"
        #expect(hasMeaningfulUiChange(base, realChange))
    }
}
