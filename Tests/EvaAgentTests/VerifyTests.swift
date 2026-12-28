import EvaAccessibility
import Testing
@testable import EvaAgent

@Suite struct VerifyTests {
    private func node(_ id: String, _ role: String, _ name: String, _ rect: Rect) -> UiNode {
        UiNode(id: id, role: role, name: name, rect: rect, isEnabled: true)
    }

    @Test func verifiesYoutubePopularAndWhatsappHeaderComposerCopresence() {
        var yt = UiSnapshot(window: WindowInfo(hwnd: 1, title: "Niko Omilana - YouTube"))
        yt.nodes.append(node("e1", "btn", "Popular", Rect(left: 100, top: 200, right: 180, bottom: 230)))
        #expect(verifyYoutubePopular(yt, channelHint: "Niko Omilana").state == .checking)

        yt.nodes[0].state = "selected"
        #expect(verifyYoutubePopular(yt, channelHint: "Niko Omilana").state == .verified)

        var wa = UiSnapshot(
            window: WindowInfo(hwnd: 2, title: "WhatsApp", rect: Rect(left: 0, top: 0, right: 1920, bottom: 1080)))
        wa.nodes.append(node("e10", "text", "Ahmed", Rect(left: 520, top: 60, right: 640, bottom: 90)))
        wa.nodes.append(
            node("e11", "edit", "Search or start a new chat", Rect(left: 40, top: 110, right: 380, bottom: 145)))
        // Missing composer -> checking, NOT verified!
        #expect(verifyWhatsappChatReady(wa, contactHint: "Ahmed").state == .checking)

        wa.nodes.append(node("e68", "edit", "Type a message", Rect(left: 500, top: 980, right: 1700, bottom: 1020)))
        #expect(verifyWhatsappChatReady(wa, contactHint: "Ahmed").state == .verified)
    }

    @Test func backgroundVerifierFencesStaleReviewsWhenSceneMutates() {
        let tracker = VerificationTracker()
        let gen1 = tracker.noteSceneMutated(targetHwnd: 500, execMs: 5900)
        let (hwnd, reviewGen) = tracker.beginBackgroundCheck(targetHwnd: 500)
        #expect(reviewGen == gen1)

        // User starts a new drawing mutation before the slow visual check finishes!
        let gen2 = tracker.noteSceneMutated(targetHwnd: 500, execMs: 1200)
        #expect(gen2 > gen1)

        // Late visual check from gen1 MUST be discarded!
        #expect(
            tracker.completeBackgroundCheck(
                reviewHwnd: hwnd, reviewGen: reviewGen, state: .verified, evidence: "old roof ok", elapsedMs: 34000)
                == .discardedStale(reviewGen: gen1, currentGen: gen2))

        // Fresh check on gen2 succeeds and keeps executionMs separate from verificationMs!
        #expect(
            tracker.completeBackgroundCheck(
                reviewHwnd: 500, reviewGen: gen2, state: .verified, evidence: "new house ok", elapsedMs: 420)
                == .accepted)
        let result = tracker.snapshot()
        #expect(result.state == .verified)
        #expect(result.executionMs == 7100)
        #expect(result.verificationMs == 420)
        #expect(result.evidence == "new house ok")
    }

    @Test func canvasDeltaPrintsOneDecimal() {
        #expect(verifyCanvasGeometryDelta(changedTiles: 1, globalMad: 2.8).evidence.contains("(1 tiles, MAD=2.8); eligible"))
        #expect(verifyCanvasGeometryDelta(changedTiles: 1, globalMad: 2.79).state == .uncertain)
    }
}
